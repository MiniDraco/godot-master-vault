extends VehicleBody3D
## Trucks (DESIGN.md §4.5): a VehicleBody3D built from the library vehicle's
## own wheel list (positions, radii, which axles steer and drive), its spec
## mass, power and traction. Controls are arcade-first with SnowRunner's
## deliberate drivetrain verbs layered on:
## - throttle / brake (W/S or RT/LT), reverse by holding brake at a stop;
## - steering: keys ramp (out 1.6/s, back 2.2/s, BeamNG) and every device gets
##   a speed-sensitive steering limit (BeamNG formula, strength in the menu);
## - range: AUTO or LOW (crawl: full torque, 15 km/h cap) on Tab / D-right;
## - diff lock (G / X) and AWD (T / B) as toggles that cost fuel;
## - winch (B / L3): aim the camera, it snaps to the nearest anchor in view;
##   R/F or D-up/D-down reel in and out. Pull capped at the hardpoint's kN;
## - chase camera: free look, recentres behind the truck after a delay on pad
##   (never fights the mouse), FOV opens a little with speed.
## - weight (heft.json "truck" + per-model): the engine spools up and the brakes build over a
##   fraction of a second, steering is slower on heavy trucks and at speed, and the body rides
##   on a spring over the chassis: it squats when you accelerate, dives when you brake and rolls
##   out of a turn, then settles with a little overshoot (visual; the cab eye rides with it).

signal exited(pos: Vector3, yaw: float)

var title := "Truck"
var cam_pref := "tp"
var main: Node
var rig: Rig
var occupied := false
var busy := ""
var spec := {}
var wheels: Array = []          # {w: VehicleWheel3D, driven, steered, axle, max_steer}
var range_mode := "AUTO"        # AUTO | LOW
var diff_lock := false
var awd := false
var awd_capable := false
var steer := 0.0                # -1..1 (right +)
var cam_yaw := 0.0              # offset from the truck's heading (rad)
var cam_pitch := -0.18
var _idle_look := 0.0
var fuel := 1.0
var fuel_l := 300.0
var l_per_100 := 30.0
var power_w := 180000.0
var traction_n := 30000.0
var gov := 25.0                 # m/s
var winch_hp: Node3D
var winch_kn := 40.0
var winch_anchor: Node3D
var winch_len := 0.0
var _cable: MeshInstance3D
var eye: Node3D
var half := Vector3.ONE
var drive_sign := 1.0           # Godot's VehicleBody3D drives toward +Z (checked in the smoke test)
var heft := {}
var _thr_s := 0.0               # spooled throttle / brake (0..1)
var _brk_s := 0.0
var _v_prev := 0.0
var _a_long := 0.0
var _a_lat := 0.0
var _bp := ImmSpringLite.new()  # sprung body pitch / roll (deg)
var _br := ImmSpringLite.new()
var _eye_rest := Vector3.ZERO
var _body_pivot := Vector3.ZERO


func setup(path: String) -> void:
	rig = Rig.load_glb(path)
	add_child(rig.root)
	spec = rig.scene_extras.get("specs", {})
	title = str(rig.scene_extras.get("name", "Truck"))
	heft = Heft.of("truck", path.get_file().get_basename())
	var json_path := path.get_basename() + ".json"
	var js: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(json_path)) if FileAccess.file_exists(json_path) else {}
	var si: Dictionary = js.get("spec_inputs", {})
	mass = float(spec.get("mass_t", si.get("mass_t", 8.0))) * 1000.0
	power_w = float(si.get("power_kw", 180)) * 1000.0
	gov = float(spec.get("top_speed_road_kmh", si.get("gov_kmh", 90))) / 3.6
	traction_n = float(si.get("mu", 0.55)) * mass * 9.8
	fuel_l = float(si.get("fuel_l", 300))
	l_per_100 = float(si.get("l_per_100km", 30))
	for hp in js.get("hardpoints", []):
		if hp.get("type") == "winch" and winch_hp == null:
			winch_hp = _anchor_at(hp["pos"])
			winch_kn = float(hp.get("pull_kN", 40))
		elif hp.get("type") == "cockpit_camera" and eye == null:
			eye = _anchor_at(hp["pos"])
	# wheels: one VehicleWheel3D per library wheel, the wheel mesh moved under it
	var n_driven := 0
	for wd in js.get("wheels", []):
		var node: Node3D = rig.nodes.get(wd["node"])
		var vw := VehicleWheel3D.new()
		var c: Array = wd["centre"]
		var travel: Array = wd.get("travel", [-0.1, 0.12])
		# mount point above the wheel so the loaded wheel sits near its modelled centre
		vw.wheel_rest_length = 0.3
		vw.position = Vector3(c[0], c[1] + 0.3 - 9.8 / (45.0 * 4.0), c[2])
		vw.wheel_radius = float(wd["radius"])
		vw.suspension_travel = travel[1] - travel[0]
		vw.suspension_stiffness = 45.0              # per unit mass (m/s^2 per m); off-road soft
		vw.suspension_max_force = mass * 9.8 * 1.5
		vw.damping_compression = 2.5
		vw.damping_relaxation = 3.5
		vw.wheel_friction_slip = 1.6
		vw.wheel_roll_influence = Heft.num(heft, "roll_influence", 0.06)   # arcade: resist rollover at full lock
		vw.use_as_traction = bool(wd.get("driven", false))
		vw.use_as_steering = float(wd.get("steer_deg", 0)) > 0
		add_child(vw)
		if node:
			node.owner = null
			node.get_parent().remove_child(node)
			vw.add_child(node)
			node.transform = Transform3D.IDENTITY
		wheels.append({"w": vw, "driven": vw.use_as_traction, "steered": vw.use_as_steering,
				"axle": int(wd.get("axle", 1)), "max_steer": deg_to_rad(float(wd.get("steer_deg", 0)))})
		n_driven += int(vw.use_as_traction)
	awd_capable = n_driven < wheels.size()
	traction_n *= float(si.get("driven_fraction", 0.65))
	# collider: the body box from the mesh, lifted off the wheels
	var hull: Array = js.get("specs", {}).get("geometry", {}).get("hull_box_m", [2.5, 3.0, 8.0])
	var clear := float(js.get("specs", {}).get("ground_clearance_m", 0.4))
	half = Vector3(hull[0], hull[1], hull[2]) * 0.5
	var cs := CollisionShape3D.new()
	var b := BoxShape3D.new()
	b.size = Vector3(hull[0], hull[1] - clear, hull[2])
	cs.shape = b
	cs.position = Vector3(0, clear + (hull[1] - clear) * 0.5, 0)
	add_child(cs)
	center_of_mass_mode = RigidBody3D.CENTER_OF_MASS_MODE_CUSTOM
	center_of_mass = Vector3(0, float(js.get("specs", {}).get("geometry", {}).get("cog_y_m", 1.2)) * 0.45, 0)
	if eye == null:
		eye = _anchor_at([0, 2.0, half.z * 0.6])
	if winch_hp == null:
		winch_hp = _anchor_at([0, 1.0, half.z])
	_eye_rest = eye.position
	_body_pivot = Vector3(0, clear, 0)                 # the body pivots about the axle line
	_bp.setup(Heft.num(heft, "body_hz", 1.5), Heft.num(heft, "body_z", 0.4))
	_br.setup(Heft.num(heft, "body_hz", 1.5), Heft.num(heft, "body_z", 0.4))
	cam_pref = "tp"


func _anchor_at(p: Array) -> Node3D:
	var a := Node3D.new()
	a.position = Vector3(p[0], p[1], p[2])
	add_child(a)
	return a


func fwd() -> Vector3:
	return global_basis.z * drive_sign


func heading_yaw() -> float:
	var f := fwd()
	return atan2(-f.x, -f.z)            # camera yaw that looks along f


func entry_point() -> Vector3:
	# driver's door: the vehicle's left (+X in library axes), at the cab
	return to_global(Vector3(half.x + 0.9, 0, eye.position.z - 0.3)) * Vector3(1, 0, 1) + Vector3(0, global_position.y, 0)


func occupy() -> void:
	occupied = true
	cam_yaw = 0.0


func speed() -> float:
	return linear_velocity.dot(fwd())


func tick(delta: float) -> Dictionary:
	if Controls.event("interact_hold") and absf(speed()) < 2.0:
		occupied = false
		_release_winch()
		_stop()
		exited.emit(entry_point(), heading_yaw())
		return {}
	var pad := Controls.device == "pad"
	var thr := Controls.raw("move_f")
	var brk := Controls.raw("move_b")
	if pad:                                        # RT = throttle (right hand), LT = brake (left)
		thr = maxf(thr, Controls.raw("secondary"))
		brk = maxf(brk, Controls.raw("primary"))
	var v := speed()
	_steer(delta, pad, v)
	if Controls.pressed("mode_next") or Controls.pressed("mode_prev"):
		range_mode = "LOW" if range_mode == "AUTO" else "AUTO"
	if Controls.pressed("util"):
		diff_lock = not diff_lock
	if Controls.pressed("util2") and awd_capable:
		awd = not awd
	# engine: power-limited force, capped by traction; LOW = full torque, 15 km/h cap
	var top := 15.0 / 3.6 if range_mode == "LOW" else gov
	var cap := traction_n * (1.0 if range_mode == "LOW" else 0.75)
	var want := 0.0
	var braking := 0.0
	# the engine spools (heft spool_s) and the brakes build (brake_ramp_s); letting go is quicker
	var spool := Heft.num(heft, "spool_s", 0.0)
	_thr_s = move_toward(_thr_s, thr, delta / maxf(spool if thr > _thr_s else spool * 0.4, 0.01))
	var bramp := Heft.num(heft, "brake_ramp_s", 0.0)
	var pedal := brk if v > 0.8 else (thr if v < -0.5 else 0.0)
	_brk_s = move_toward(_brk_s, pedal, delta / maxf(bramp if pedal > _brk_s else bramp * 0.5, 0.01))
	if thr > 0.05 and v > -0.5:
		want = _thr_s * minf(cap, power_w / maxf(absf(v), 2.0)) * clampf((top - v) / 2.0, 0.0, 1.0)
	elif brk > 0.05 and v < 0.8:
		want = -brk * minf(cap * 0.5, power_w / maxf(absf(v), 2.0)) * clampf((6.0 + v) / 2.0, 0.0, 1.0)  # reverse, 6 m/s cap
	if pedal > 0.05:
		braking = _brk_s
	var hand := Controls.held("jump")
	for w in wheels:                               # mud: much less grip (the range's mud slab)
		var body: Node = w["w"].get_contact_body()
		w["w"].wheel_friction_slip = 0.45 if body and body.is_in_group("mud") else 1.6
	_apply_drive(want * drive_sign, braking, hand)
	# fuel: distance-based burn, aids cost extra (SnowRunner)
	var burn := l_per_100 / 100000.0 * absf(v) * delta * (1.0 + 0.15 * float(diff_lock) + 0.15 * float(awd)) + 0.0002 * delta * thr
	fuel = maxf(fuel - burn / fuel_l, 0.0)
	_winch(delta)
	_body(delta)
	# camera: free look, pad recentres behind after a delay (only when moving)
	var look := Controls.take_look(delta)
	if look.length() > 0.01:
		_idle_look = 0.0
	else:
		_idle_look += delta
	cam_yaw = wrapf(cam_yaw - deg_to_rad(look.x), -PI, PI)
	cam_pitch = clampf(cam_pitch + deg_to_rad(look.y), -1.2, 0.5)
	if Controls.pressed("center") or (pad and _idle_look > Controls.settings["truck_auto_recentre_s"] and absf(v) > 3.0):
		cam_yaw = lerp_angle(cam_yaw, 0.0, clampf(delta * 2.5, 0, 1))
		cam_pitch = lerpf(cam_pitch, -0.18, clampf(delta * 2.5, 0, 1))
	return {"fp": eye, "pivot": global_position + Vector3(0, half.y * 1.6, 0) + fwd() * clampf(v * 0.15, -1, 3),
		"dist": half.z * 2.0 + 4.0 + clampf(absf(v) * 0.12, 0, 4), "yaw": heading_yaw() + cam_yaw,
		"pitch": cam_pitch, "lag": 0.18, "speed": absf(v), "fov_kick": 8.0}


func _steer(delta: float, pad: bool, v: float) -> void:
	var raw := Controls.raw("move_r") - Controls.raw("move_l")
	var input := Controls.shape(Vector2(raw, 0), Controls.settings["move_curve"]).x if pad else raw
	# speed-sensitive limit: full lock to 5 m/s, fading to a floor by 25 m/s
	var a: float = Controls.settings["truck_steer_assist"]
	var floor_ := lerpf(1.0, 0.25, a)
	var lim := clampf(1.0 - (absf(v) - 5.0) / 20.0 * (1.0 - floor_), floor_, 1.0)
	var target := input * lim
	# heavier trucks steer slower, and slower again at speed (heft steer_*)
	var heavy := 1.0 - Heft.num(heft, "steer_speed_k", 0.0) * clampf(absf(v) / 25.0, 0.0, 1.0)
	if pad:
		steer = move_toward(steer, target, Heft.num(heft, "steer_pad", 4.0) * heavy * delta)
	else:
		var back := signf(target) != signf(steer) or absf(target) < absf(steer)
		steer = move_toward(steer, target, Heft.num(heft, "steer_back" if back else "steer_out", 2.2 if back else 1.6) * heavy * delta)
	for w in wheels:
		if w["steered"]:
			w["w"].steering = -steer * w["max_steer"]


## Open diff: on an axle where one wheel has lost grip, both get a quarter
## (the slipping wheel takes it all). Locked: drive splits over every driven
## wheel that is touching. AWD adds the undriven axles.
func _apply_drive(force: float, braking: float, hand: bool) -> void:
	var driven := []
	for w in wheels:
		if w["driven"] or awd:
			driven.append(w)
	var axles := {}
	for w in driven:
		axles[w["axle"]] = axles.get(w["axle"], []) + [w]
	var per := force / maxf(driven.size(), 1)
	for w in wheels:
		w["w"].engine_force = 0.0
	for ax in axles:
		var ws: Array = axles[ax]
		var slip := false
		for w in ws:
			if not w["w"].is_in_contact() or w["w"].get_skidinfo() < 0.3:
				slip = true
		for w in ws:
			var f := per
			if slip and not diff_lock:
				f *= 0.25
			elif slip and diff_lock and not w["w"].is_in_contact():
				f = 0.0
			w["w"].engine_force = f
	# VehicleWheel3D.brake caps the rolling-friction IMPULSE per physics tick
	# (N*s), not a force: mass * 0.025 is about 6 m/s^2 of service braking.
	for w in wheels:
		var b := braking * mass * 0.025
		if hand and w["axle"] > 1:
			b = mass * 0.03
		w["w"].brake = b


func _stop() -> void:
	for w in wheels:
		w["w"].engine_force = 0.0
		w["w"].brake = mass * 0.02


func idle_tick(delta: float) -> void:
	_stop()
	_thr_s = 0.0
	_brk_s = 0.0
	_body(delta)


## The sprung body (visual): squat / dive on the longitudinal acceleration, roll out of the turn on
## the lateral one, through a damped spring so it settles with a little overshoot. The cab eye rides
## with it. Wheels and the collider are the physics body's, untouched.
func _body(delta: float) -> void:
	if rig == null or delta <= 0.0:
		return
	var v := speed()
	var al := (v - _v_prev) / delta
	_v_prev = v
	_a_long = lerpf(_a_long, clampf(al, -15.0, 15.0), clampf(delta * 10.0, 0.0, 1.0))
	var yaw_rate := angular_velocity.dot(global_basis.y)
	_a_lat = lerpf(_a_lat, clampf(v * yaw_rate, -12.0, 12.0), clampf(delta * 10.0, 0.0, 1.0))
	# library axes: +Z forward, +X the truck's left. +x rotation = nose down; +z = left side up (leans right)
	var p := _bp.step(delta, -_a_long * Heft.num(heft, "pitch_k", 0.0))
	var r := _br.step(delta, _a_lat * Heft.num(heft, "roll_k", 0.0))
	var rot := Basis.from_euler(Vector3(deg_to_rad(clampf(p, -6.0, 6.0)), 0.0, deg_to_rad(clampf(r, -7.0, 7.0))))
	var xf := Transform3D(rot, _body_pivot - rot * _body_pivot)
	rig.root.transform = xf
	if eye:
		eye.position = xf * _eye_rest
	# cargo that rides in the body (the folded loader the host parents here) moves with it; a
	# transform someone else set since the last tick is taken as its new rest
	for c in get_children():
		if c is Walker:
			var last = c.get_meta("_ride_last") if c.has_meta("_ride_last") else null   # a null default counts as none: it would log an error
			if last == null or not (c.transform as Transform3D).is_equal_approx(last):
				c.set_meta("_ride_rest", c.transform)
			var t: Transform3D = xf * (c.get_meta("_ride_rest") as Transform3D)
			c.transform = t
			c.set_meta("_ride_last", t)


## A small damped spring (x'' = -w^2 (x - target) - 2 z w x'), so the truck needs nothing from immersion/.
class ImmSpringLite:
	var x := 0.0
	var v := 0.0
	var w := TAU * 1.5
	var z := 0.4

	func setup(hz: float, damping: float) -> void:
		w = TAU * hz
		z = damping

	func step(dt: float, target: float) -> float:
		var n := clampi(int(ceil(dt * w / 0.4)), 1, 8)
		var h := dt / n
		for i in n:
			v += (-w * w * (x - target) - 2.0 * z * w * v) * h
			x += v * h
		return x


func _winch(delta: float) -> void:
	if Controls.pressed("util3"):
		if winch_anchor:
			_release_winch()
		else:
			_attach_winch()
	if winch_anchor == null:
		return
	winch_len = clampf(winch_len + (Controls.raw("aux_down") - Controls.raw("aux_up")) * 1.2 * delta, 1.0, 40.0)
	var from := winch_hp.global_position
	var to := winch_anchor.global_position
	var d := from.distance_to(to)
	if d > winch_len:
		var f := minf((d - winch_len) * mass * 3.0, winch_kn * 1000.0)
		apply_force((to - from).normalized() * f, from - global_position)
	var im := ImmediateMesh.new()
	im.surface_begin(Mesh.PRIMITIVE_LINES)
	im.surface_add_vertex(from)
	im.surface_add_vertex(to)
	im.surface_end()
	_cable.mesh = im


## Snap to the winch anchor nearest the camera's line of sight (SnowRunner
## pad complaint: never make the player cycle through anchor points).
func _attach_winch() -> void:
	var cam: Camera3D = main.cam.cam
	var best: Node3D = null
	var best_a := deg_to_rad(35.0)
	for a in get_tree().get_nodes_in_group("winch_anchor"):
		var to: Vector3 = a.global_position - cam.global_position
		if a.global_position.distance_to(winch_hp.global_position) > 30.0:
			continue
		var ang := to.angle_to(-cam.global_basis.z)
		if ang < best_a:
			best_a = ang
			best = a
	if best:
		winch_anchor = best
		winch_len = winch_hp.global_position.distance_to(best.global_position)
		_cable = MeshInstance3D.new()
		_cable.top_level = true
		var m := StandardMaterial3D.new()
		m.albedo_color = Color("ffd27a")
		m.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
		_cable.material_override = m
		add_child(_cable)
		_cable.global_transform = Transform3D.IDENTITY


func _release_winch() -> void:
	winch_anchor = null
	if _cable:
		_cable.queue_free()
		_cable = null


func hud() -> Dictionary:
	var v := speed()
	var lines := ["%4.0f km/h   range %s   steer %+.2f" % [v * 3.6, range_mode, steer],
		"diff lock %s   AWD %s   fuel %d %%" % ["ON" if diff_lock else "off",
			("ON" if awd else "off") if awd_capable else "always", int(fuel * 100)]]
	if winch_anchor:
		lines.append("winch: %.1f m cable, pull up to %d kN" % [winch_len, int(winch_kn)])
	return {"title": title, "lines": lines, "bars": {"fuel": fuel},
		"hints": [["move_f", "throttle"], ["move_b", "brake / reverse"], ["move_l", "steer"],
			["jump", "handbrake"], ["mode_next", "range AUTO/LOW"], ["util", "diff lock"],
			["util2", "AWD"], ["util3", "winch (aim at a post)"], ["aux_up", "reel in"],
			["interact", "hold: get out"]]}
