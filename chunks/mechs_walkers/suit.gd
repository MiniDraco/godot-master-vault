extends Walker
## Power armour (DESIGN.md §4.2): the pilot's own controls with weight added.
## - Same buttons as on foot; slower acceleration, heavier camera.
## - The legs follow the view at a capped rate; the waist twists (within its
##   GLB limit) to cover the difference, so the view never lags the mouse.
## - Sprint is the suit's "run" (spec 3.96 m/s) with the Gears trick: a
##   modest speed gain sold by FOV, shake and footfall rumble. Sprint heats
##   the suit (spec: 67 s before overheat); at 100 % sprint stops, walking
##   never does (Fallout lesson: power gates sprint, not movement).
## - Falls never hurt; a hard landing shakes and thumps (Fallout).
## - Weight (heft.json "suit"): starts and stops are jerk-limited (a short slide to a stop),
##   the legs' turn rate builds up, steps surge the ground speed a little, slopes slow the climb.
## - Board from behind: tap interact, the back hatch swings open (GLB hatch
##   joint, -90..0 deg), you step in, it closes. Hold interact to step out.
## - Hands: LMB / LT uses the LEFT hand's item, RMB / RT the RIGHT's; that
##   arm comes up while held, and the right hand also pulls the camera in
##   (aim). Items come from the suit sidecar: a forearm grapple or shield on
##   the left, the backpack pintle gun (weapons library id) or a carried
##   rifle on the right, fists on both. Same swap verbs as the mech: 1-4 /
##   wheel / Tab / D-pad pick a set, Q / LB and Z / RB cycle one hand.
##   (No suit-scale hand-held models exist yet: handheld/ is mech-scale.)

var spec := {}
var walk_speed := 2.2          # between spec walk 1.26 and run 3.96; tuning value
var run_speed := 3.96
var yaw := 0.0                 # view yaw (camera); legs chase it
var pitch := 0.0
var heat := 0.0                # 0..1
var overheated := false
var eye: Node3D
var _t := 0.0
var _hatch := 0.0              # 0 closed .. 1 open
var _air_v := 0.0
var _aim := 0.0
var _aim_l := 0.0
var items := {"L": [], "R": []}   # side -> [{name, kind, rof, cool}]
var sel := {"L": 0, "R": 0}
var group := 0
var shots := 0
var tracers: Array = []
var grapple_pulls := 0
var _dr := Heft.Drive2.new()
var _legs := Heft.Slew.new()


func setup(path: String) -> void:
	load_model(path)
	heft = Heft.of("suit")
	title = "Power armour: " + str(rig.scene_extras.get("name", "suit"))
	spec = rig.scene_extras.get("specs", {})
	run_speed = float(spec.get("speed_ms", {}).get("run", 3.96))
	var side_json := path.get_basename() + ".json"
	var txt := FileAccess.get_file_as_string(side_json).to_lower() if FileAccess.file_exists(side_json) else ""
	var js = JSON.parse_string(txt) if txt != "" else {}
	if txt.contains("grapple"):
		items["L"].append({"name": "forearm grapple", "kind": "grapple", "rof": 1.0, "cool": 0.0})
	if txt.contains("shield"):
		items["L"].append({"name": "breaching shield", "kind": "shield", "rof": 1.0, "cool": 0.0})
	var gun = js.get("weapon") if js is Dictionary else null
	if gun:
		items["R"].append({"name": "pintle " + str(gun).split("_")[0].to_upper(), "kind": "gun", "rof": 3.0, "cool": 0.0})
	items["R"].append({"name": "carried rifle", "kind": "gun", "rof": 8.0, "cool": 0.0})
	for side in items:
		items[side].append({"name": "fist", "kind": "fist", "rof": 1.5, "cool": 0.0})
	cam_pref = "fp"


func _ready() -> void:
	fit_collider(Vector3(0.7, 1.0, 0.7))
	heading = rotation.y
	yaw = heading
	# eye = pilot eye (1.62 m) + the suit's lift (foot plate height)
	var lift := float(rig.scene_extras.get("lift_m", 0.44))
	eye = anchor_on("head", global_position + Vector3(0, 1.62 + lift, 0) + fwd() * 0.08)
	hide_in_fp(["head", "upper_torso", "back_hatch", "backpack"])


func entry_point() -> Vector3:
	return global_position - fwd() * 0.9


func occupy() -> void:
	super()
	busy = "board"
	_t = 0.0
	yaw = heading
	pitch = 0.0


func tick(delta: float) -> Dictionary:
	_t += delta
	if busy == "board":                       # hatch open -> step in -> close
		_hatch = clampf(_t / 0.5, 0, 1) if _t < 0.9 else clampf(1.0 - (_t - 0.9) / 0.5, 0, 1)
		_pose_hatch()
		if _t > 1.4:
			busy = ""
	elif busy == "exit":
		_hatch = clampf(_t / 0.5, 0, 1)
		_pose_hatch()
		if _t > 0.8:
			finish_exit(entry_point())
			busy = "close"
			_t = 0.0
	elif Controls.event("interact_hold"):
		busy = "exit"
		_t = 0.0
	var can_move := busy == ""
	var look := Controls.take_look(delta) if can_move else Vector2.ZERO
	var aiming := Controls.held("secondary") and can_move   # right hand (RMB / RT)
	var left := Controls.held("primary") and can_move      # left hand (LMB / LT)
	_aim = move_toward(_aim, 1.0 if aiming else 0.0, delta * 5.0)
	_aim_l = move_toward(_aim_l, 1.0 if left else 0.0, delta * 5.0)
	var sens := lerpf(1.0, 0.75, _aim)                    # the right hand aims: slower look, camera in
	yaw -= deg_to_rad(look.x * sens)
	pitch = clampf(pitch + deg_to_rad(look.y * sens), deg_to_rad(-70), deg_to_rad(70))
	# legs chase the view at a capped rate; waist covers the gap within its limit
	var diff := rad_to_deg(wrapf(yaw - heading, -PI, PI))
	heading += deg_to_rad(_legs.step(0.0, diff, delta, Heft.num(heft, "turn_dps", 200.0), Heft.num(heft, "turn_ramp_s", 0.0)))
	rotation.y = heading
	var twist := rad_to_deg(wrapf(yaw - heading, -PI, PI))
	rig.pose("upper_torso", {"y": twist, "x": -rad_to_deg(pitch) * 0.2})
	rig.pose("head", {"x": -rad_to_deg(pitch) * 0.5})
	if can_move:
		brace_grab_tap()                                    # interact tap: grab / let go (brace.gd)
	var mv := Controls.move() if can_move else Vector2.ZERO
	if heat >= 1.0:
		overheated = true
	elif heat < 0.6:
		overheated = false                                  # hysteresis: cool to 60 % before running again
	var running := Controls.state("sprint") and mv.y > 0.3 and not overheated and not aiming
	var speed := run_speed if running else walk_speed * (0.6 if aiming else 1.0)
	var view := Basis(Vector3.UP, yaw)
	var wish := view * Vector3(mv.x, 0, -mv.y) * speed
	var along := Vector2(wish.x, wish.z).normalized() if wish.length() > 0.05 else Vector2(velocity.x, velocity.z).normalized()
	var fwd2 := Vector2(-global_basis.z.x, -global_basis.z.z).normalized()
	wish *= Heft.slope_target(1.0, grade * fwd2.dot(along), heft)      # slope along the motion (forward grade x cos)
	if brace:
		wish = brace.limit(wish)                            # a heavy load slows the walk away from it
	var flat0 := Vector2(velocity.x, velocity.z)
	if _dr.v.distance_to(flat0) > 0.5:
		_dr.v = flat0                                       # pushed, grappled, hit a wall
	var ground: Vector2
	if is_on_floor():
		ground = _dr.step(Vector2(wish.x, wish.z), delta, Heft.num(heft, "acc", 5.0), Heft.num(heft, "brake", 8.0), Heft.num(heft, "acc_ramp_s", 0.0))
	else:
		ground = flat0.move_toward(Vector2(wish.x, wish.z), 1.0 * delta)
		_dr.v = ground
	ground *= Heft.surge(gait_phase, ground.length() / walk_speed, heft)
	velocity.x = ground.x
	velocity.z = ground.y
	var was_air := not is_on_floor()
	if is_on_floor() and can_move and Controls.pressed("jump"):
		velocity.y = sqrt(2.0 * 9.8 * float(spec.get("jump_m", 0.35)))
	_air_v = minf(_air_v, velocity.y)
	fall(delta)
	move_and_slide()
	track_grade(delta)
	brace_step("suit", wish, delta)
	if was_air and is_on_floor() and _air_v < -3.0:          # landing thump, no damage
		main.cam.add_trauma(clampf(-_air_v / 14.0, 0.15, 0.7))
		Controls.rumble(0.4, 0.8, 0.25)
	if is_on_floor():
		_air_v = 0.0
	heat = clampf(heat + (delta / 67.0 if running else -delta / 30.0), 0.0, 1.0)
	var step_m := gait_step(Vector2(velocity.x, velocity.z).length(), delta, false)   # held up / blocked: fewer / no steps
	var flat := step_m / maxf(delta, 1e-4)
	var fell := gait(step_m, stride_for(flat, walk_speed, 2.2, 0.6), clampf(flat / walk_speed, 0, 1.2))
	footfall_fx(fell, flat / walk_speed)
	if can_move:
		_hands(delta, {"L": left, "R": aiming})
	# arms: each comes up while its hand is in use
	for side in ["L", "R"]:
		var up := _aim if side == "R" else _aim_l
		rig.pose("upper_arm_" + side, {"x": lerpf(0.0, -80.0 - rad_to_deg(pitch), up)})
		rig.pose("lower_arm_" + side, {"x": lerpf(-15.0, -10.0, up)})
	var bob := Vector3(sin(gait_phase) * 0.03, absf(cos(gait_phase)) * 0.05, 0) * clampf(flat / walk_speed, 0, 1.3)
	return {"fp": eye, "pivot": global_position + Vector3(0, size.y * 0.85, 0),
			"dist": lerpf(3.4, 2.0, _aim), "shoulder": 0.65, "yaw": yaw, "pitch": pitch, "lag": 0.12,
			"bob": bob, "speed": flat, "fov_kick": 10.0 if running else (-15.0 * _aim)}


## Item selection (shared verbs) and use. Guns trace from the hand toward the
## view's aim point; the grapple pulls the suit toward what it hits (25 m).
func _hands(delta: float, use: Dictionary) -> void:
	var wi := Controls.weapon_input()
	if wi["group"] >= 0 or wi["step"] != 0:
		group = posmod(wi["group"] if wi["group"] >= 0 else group + int(signf(wi["step"])), 3)
		for side in items:
			sel[side] = mini(group, items[side].size() - 1)
	for side in ["L", "R"]:
		if wi[side]:
			sel[side] = (sel[side] + 1) % items[side].size()
		for it in items[side]:
			it["cool"] = maxf(it["cool"] - delta, 0.0)
		var it: Dictionary = items[side][sel[side]]
		if not use[side] or it["cool"] > 0.0:
			continue
		it["cool"] = 1.0 / it["rof"]
		var hand: Node3D = rig.nodes.get("hand_" + side, eye)
		var dir := Basis(Vector3.UP, yaw) * Basis(Vector3.RIGHT, pitch) * Vector3.FORWARD
		var q := PhysicsRayQueryParameters3D.create(eye.global_position, eye.global_position + dir * 300.0)
		q.exclude = [get_rid()]
		var hit := get_world_3d().direct_space_state.intersect_ray(q)
		var to: Vector3 = hit["position"] if not hit.is_empty() else eye.global_position + dir * 300.0
		match it["kind"]:
			"gun":
				shots += 1
				_line(hand.global_position, to, 0.06)
				main.cam.add_trauma(0.04)
			"grapple":
				if not hit.is_empty() and to.distance_to(global_position) < 25.0:
					_line(hand.global_position, to, 0.35)
					velocity += (to - global_position).normalized() * 9.0 + Vector3.UP * 2.0
					grapple_pulls += 1
			"fist", "shield":
				main.cam.add_trauma(0.06)
		Controls.rumble(0.25 if side == "L" else 0.0, 0.0 if side == "L" else 0.25, 0.05)
	for tr in tracers.duplicate():
		tr[1] -= delta
		if tr[1] <= 0:
			tr[0].queue_free()
			tracers.erase(tr)


func _line(a: Vector3, b: Vector3, life: float) -> void:
	var mi := MeshInstance3D.new()
	var im := ImmediateMesh.new()
	var mat := StandardMaterial3D.new()
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.albedo_color = Color("ffd27a")
	im.surface_begin(Mesh.PRIMITIVE_LINES, mat)
	im.surface_add_vertex(a)
	im.surface_add_vertex(b)
	im.surface_end()
	mi.mesh = im
	mi.top_level = true
	add_child(mi)
	mi.global_transform = Transform3D.IDENTITY
	tracers.append([mi, life])


func drive_speed() -> float:
	return _dr.v.length() * signf(Vector3(_dr.v.x, 0.0, _dr.v.y).dot(fwd()) + 0.001)


func item_label(side: String) -> String:
	return items[side][sel[side]]["name"] if not items[side].is_empty() else "-"


func _pose_hatch() -> void:
	rig.pose("back_hatch", {"y": -90.0 * _hatch})


func idle_tick(delta: float) -> void:
	if busy == "close":
		_t += delta
		_hatch = clampf(1.0 - _t / 0.5, 0, 1)
		_pose_hatch()
		if _t > 0.5:
			busy = ""
	super(delta)


func hud() -> Dictionary:
	var flat := Vector2(velocity.x, velocity.z).length()
	return {"title": title, "helmet": true,
		"lines": ["speed %.1f m/s (run %.2f)" % [flat, run_speed],
			"suit heat %d %%%s" % [int(heat * 100), "  OVERHEAT: walk only" if heat >= 1.0 else ""],
			"waist twist %+.0f deg" % rad_to_deg(wrapf(yaw - heading, -PI, PI))],
		"bars": {"heat": heat}, "weapons": {"L": item_label("L"), "R": item_label("R")},
		"hints": [["primary", "left hand"], ["secondary", "right hand (aim)"], ["weapon_1", "sets 1-3 / wheel"],
			["layer_l", "next L item"], ["layer_r", "next R item"], ["sprint", "run (heats)"], ["jump", "hop"],
			["interact", "hold: step out"], ["camera", "1st/3rd"]]}
