class_name MechPartsAnim
extends RefCounted
## Small-part life on a mech (heft.json "<class>.parts"), all visual and applied AFTER the mech has
## solved its aim and fired this tick; begin() puts every part it moves back to rest at the start of
## the next tick, so nothing here ever feeds the aim or changes where a round goes.
## - Gun recoil: each arm-gun round slides that gun (the gun is baked into the hand mesh, so the hand)
##   back along its barrel by recoil_m_per_mm x calibre, a fast kick then a slower return. A node with
##   glTF extras motion {type: "translate", use: "recoil"} under the hand is slid instead, and a
##   motion {type: "spin"} node (rotary barrels, e.g. handheld/gunarm arm_rotary "barrels") spins up
##   while firing and winds down. The mechs the game loads today have neither node.
## - Radar pods (`radar` node names; parts/samples maps them: small and mid att_shoulder_pod_L is a
##   radar mast + dish, one mesh): sweep about the mast when idle, swing round to track the aim point
##   or the nearest "target" in view while fighting. The pod's guessed missile port is moved to the
##   torso first, so the sweep can't carry it.
## - Launcher pods (`launchers`): clamshell doors open while that side's missiles are selected (so
##   they are open before the salvo and the shot is never delayed), stay open while firing, close
##   door_hold_s after. No launcher model has door nodes (missiles/ launchers are one mesh), so two
##   placeholder panels are built over the tube face (door_panels); a node with extras joint
##   "hatch" / "door" and limits under the pod is used instead when one exists.
## - Hip gun mounts: swivel toward where their gimbal points the shot (mech `_gimbal`, w.point).

var m: Node                       # the mech
var h := {}                       # heft parts block
var _rest := {}                   # node -> Transform3D rest (local)
var _slide := {}                  # side -> [node, axis (parent frame), t since shot]
var _spin := {}                   # side -> [node, axis (local), rate rad/s, angle]
var _radar: Array = []            # [node, yaw deg, sweep phase]
var _doors: Array = []            # {side, panels: [[node, hinge axis (pod local), sign]], open}
var _hips: Array = []             # [node, slot dict]
var _fight := 0.0                 # s since the last shot or aim at a target
var slide_now := 0.0              # this tick's biggest gun slide (m), radar yaw (deg), door opening (0..1)
var radar_now := 0.0
var doors_now := 0.0
var _t := 0.0


func _init(mech: Node, parts: Dictionary) -> void:
	m = mech
	h = parts
	var rig: Rig = m.rig
	for side in ["L", "R"]:
		var hand: Node3D = rig.nodes.get("hand_" + side)
		var mz: Node3D = m.muzzles.get(side)
		if hand == null or mz == null:
			continue
		var slide_n: Node3D = hand
		for n in rig.ex:
			var mo = rig.ex[n].get("motion")
			if mo is Dictionary and _under(rig.nodes[n], hand):
				if mo.get("type") == "translate" and mo.get("use", "") == "recoil":
					slide_n = rig.nodes[n]
				elif mo.get("type") == "spin":
					var ax: Array = mo.get("axis", [0, 0, 1])
					_spin[side] = [rig.nodes[n], Vector3(ax[0], ax[1], ax[2]).normalized(), 0.0, 0.0]
		if slide_n != hand:
			_keep(slide_n)                             # the mech re-poses the hand itself, not this
		if _spin.has(side):
			_keep(_spin[side][0])
		_slide[side] = [slide_n, 0.0, 9.0]
	for n in h.get("radar", []):
		var pod: Node3D = rig.nodes.get(n)
		if pod == null:
			continue
		for c in pod.get_children():                   # its guessed missile port stays with the torso
			if c is Node3D and str(rig.ex.get(String(c.name), {}).get("hardpoint", "")) != "":
				var g: Transform3D = (c as Node3D).global_transform
				pod.remove_child(c)
				pod.get_parent().add_child(c)
				(c as Node3D).global_transform = g
		_keep(pod)
		_radar.append([pod, 0.0, randf() * TAU])
	for n in h.get("launchers", []):
		var pod: Node3D = rig.nodes.get(n)
		if pod:
			_doors.append(_door_set(pod, "R" if String(n).ends_with("_R") else "L"))
	for side in m.weapons:
		for w in m.weapons[side]:
			if w["kind"] == "hip":
				var mount: Node3D = (w["node"] as Node3D).get_parent()
				if mount and mount != rig.nodes.get("hip_plate"):
					_keep(mount)
					_hips.append([mount, w, 0.0])


func _under(n: Node, top: Node) -> bool:
	while n:
		if n == top:
			return true
		n = n.get_parent()
	return false


func _keep(n: Node3D) -> void:
	if not _rest.has(n):
		_rest[n] = n.transform


## Start of the mech's tick: everything this moves goes back to rest before the mech aims.
func begin() -> void:
	for n in _rest:
		if is_instance_valid(n):
			(n as Node3D).transform = _rest[n]


## End of the mech's tick (after it fired). `live` = driven and powered up.
func update(delta: float, live: bool) -> void:
	_t += delta
	var fired: Array = m.fired if live else []
	for f in fired:
		var s := str(f.get("side", "L"))
		if str(f.get("kind", "")) == "arm":
			if _slide.has(s):
				_slide[s][2] = 0.0
			if _spin.has(s):
				_spin[s][2] = float(h.get("spin_rps", 20.0)) * TAU
		_fight = 0.0
	_fight += delta
	_recoil(delta)
	_radars(delta, live)
	_doors_tick(delta, live)
	_hips_tick(delta, live)


func _recoil(delta: float) -> void:
	var d := float(h.get("recoil_m_per_mm", 0.0)) * float(h.get("gun_calibre_mm", 0.0))
	var kick := maxf(float(h.get("recoil_kick_s", 0.03)), 0.005)
	var ret := maxf(float(h.get("recoil_return_s", 0.2)), 0.01)
	slide_now = 0.0
	for s in _slide:
		var e: Array = _slide[s]
		e[2] += delta
		var n: Node3D = e[0]
		var t: float = e[2]
		var u := 0.0                                   # 0 home .. 1 fully back
		if t < kick:
			u = t / kick
		elif t < kick + ret:
			u = 1.0 - smoothstep(0.0, 1.0, (t - kick) / ret)
		if u <= 0.0:
			continue
		var mz: Node3D = m.muzzles[s]
		var back: Vector3 = -m.barrel(mz) * d * u           # world
		slide_now = maxf(slide_now, d * u)
		n.global_position += back
	for s in _spin:
		var e: Array = _spin[s]
		e[2] = move_toward(float(e[2]), 0.0, float(h.get("spin_rps", 20.0)) * TAU / maxf(float(h.get("spin_down_s", 1.5)), 0.05) * delta)
		e[3] = fmod(float(e[3]) + float(e[2]) * delta, TAU)
		var n: Node3D = e[0]
		var r: Transform3D = _rest[n]
		n.transform = Transform3D(r.basis * Basis(e[1], float(e[3])), r.origin)


func _radars(delta: float, live: bool) -> void:
	for r in _radar:
		var pod: Node3D = r[0]
		var want := 0.0
		var rate := float(h.get("radar_sweep_dps", 60.0))
		if live:
			var tgt = _contact()
			if tgt != null:
				var local: Vector3 = pod.get_parent().global_basis.inverse() * ((tgt as Vector3) - pod.global_position)
				var rest_f: Vector3 = (_rest[pod] as Transform3D).basis * Vector3(0, 0, 1)
				want = rad_to_deg(wrapf(atan2(local.x, local.z) - atan2(rest_f.x, rest_f.z), -PI, PI))
				want = clampf(want, -float(h.get("radar_track_limit_deg", 150.0)), float(h.get("radar_track_limit_deg", 150.0)))
				rate = float(h.get("radar_track_dps", 120.0))
			else:
				r[2] = float(r[2]) + delta * TAU * float(h.get("radar_sweep_dps", 60.0)) / maxf(4.0 * float(h.get("radar_sweep_deg", 70.0)), 1.0)
				want = float(h.get("radar_sweep_deg", 70.0)) * sin(float(r[2]))
		r[1] = move_toward(float(r[1]), want, rate * delta)
		radar_now = float(r[1])
		pod.transform = Transform3D(Basis(Vector3.UP, deg_to_rad(float(r[1]))) * (_rest[pod] as Transform3D).basis, (_rest[pod] as Transform3D).origin)


## What the radars look at: the aim point while fighting (a shot in the last radar_hold_s), else the
## nearest node in group "target" within radar_range_m, else nothing (sweep).
func _contact():
	if _fight < float(h.get("radar_hold_s", 4.0)):
		return m.aim_point
	var best = null
	var bd := float(h.get("radar_range_m", 300.0))
	for t in m.get_tree().get_nodes_in_group("target"):
		if t is Node3D:
			var d: float = (t as Node3D).global_position.distance_to(m.global_position)
			if d < bd:
				bd = d
				best = (t as Node3D).global_position
	return best


func _door_set(pod: Node3D, side: String) -> Dictionary:
	var rig: Rig = m.rig
	var panels := []
	for n in rig.ex:
		var j := str(rig.ex[n].get("joint", ""))
		if (j == "hatch" or j == "door") and _under(rig.nodes[n], pod):
			var lim: Dictionary = rig.ex[n].get("limits_deg", {})
			_keep(rig.nodes[n])
			panels.append([rig.nodes[n], "rig", lim])
	if panels.is_empty() and bool(h.get("door_panels", true)):
		panels = _build_panels(pod)
	return {"side": side, "panels": panels, "open": 0.0, "hold": 9.0}


## Two placeholder panels hinged at the top and bottom edges of the pod's front (tube) face.
func _build_panels(pod: Node3D) -> Array:
	var mi: MeshInstance3D = pod as MeshInstance3D
	if mi == null or mi.mesh == null:
		return []
	var box: AABB = mi.mesh.get_aabb()
	var mat: Material = mi.material_override
	if mat == null and mi.mesh.get_surface_count() > 0:
		mat = mi.get_active_material(0)
	var face_z := box.end.z + 0.01                       # tubes face model +Z (missile_port dir)
	var w := box.size.x * 0.92
	var hh := box.size.y * 0.46
	var th := clampf(box.size.z * 0.04, 0.02, 0.12)
	var out := []
	for k in [1.0, -1.0]:                               # top panel hinges on the top edge, bottom on the bottom
		var hinge := Node3D.new()
		hinge.name = "heft_door_%s" % ("top" if k > 0.0 else "bottom")
		var cy: float = box.get_center().y + k * box.size.y * 0.5
		hinge.position = Vector3(box.get_center().x, cy, face_z)
		pod.add_child(hinge)
		var p := MeshInstance3D.new()
		var bm := BoxMesh.new()
		bm.size = Vector3(w, hh, th)
		p.mesh = bm
		p.material_override = mat
		p.position = Vector3(0, -k * hh * 0.5, th * 0.5)
		hinge.add_child(p)
		_keep(hinge)
		out.append([hinge, "panel", k])
	return out


func _armed(side: String) -> bool:
	for w in m.active_weapons(side):
		if w["kind"] == "missiles":
			return true
	return false


func _doors_tick(delta: float, live: bool) -> void:
	for d in _doors:
		var armed: bool = live and _armed(d["side"])
		d["hold"] = 0.0 if armed else float(d["hold"]) + delta
		var want := 1.0 if armed or float(d["hold"]) < float(h.get("door_hold_s", 0.6)) else 0.0
		var spd := 1.0 / maxf(float(h.get("door_open_s" if want > float(d["open"]) else "door_close_s", 0.3)), 0.02)
		d["open"] = move_toward(float(d["open"]), want, spd * delta)
		doors_now = maxf(doors_now if d != _doors[0] else 0.0, float(d["open"]))
		var u := smoothstep(0.0, 1.0, float(d["open"]))
		for p in d["panels"]:
			var n: Node3D = p[0]
			var r: Transform3D = _rest[n]
			if p[1] == "panel":
				# top swings up, bottom swings down (about the pod's X), door_deg at full
				var a := deg_to_rad(float(h.get("door_deg", 100.0))) * u * (-1.0 if float(p[2]) > 0.0 else 1.0)
				n.transform = Transform3D(Basis(Vector3.RIGHT, a) * r.basis, r.origin)
			else:
				var lim: Dictionary = p[2]
				var deg := {}
				for ax in lim:
					var l: Array = lim[ax]
					deg[ax] = (float(l[0]) if absf(float(l[0])) > absf(float(l[1])) else float(l[1])) * u
				var b := Basis()
				for ax in deg:
					b = b * Basis({"x": Vector3.RIGHT, "y": Vector3.UP, "z": Vector3.BACK}[ax], deg_to_rad(deg[ax]))
				n.transform = Transform3D(b * r.basis, r.origin)


func _hips_tick(delta: float, live: bool) -> void:
	for e in _hips:
		var mount: Node3D = e[0]
		var w: Dictionary = e[1]
		var r: Transform3D = _rest[mount]
		if not live or not w.has("point"):
			continue
		var n: Node3D = w["node"]
		var b: Vector3 = m.barrel(n)
		var t: Vector3 = ((w["point"] as Vector3) - n.global_position).normalized()
		if b.angle_to(t) < 1e-4:
			continue
		var ax: Vector3 = b.cross(t).normalized()
		var ang: float = minf(b.angle_to(t), deg_to_rad(float(h.get("hip_max_deg", 10.0))))
		var pb: Basis = mount.get_parent().global_basis
		var local_ax: Vector3 = (pb.inverse() * ax).normalized()
		var cur: float = e[2]
		cur = move_toward(cur, ang, deg_to_rad(float(h.get("hip_follow_dps", 40.0))) * delta)
		e[2] = cur
		mount.transform = Transform3D(Basis(local_ax, cur) * r.basis, r.origin)
