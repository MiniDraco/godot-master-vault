class_name VehicleMotion
extends Node
## Visible running gear and guns on a library vehicle (vehicles/ rig contract, README "Rig"):
##   - wheels and road wheels spin with the ground speed at their side (skid-steer: the inner track
##     runs slower), sprockets and idlers too;
##   - steered wheels turn with the physics body's real front-axle angle (scaled by each wheel's
##     steer_deg), rear-steer axles opposite;
##   - suspension: each wheel's susp node (prismatic) or road-wheel arm (torsion bar) follows the
##     compression the body's suspension rays measured under it (PveVehicleBody.comp);
##   - tracks: the rigid belt is replaced by its links on a MultiMesh that slide round the belt's
##     outline at the track's speed;
##   - turret / weapon stations: yaw and gun pitch follow the aim point at rate-limited speeds within
##     the rig's limits; muzzle() gives where the round leaves and laid() whether the gun is on;
##   - recoil: the gun runs back and returns after each round;
##   - hatches: open() / close() swing them to their limit.
## Inputs come from `unit` (a PveUnit with a PveVehicleBody) when set, else from the public input
## vars (tests, other hosts).

const TRAVERSE_DEG_S := {"heavy": 28.0, "turret": 45.0, "station": 90.0}   # turret yaw rate by mount
const ELEVATE_DEG_S := {"heavy": 14.0, "turret": 30.0, "station": 60.0}
const LAY_TOL_DEG := 1.6                     # within this of the aim line the gun may fire
const IDLE_RETURN_S := 4.0                   # no target this long: the turret comes back to the front
const SUSP_RATE := 18.0                      # 1/s: visual low-pass on the wheel travel
const RECOIL_M := {"giant": 0.38, "mid": 0.22, "small": 0.06}   # barrel run-back by gun class (m)
const RECOIL_BACK_S := 0.06                  # runs back this fast...
const RECOIL_RETURN_S := 0.45                # ...and returns over this
## Recoil share by weapon family: launchers, recoilless rifles, flamers and lasers don't kick;
## rotaries fire too fast for each round to show much.
const RECOIL_FAMILY := {"autocannon": 1.0, "howitzer": 1.0, "long_rifle": 1.0, "hmg": 0.8, "agl": 0.6, "mortar": 0.35, "rotary": 0.3}
const COAX_K := 0.4                          # a second gun on a turret (coaxial) kicks this share
const AA_K := 0.5                            # an anti-aircraft mount (vehicle or gun id "aa")
## Hull rock on a shot (rad/s of angular kick, by class; barrel guns only): a damped spring tips the
## whole vehicle back from the shot and lets it settle.
const ROCK_KICK := {"giant": 0.22, "mid": 0.06}
const ROCK_HZ := 1.8
const ROCK_ZETA := 0.3
const HATCH_RATE := 2.5                      # 1/s, share of the swing
const LINK_T := 0.09                         # track link thickness (m)
const FAR_M := 260.0                         # beyond this from the camera: update at a quarter rate
const BODY_SAG := 0.12                       # PveVehicleBody.SAG (static compression)

var unit: Node3D
var vis: Node3D
var js := {}
var enabled := true
# inputs when there is no unit
var v_fwd := 0.0
var yaw_rate := 0.0
var steer := 0.0                             # front-axle angle (rad, + = left)
var aim := Vector3.INF                       # world point the guns lay on; INF = none

var nodes := {}                              # name -> Node3D
var rest := {}                               # name -> Transform3D (local, as loaded)
var info := {}                               # name -> sidecar node entry
var wheels: Array = []                       # {n, r, side_x, z, steer_n, steer_k, susp_n, susp_kind, travel, i0, i1, f, y}
var spinners: Array = []                     # sprockets / idlers: {n, r, x}
var tracks: Array = []                       # {n, mm, x, path, len, n_links, off, sign}
var guns: Array = []                         # {node, yaw, weapon, cls, muzzle_local, recoil, recoil_v, mount}
var hatches := {}                            # name -> {n, axis, open_rad, k, want}
var max_steer_deg := 1.0
var gauge := 2.0
var stats := {"spin_rad": 0.0, "track_m": 0.0, "susp_max_m": 0.0, "steer_max_deg": 0.0, "yaw_err_deg": 0.0, "lay_wait_s": 0.0}
var _angle := {}                             # wheel name -> spin angle
var _susp := {}                              # wheel name -> smoothed offset
var _yaw := {}                               # yaw node name -> current rad
var _pitch := {}                             # gun node name -> current rad (+ = up)
var _no_aim_t := 0.0
var _acc := 0.0
var _frame := 0
var _heavy := false
var _rock_x := Vector3.ZERO                  # hull rock (axis x angle, vis frame)
var _rock_v := Vector3.ZERO
var _vis_rest := Transform3D()


func setup(vis_root: Node3D, sidecar: Dictionary, mass_t := 10.0) -> void:
	vis = vis_root
	js = sidecar
	_vis_rest = vis.transform
	_heavy = mass_t > 30.0
	for n in vis.find_children("*", "Node3D", true, false):
		nodes[String(n.name)] = n
		rest[String(n.name)] = (n as Node3D).transform
	for e in js.get("nodes", []):
		info[str(e["name"])] = e
	# wheels (road wheels of tracked vehicles too)
	var gx := 0.0
	for w in js.get("wheels", []):
		var n: Node3D = nodes.get(str(w["node"]))
		if n == null:
			continue
		var c: Array = w["centre"]
		var e := {"n": n, "name": str(w["node"]), "r": maxf(float(w.get("radius", 0.4)), 0.1), "x": float(c[0]), "z": float(c[2]), "y": float(c[1])}
		gx = maxf(gx, absf(float(c[0])))
		var sn = w.get("steer")
		if sn != null and nodes.has(str(sn)) and float(w.get("steer_deg", 0.0)) > 0.0:
			e["steer_n"] = nodes[str(sn)]
			e["steer_deg"] = float(w["steer_deg"])
			max_steer_deg = maxf(max_steer_deg, float(w["steer_deg"]))
		var su = w.get("susp")
		if su != null and nodes.has(str(su)):
			var sinfo: Dictionary = info.get(str(su), {})
			e["susp_n"] = nodes[str(su)]
			if str(sinfo.get("joint", "")) == "suspension_arm":
				e["susp_kind"] = "arm"
				var lim: Dictionary = sinfo.get("limits_deg", {"x": [-14, 18]})
				e["lim"] = lim.get("x", [-14, 18])
				e["arm_z"] = n.position.z                      # road wheel along the arm (arm frame)
			else:
				e["susp_kind"] = "slide"
				var lm: Dictionary = sinfo.get("limits_m", {})
				e["lim"] = lm.get("y", w.get("travel", [-0.12, 0.16]))
		wheels.append(e)
		_angle[e["name"]] = 0.0
		_susp[e["name"]] = 0.0
	gauge = maxf(gx * 2.0, 1.0)
	for e in js.get("nodes", []):
		if str(e.get("role", "")) in ["sprocket", "idler"] and nodes.has(str(e["name"])):
			spinners.append({"n": nodes[str(e["name"])], "name": str(e["name"]), "r": float(e.get("radius", 0.32)), "x": float(e["pivot"][0])})
			_angle[str(e["name"])] = 0.0
		elif str(e.get("joint", "")) == "hatch" and nodes.has(str(e["name"])):
			var lims: Dictionary = e.get("limits_deg", {})
			var ax := "x"
			for k in lims:
				ax = str(k)
			var lv: Array = lims.get(ax, [-100, 0])
			var open_deg: float = float(lv[0]) if absf(float(lv[0])) > absf(float(lv[1])) else float(lv[1])
			hatches[str(e["name"])] = {"n": nodes[str(e["name"])], "axis": {"x": Vector3.RIGHT, "y": Vector3.UP, "z": Vector3.BACK}[ax],
				"open_rad": deg_to_rad(open_deg * 0.9), "k": 0.0, "want": 0.0}
	for tr in js.get("tracks", []):
		_build_track(tr)
	for w in js.get("weapons", []):
		_add_gun(w)


## The yaw node above a gun (a turret or a weapon station), from the sidecar's parent chain.
func _yaw_of(name: String) -> String:
	var p = info.get(name, {}).get("parent")
	var hops := 0
	while p != null and hops < 6:
		var e: Dictionary = info.get(str(p), {})
		if str(e.get("joint", "")) in ["turret_yaw", "weapon_yaw"]:
			return str(p)
		p = e.get("parent")
		hops += 1
	if str(info.get(name, {}).get("joint", "")) in ["turret_yaw", "weapon_yaw"]:
		return name
	return ""


func _add_gun(w: Dictionary) -> void:
	var name := str(w["node"])
	var n: Node3D = nodes.get(name)
	if n == null:
		return
	var yaw := _yaw_of(name)
	var mount := "station"
	if yaw != "" and str(info[yaw]["joint"]) == "turret_yaw":
		mount = "heavy" if _heavy else "turret"
	var lim: Array = info.get(name, {}).get("limits_deg", {}).get("x", [-30.0, 8.0])
	var mz: Array = (w.get("muzzles", []) as Array)
	var mp := Vector3(0, 0, 1.5)
	if not mz.is_empty():
		var a: Array = mz[0]["pos"]
		mp = Vector3(float(a[0]), float(a[1]), float(a[2]))
	# the muzzle in the gun node's own frame (sidecar positions are the rest pose, body frame)
	var muz_local := _rel(n).affine_inverse() * mp
	guns.append({"node": n, "name": name, "yaw": yaw, "weapon": str(w.get("weapon", "")), "cls": str(w.get("class", "mid")),
		"muzzle_local": muz_local, "mount": mount, "lim": lim, "recoil": 0.0, "recoil_t": 9.0})
	# how hard this gun kicks: family, then coaxial (a later gun on an already-claimed turret) or AA
	var fam := str(w.get("family", ""))
	var k := float(RECOIL_FAMILY.get(fam, 0.0))
	# coaxial: shares a turret with another gun and isn't the main one
	var coax: bool = yaw != "" and name != "gun_main" and js.get("weapons", []).any(func(o): return str(o["node"]) != name and _yaw_of(str(o["node"])) == yaw)
	if coax:
		k *= COAX_K
	var vid := str(js.get("id", ""))
	if fam == "rotary" or vid.contains("_aa") or vid.contains("spaa") or str(w.get("weapon", "")).contains("_aa"):
		k *= AA_K
	guns[guns.size() - 1]["kick_m"] = float(RECOIL_M.get(str(w.get("class", "mid")), 0.12)) * k
	guns[guns.size() - 1]["rock"] = 0.0 if coax or k < 0.9 else float(ROCK_KICK.get(str(w.get("class", "")), 0.0))
	_pitch[name] = 0.0
	if yaw != "":
		_yaw[yaw] = 0.0


## A node's rest transform relative to the GLB scene root (= the sidecar's body frame).
func _rel(n: Node3D) -> Transform3D:
	var xf := Transform3D.IDENTITY
	var c: Node = n
	while c != null and c != vis:
		if c is Node3D:
			xf = rest.get(String(c.name), (c as Node3D).transform) * xf
		c = c.get_parent()
	# vis itself may carry the GLB root's own transform (identity for the library)
	return xf


# ---- tracks ------------------------------------------------------------------------------------
func _build_track(tr: Dictionary) -> void:
	var n := nodes.get(str(tr["node"])) as MeshInstance3D
	if n == null or n.mesh == null:
		return
	# the belt outline: the convex hull of the loop in the side plane (z, y) of the track node
	var pts := PackedVector2Array()
	var xs := 0.0
	var cnt := 0
	for s in n.mesh.get_surface_count():
		var arr := n.mesh.surface_get_arrays(s)
		for v: Vector3 in arr[Mesh.ARRAY_VERTEX]:
			pts.append(Vector2(v.z, v.y))
			xs += v.x
			cnt += 1
	if pts.size() < 8:
		return
	var hull := Geometry2D.convex_hull(pts)            # closed: last == first
	if hull.size() < 4:
		return
	if hull[0] == hull[hull.size() - 1]:
		hull.remove_at(hull.size() - 1)
	# inset by half a link so the links' outer faces lie on the outline
	var cen := Vector2.ZERO
	for p in hull:
		cen += p
	cen /= hull.size()
	var path := PackedVector2Array()
	var cum := PackedFloat32Array()
	var total := 0.0
	for i in hull.size():
		var p: Vector2 = hull[i]
		path.append(p + (cen - p).normalized() * LINK_T * 0.5)
	for i in path.size():
		cum.append(total)
		total += path[i].distance_to(path[(i + 1) % path.size()])
	var pitch := float(info.get(str(tr["node"]), {}).get("link_pitch_m", 0.3))
	var n_links := maxi(int(round(total / maxf(pitch, 0.1))), 8)
	var width := float(tr.get("width", 0.5))
	var mm := MultiMesh.new()
	mm.transform_format = MultiMesh.TRANSFORM_3D
	var bm := BoxMesh.new()
	bm.size = Vector3(width, LINK_T, total / n_links * 0.82)
	var mat: Material = n.get_active_material(0)
	if mat:
		bm.material = mat
	mm.mesh = bm
	mm.instance_count = n_links
	var mi := MultiMeshInstance3D.new()
	mi.name = "links"
	mi.multimesh = mm
	n.add_child(mi)
	# the rigid belt goes (its mesh only: the node stays for anything parented to it)
	mi.layers = n.layers
	n.mesh = null
	# polygon direction: Geometry2D.convex_hull returns counter-clockwise in (z, y) (z right, y up),
	# so along the bottom run s grows toward +z (the front): a forward-moving hull carries the bottom
	# links back, so the belt offset runs opposite the speed (sign -1)
	tracks.append({"n": n, "mm": mm, "x": float(tr.get("x", xs / maxf(cnt, 1))), "path": path, "cum": cum, "len": total,
		"n_links": n_links, "off": 0.0, "xm": xs / maxf(cnt, 1), "sign": -1.0 if _ccw(path) else 1.0})
	_place_links(tracks[tracks.size() - 1])


func _ccw(p: PackedVector2Array) -> bool:
	var a := 0.0
	for i in p.size():
		var q: Vector2 = p[i]
		var r: Vector2 = p[(i + 1) % p.size()]
		a += q.x * r.y - r.x * q.y
	return a > 0.0


func _place_links(t: Dictionary) -> void:
	var path: PackedVector2Array = t["path"]
	var cum: PackedFloat32Array = t["cum"]
	var total: float = t["len"]
	var nl: int = t["n_links"]
	var mm: MultiMesh = t["mm"]
	var step := total / nl
	var seg := 0
	for i in nl:
		var s := fposmod(i * step + float(t["off"]), total)
		# segments are short and s grows with i: walk forward, wrapping once
		seg = clampi(seg, 0, path.size() - 1)
		var guard := 0
		while guard < path.size() * 2:
			var s0: float = cum[seg]
			var s1: float = total if seg == path.size() - 1 else cum[seg + 1]
			if s >= s0 and s < s1:
				break
			seg = (seg + 1) % path.size()
			guard += 1
		var a: Vector2 = path[seg]
		var b: Vector2 = path[(seg + 1) % path.size()]
		var s0b: float = cum[seg]
		var l := maxf(a.distance_to(b), 1e-4)
		var p := a.lerp(b, (s - s0b) / l)
		var d := (b - a) / l                                   # tangent in (z, y)
		var fwd := Vector3(0, d.y, d.x)
		var up := Vector3(0, -d.x, d.y)                        # outward normal for a CCW loop
		if float(t["sign"]) > 0.0:
			up = -up
		var basis := Basis(up.cross(fwd), up, fwd).orthonormalized()     # right-handed (a mirrored link is culled)
		mm.set_instance_transform(i, Transform3D(basis, Vector3(float(t["xm"]), p.y, p.x)))


# ---- per frame -----------------------------------------------------------------------------------
func _process(delta: float) -> void:
	if not enabled or vis == null:
		return
	_frame += 1
	_acc += delta
	var cam := get_viewport().get_camera_3d() if is_inside_tree() else null
	if cam and vis.is_inside_tree() and cam.global_position.distance_to(vis.global_position) > FAR_M and _frame % 4 != 0:
		return
	var dt := _acc
	_acc = 0.0
	_read_unit()
	_run_gear(dt)
	_run_guns(dt)
	_run_hatches(dt)
	_run_rock(dt)


func _read_unit() -> void:
	if unit == null or not is_instance_valid(unit):
		return
	var vb = unit.get("vbody")
	if unit.get("dead") == true or unit.get("gone") == true:
		v_fwd = 0.0
		yaw_rate = 0.0
		aim = Vector3.INF
		if vb:
			steer = float(vb.get("steer_now")) if vb.get("steer_now") != null else 0.0
		return
	if vb:
		v_fwd = vb.forward_speed()
		yaw_rate = (vb.angular_velocity as Vector3).dot(vb.global_basis.y)
		steer = float(vb.get("steer_now")) if vb.get("steer_now") != null else 0.0
	var tg = unit.get("target")
	if tg != null and is_instance_valid(tg) and unit.get("world") != null and unit.get("state") != "retreat":
		aim = unit.world.aim_point(tg, float(unit.get("_vis_frac")))
	else:
		aim = Vector3.INF


## Compression offset (m, + = wheel pushed up past its static sag) under a wheel at library (x, z).
func _comp_at(lx: float, lz: float) -> float:
	var vb = unit.get("vbody") if unit else null
	if vb == null or vb.get("wheel_comp") == null:
		return 0.0
	var comp: PackedFloat32Array = vb.wheel_comp
	var pts: Array = vb.pts
	if comp.size() != pts.size() or pts.is_empty():
		return 0.0
	# library -> body: the GLB is turned 180 deg (x, z negated)
	var gx := -lx
	var gz := -lz
	var lo := -1
	var hi := -1
	for i in pts.size():
		var p: Vector3 = pts[i]
		if signf(p.x) != signf(gx):
			continue
		if p.z <= gz and (lo < 0 or p.z > (pts[lo] as Vector3).z):
			lo = i
		if p.z >= gz and (hi < 0 or p.z < (pts[hi] as Vector3).z):
			hi = i
	if lo < 0:
		lo = hi
	if hi < 0:
		hi = lo
	if lo < 0:
		return 0.0
	var zl: float = (pts[lo] as Vector3).z
	var zh: float = (pts[hi] as Vector3).z
	var f := 0.0 if absf(zh - zl) < 1e-3 else (gz - zl) / (zh - zl)
	return lerpf(comp[lo], comp[hi], f) - BODY_SAG


func _run_gear(dt: float) -> void:
	for e in wheels:
		var name: String = e["name"]
		var n: Node3D = e["n"]
		var v := v_fwd - yaw_rate * float(e["x"])           # library +x is the left side
		var da := v / float(e["r"]) * dt
		_angle[name] = fmod(float(_angle[name]) + da, TAU)
		stats["spin_rad"] += absf(da)
		n.transform = Transform3D(rest[name].basis * Basis(Vector3.RIGHT, _angle[name]), rest[name].origin)
		if e.has("steer_n"):
			var k := float(e["steer_deg"]) / max_steer_deg
			var a := steer * k * (1.0 if float(e["z"]) >= 0.0 else -1.0)
			var sn: Node3D = e["steer_n"]
			var sname := String(sn.name)
			sn.transform = Transform3D(rest[sname].basis * Basis(Vector3.UP, a), rest[sname].origin)
			stats["steer_max_deg"] = maxf(stats["steer_max_deg"], rad_to_deg(absf(a)))
		if e.has("susp_n"):
			var want := clampf(_comp_at(float(e["x"]), float(e["z"])), -0.3, 0.3)
			var s := lerpf(float(_susp[name]), want, clampf(dt * SUSP_RATE, 0.0, 1.0))
			_susp[name] = s
			stats["susp_max_m"] = maxf(stats["susp_max_m"], absf(s))
			var sn2: Node3D = e["susp_n"]
			var s2 := String(sn2.name)
			var lim: Array = e["lim"]
			if e["susp_kind"] == "slide":
				var y := clampf(s, float(lim[0]), float(lim[1]))
				sn2.transform = Transform3D(rest[s2].basis, rest[s2].origin + Vector3(0, y, 0))
			else:
				# a road wheel at arm-frame z swings up by dy when the arm turns -dy/z about X
				var az: float = e["arm_z"]
				var th := -s / az if absf(az) > 0.05 else 0.0
				th = clampf(th, deg_to_rad(float(lim[0])), deg_to_rad(float(lim[1])))
				sn2.transform = Transform3D(rest[s2].basis * Basis(Vector3.RIGHT, th), rest[s2].origin)
	for e in spinners:
		var name: String = e["name"]
		var v := v_fwd - yaw_rate * float(e["x"])
		_angle[name] = fmod(float(_angle[name]) + v / float(e["r"]) * dt, TAU)
		(e["n"] as Node3D).transform = Transform3D(rest[name].basis * Basis(Vector3.RIGHT, _angle[name]), rest[name].origin)
	for t in tracks:
		var v := v_fwd - yaw_rate * float(t["x"])
		t["off"] = fposmod(float(t["off"]) + float(t["sign"]) * v * dt, float(t["len"]))
		stats["track_m"] += absf(v * dt)
		_place_links(t)


func _run_guns(dt: float) -> void:
	if guns.is_empty():
		return
	var have := aim.is_finite()
	_no_aim_t = 0.0 if have else _no_aim_t + dt
	var done_yaw := {}
	var reach := {}                                    # yaw node -> the aim is inside its arc
	for g in guns:
		var gn: Node3D = g["node"]
		var name: String = g["name"]
		var yname: String = g["yaw"]
		var mount: String = g["mount"]
		var tr := deg_to_rad(TRAVERSE_DEG_S[mount]) * dt
		var er := deg_to_rad(ELEVATE_DEG_S[mount]) * dt
		# yaw (once per yaw node; the first gun on it leads: guns are listed main first)
		if yname != "" and not done_yaw.has(yname):
			done_yaw[yname] = true
			var yn: Node3D = nodes[yname]
			var want_y := 0.0
			if have:
				var pp := (yn.get_parent() as Node3D).global_transform.affine_inverse() * aim
				var d: Vector3 = pp - (rest[yname] as Transform3D).origin
				want_y = atan2(d.x, d.z)
			elif _no_aim_t < IDLE_RETURN_S:
				want_y = float(_yaw[yname])
			var lims: Dictionary = info.get(yname, {}).get("limits_deg", {})
			reach[yname] = true
			if lims.has("y"):
				var lo := deg_to_rad(float(lims["y"][0]))
				var hi := deg_to_rad(float(lims["y"][1]))
				reach[yname] = want_y >= lo - 0.01 and want_y <= hi + 0.01
				want_y = clampf(want_y, lo, hi)
			var err := wrapf(want_y - float(_yaw[yname]), -PI, PI)
			_yaw[yname] = wrapf(float(_yaw[yname]) + clampf(err, -tr, tr), -PI, PI)
			yn.transform = Transform3D(rest[yname].basis * Basis(Vector3.UP, _yaw[yname]), rest[yname].origin)
			stats["yaw_err_deg"] = rad_to_deg(absf(err))
		# pitch (+ = up; the rig's X rotation is the negative of elevation)
		var want_p := 0.0
		if have:
			var par := gn.get_parent() as Node3D
			var lp: Vector3 = par.global_transform.affine_inverse() * aim - (rest[name] as Transform3D).origin
			want_p = atan2(lp.y, Vector2(lp.x, lp.z).length())
		elif _no_aim_t < IDLE_RETURN_S:
			want_p = float(_pitch[name])
		var lim: Array = g["lim"]
		var p_lo := -deg_to_rad(float(lim[1]))
		var p_hi := -deg_to_rad(float(lim[0]))
		# can this mount bear on the aim at all? (no traverse of its own, or past its arc / elevation)
		var bears: bool = have and want_p >= p_lo - 0.01 and want_p <= p_hi + 0.01 and bool(reach.get(yname, false))
		g["bears"] = bears
		want_p = clampf(want_p, p_lo, p_hi)
		var pe := want_p - float(_pitch[name])
		_pitch[name] = float(_pitch[name]) + clampf(pe, -er, er)
		# recoil: run back fast, return slow, along the gun's own axis (library +Z = muzzle)
		g["recoil_t"] = float(g["recoil_t"]) + dt
		var rt: float = g["recoil_t"]
		var back := 0.0
		var rm: float = g.get("kick_m", 0.0)
		if rt < RECOIL_BACK_S:
			back = rt / RECOIL_BACK_S
		elif rt < RECOIL_BACK_S + RECOIL_RETURN_S:
			back = 1.0 - (rt - RECOIL_BACK_S) / RECOIL_RETURN_S
		var b: Basis = (rest[name] as Transform3D).basis * Basis(Vector3.RIGHT, -float(_pitch[name]))
		gn.transform = Transform3D(b, rest[name].origin - b.z.normalized() * rm * back)


func _run_rock(dt: float) -> void:
	if _rock_x == Vector3.ZERO and _rock_v == Vector3.ZERO:
		return
	var w := TAU * ROCK_HZ
	_rock_v += (-_rock_x * w * w - _rock_v * 2.0 * ROCK_ZETA * w) * dt
	_rock_x += _rock_v * dt
	if _rock_x.length() < 1e-5 and _rock_v.length() < 1e-4:
		_rock_x = Vector3.ZERO
		_rock_v = Vector3.ZERO
	var a := _rock_x.length()
	vis.transform = Transform3D(Basis(_rock_x / a, a), Vector3.ZERO) * _vis_rest if a > 1e-6 else _vis_rest
	stats["rock_max_deg"] = maxf(float(stats.get("rock_max_deg", 0.0)), rad_to_deg(a))


func _run_hatches(dt: float) -> void:
	for h in hatches.values():
		var k := move_toward(float(h["k"]), float(h["want"]), dt * HATCH_RATE)
		h["k"] = k
		var n: Node3D = h["n"]
		var name := String(n.name)
		n.transform = Transform3D(rest[name].basis * Basis(h["axis"], float(h["open_rad"]) * ease(k, -1.6)), rest[name].origin)


# ---- for the brain and the crew -------------------------------------------------------------------
## The gun entry for a weapon id (the sidecar's weapon list), else the first gun, else {}.
func gun_for(weapon_id: String, index := 0) -> Dictionary:
	for g in guns:
		if g["weapon"] == weapon_id:
			return g
	if index < guns.size():
		return guns[index]
	return {}


## Where a round from this gun leaves (world), at the gun's current lay.
func muzzle(g: Dictionary) -> Vector3:
	var gn: Node3D = g["node"]
	return gn.global_transform * (g["muzzle_local"] as Vector3)


## The gun's current pointing direction (world).
func gun_dir(g: Dictionary) -> Vector3:
	return ((g["node"] as Node3D).global_basis.z).normalized()


## Whether the gun is laid on `at` (within LAY_TOL_DEG). A mount that can't bear on it at all (a
## casemate gun, a limited arc, past its elevation) isn't held: the brain doesn't turn the hull for
## it yet, so it fires as it always did (from its muzzle).
func laid(g: Dictionary, at: Vector3) -> bool:
	if not bool(g.get("bears", true)):
		stats["off_arc"] = int(stats.get("off_arc", 0)) + 1
		return true
	var m := muzzle(g)
	var want := (at - m).normalized()
	return gun_dir(g).dot(want) > cos(deg_to_rad(LAY_TOL_DEG))


func fired(g: Dictionary) -> void:
	g["recoil_t"] = 0.0
	var r: float = g.get("rock", 0.0)
	if r > 0.0 and vis.is_inside_tree():
		# tip back from the shot: about the horizontal axis across the line of fire (vis frame)
		var d := vis.global_basis.inverse() * gun_dir(g)
		d.y = 0.0
		if d.length() > 0.05:
			_rock_v += Vector3.UP.cross(d.normalized()) * -r


## A knocked-out vehicle: the links take the wreck's scorch like the rest of the hull.
func wreck(overlay: Material) -> void:
	for t in tracks:
		for c in (t["n"] as Node).get_children():
			if c is GeometryInstance3D:
				(c as GeometryInstance3D).material_overlay = overlay


func has_hatch(name: String) -> bool:
	return hatches.has(name)


func set_hatch(name: String, open: bool) -> void:
	if hatches.has(name):
		hatches[name]["want"] = 1.0 if open else 0.0


## The middle of a hatch's opening (its lid's centre at rest), in the hatch's parent frame.
func hatch_opening(name: String) -> Vector3:
	var n := nodes.get(name) as Node3D
	if n == null:
		return Vector3.INF
	var c := Vector3.ZERO
	if n is MeshInstance3D and (n as MeshInstance3D).mesh:
		c = (n as MeshInstance3D).mesh.get_aabb().get_center()
	return rest[name] * c
