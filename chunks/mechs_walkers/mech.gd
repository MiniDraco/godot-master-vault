extends Walker
## Mech (DESIGN.md §4.3), MechWarrior-style with the modern options.
## - Legs and torso are separate. Move input drives the legs (throttle +
##   turn); look input moves the VIEW, and the aim point is what the screen
##   centre covers (camera ray, first hit or 800 m). The torso twists after it
##   at the chassis twist rate, within the waist's GLB limits; the arm guns
##   slew their real barrels onto the aim point (shoulder + wrist, damped
##   least squares through the rig, GLB limits) at the class arm rate, so the
##   green arm markers chase the centre and settle on it. A marker turns red
##   while that gun can't reach the aim point (joint limit). Hip guns and
##   missile pods swivel a few degrees around their own barrel. Every shot
##   leaves along its barrel, never straight to the reticle.
## - Throttle: persistent (W/S step it, X zero) by default on mouse+keys;
##   hold-to-move by default on pad (stick = speed). Both in the menu.
## - Pad assist (on by default): while moving, the legs swing under the
##   torso so a stick player never has to manage two headings.
## - C / R3 centres the torso to the legs, F / D-down the legs to the torso.
## - Arm lock (hold Shift / L3, or toggle with G / X): arms follow the torso.
## - Weapons: LMB / LT fires the LEFT side, RMB / RT the RIGHT (one button per
##   side, AC6). Each side has slots from the GLB hardpoints (arm gun, shoulder
##   missiles, hip gun). Groups: 1 arm guns, 2 missiles, 3 hip guns, 4 all
##   (alpha); wheel / Tab / D-pad right-left cycle the group; Q / LB and
##   Z / RB cycle one side. The HUD shows each side's active weapon.
## - Heat: firing and boosting heat; 100 % shuts the mech down for 3 s.
## - Weight: turn and twist rates fall with class; footfalls shake and rumble. Per-class heft
##   (heft.json): speed is jerk-limited (the acceleration builds and eases out, braking has its
##   own rate), the leg turn rate ramps in and coasts out, the torso twist rate builds up, ground
##   speed surges a little on each step (feet stay planted: the gait follows the real distance),
##   and slopes slow the climb and pull on the way down. Top speeds, turn and twist rates, arm
##   slew and weapons are the class table's, unchanged.
## - Small mechs board through the rear 45-degree pod (cockpit/samples/pod_45,
##   slides out the back by the GLB's boarding.slide_m and its hatch opens per
##   boarding.open_deg); mid and giant are climbed to the hatch.

const CLASS := {
	"small": {"top": 9.0, "rev": 4.0, "acc": 3.5, "turn": 70.0, "twist": 110.0, "stomp": 0.10, "cam": 9.0, "rof": 4.0, "arm": 120.0, "heat_shot": 0.05},
	"mid": {"top": 7.0, "rev": 3.0, "acc": 2.0, "turn": 40.0, "twist": 70.0, "stomp": 0.20, "cam": 15.0, "rof": 3.0, "arm": 80.0, "heat_shot": 0.06},
	"giant": {"top": 5.5, "rev": 2.0, "acc": 0.9, "turn": 16.0, "twist": 30.0, "stomp": 0.38, "cam": 40.0, "rof": 2.0, "arm": 45.0, "heat_shot": 0.07},
}

var cls := "small"
var P: Dictionary
var throttle := 0.0            # -rev/top .. 1 (persistent mode)
var speed := 0.0               # signed forward speed
var aim_yaw := 0.0             # wanted torso yaw vs legs (deg)
var aim_pitch := 0.0
var torso_yaw := 0.0           # actual (deg), chases aim at the twist rate
var torso_pitch := 0.0
var twist_lim := [-90.0, 90.0]
var pitch_lim := [-15.0, 15.0]
var arm_lock_toggle := false
var heat := 0.0
var shutdown := 0.0
var boost := 0.0
var eye: Node3D
var aim_point := Vector3.ZERO
var arm_points := {}           # side -> where that arm gun's barrel points (world)
var arm_q := {"L": {"sx": 0.0, "sz": 0.0, "wx": 0.0, "wy": 0.0}, "R": {"sx": 0.0, "sz": 0.0, "wx": 0.0, "wy": 0.0}}
var arm_reach := {"L": true, "R": true}
var sway := {}                 # side -> aim error set by damage (regions): Vector2 deg (yaw, pitch) or Vector3 world offset at the target   # the arm's solved pose puts its barrel on the aim point
var muzzles := {}              # side -> Node3D (arm gun muzzle)
var weapons := {"L": [], "R": []} # side -> [{name, kind, node, rof, heat, salvo, cool}]
var sel := {"L": 0, "R": 0}    # index into weapons[side]; -1 = all on that side
var group := 0                 # last group picked: 0 arm, 1 missiles, 2 hip, 3 all
var fired: Array = []          # this tick's shots [{side, weapon, from, to}] for other modules
var _cool := {"L": 0.0, "R": 0.0}
var _t := 0.0
var pod: Node3D
var pod_rig: Rig
var pod_open := {}             # hatch node -> {axis: open deg}, from the pod GLB's root extras "boarding"
var pod_slide_m := 1.4         # how far the pod slides out the back (boarding.slide_m)
## Steps per second at top speed (stride_for): heavier classes stride longer and slower.
const CADENCE := {"small": 2.8, "mid": 1.4, "giant": 0.75}
const POD_SHOULDER_OUT_M := 0.13   # left shoulder pod moved out this far when a pod is fitted (clears at 0.11)
var pod_rest := Vector3.ZERO
var hatch: Node3D
var climb_from := Vector3.ZERO
var tracers: Array = []
var shots := 0


func setup(path: String, mech_class: String, pod_path := "") -> void:
	load_model(path)
	cls = mech_class
	P = CLASS[cls]
	heft = Heft.of(cls)
	title = "%s mech: %s" % [cls.capitalize(), path.get_file().get_basename().trim_prefix("clear_")]
	cam_pref = "fp"
	if pod_path != "":
		var pr := Rig.load_glb(pod_path)
		if pr:
			pod = pr.root
			pod_rig = pr
			for n in pr.ex:
				if pr.ex[n].has("boarding"):
					pod_open = pr.ex[n]["boarding"].get("open_deg", {})
					pod_slide_m = float(pr.ex[n]["boarding"].get("slide_m", pod_slide_m))
			for n in pr.nodes:                             # the sealed shell is all round the eye
				if String(n).begins_with("pod_shell__") and pr.nodes[n] is VisualInstance3D:
					pr.nodes[n].layers = CamRig.FP_HIDDEN
			rig.nodes["upper_torso"].add_child(pod)


func _ready() -> void:
	fit_collider(Vector3(0.55, 1.0, 0.5))
	heading = rotation.y
	var tl := rig.limits("upper_torso", "y")
	if tl.size() == 2:
		twist_lim = tl
	var pl := rig.limits("upper_torso", "x")
	if pl.size() == 2:
		pitch_lim = pl
	for n in rig.ex:
		var hp := str(rig.ex[n].get("hardpoint", ""))
		if hp == "cockpit_camera" and eye == null:
			eye = rig.nodes[n]
		elif hp == "weapon":
			var parent := String(rig.nodes[n].get_parent().name)
			if parent.begins_with("hand_") or parent.begins_with("lower_arm_"):
				muzzles[parent.right(1)] = rig.nodes[n]
		elif hp == "climb_point" and hatch == null and String(rig.nodes[n].get_parent().name) == "upper_torso":
			hatch = rig.nodes[n]
	if eye == null:
		eye = anchor_on("head", global_position + Vector3(0, size.y * 0.9, 0))
	if pod and rig.nodes.has("att_back_pack"):
		rig.nodes["att_back_pack"].visible = false        # the pod capsule fills its space
	var sp: Node3D = rig.nodes.get("att_shoulder_pod_L") if pod else null
	if sp:                                                 # clear the pod shell roof (model +X; cockpit-kit)
		sp.position += sp.get_parent().global_basis.inverse() * (rig.root.global_basis * Vector3(POD_SHOULDER_OUT_M, 0, 0))
		if rig.rest.has("att_shoulder_pod_L"):
			rig.rest["att_shoulder_pod_L"] = Transform3D(rig.rest["att_shoulder_pod_L"].basis, sp.position)
	if pod:
		# the pod sits in the torso, couch facing forward, eye near the torso centre
		var torso: Node3D = rig.nodes["upper_torso"]
		pod.global_position = torso.global_position + Vector3(0, -0.35, 0) - fwd() * 0.2
		pod.global_rotation = model.global_rotation
		pod_rest = pod.position
	if hatch == null:
		hatch = anchor_on("upper_torso", global_position + Vector3(0, size.y * 0.7, 0) - fwd() * size.z * 0.4)
	_build_weapons()
	_l_pose_setup()
	if heft.has("parts"):
		parts_anim = MechPartsAnim.new(self, heft["parts"])   # doors, radar, gun recoil (visual, after the shot)


## One slot per weapon / missile hardpoint, by side (hardpoint parent _L/_R,
## else the side of the model it sits on). Arm guns first, then missiles,
## then hip/shoulder guns. Arm guns keep the class rate of fire and heat so
## the destruction module's shot hook (P.rof, _cool, arm_points) still holds.
const KIND_ORDER := ["arm", "missiles", "hip"]

func _build_weapons() -> void:
	for n in rig.ex:
		var hp := str(rig.ex[n].get("hardpoint", ""))
		if hp != "weapon" and hp != "missile_port":
			continue
		var node: Node3D = rig.nodes[n]
		var parent := String(node.get_parent().name)
		var side := parent.right(1) if parent.ends_with("_L") or parent.ends_with("_R") else ("L" if node.position.x > 0 else "R")
		var kind := "missiles" if hp == "missile_port" else ("arm" if parent.begins_with("hand_") or parent.begins_with("lower_arm_") else "hip")
		var w := {"kind": kind, "node": node, "cool": 0.0, "salvo": 1,
			"name": {"arm": "arm gun", "missiles": "missile pod", "hip": "hip gun"}[kind] if not parent.begins_with("att_shoulder") or kind == "missiles" else "shoulder gun",
			"rof": P["rof"], "heat": P["heat_shot"]}
		if kind == "missiles":
			w.merge({"rof": 0.8, "heat": P["heat_shot"] * 2.5, "salvo": 4}, true)
		elif kind == "hip":
			w.merge({"rof": P["rof"] * 1.5, "heat": P["heat_shot"] * 0.6}, true)
		weapons[side].append(w)
	for side in weapons:
		weapons[side].sort_custom(func(a, b): return KIND_ORDER.find(a["kind"]) < KIND_ORDER.find(b["kind"]))


func active_weapons(side: String) -> Array:
	var ws: Array = weapons[side]
	if ws.is_empty():
		return []
	return ws if sel[side] < 0 else [ws[clampi(sel[side], 0, ws.size() - 1)]]


func weapon_label(side: String) -> String:
	var ws: Array = weapons[side]
	if ws.is_empty():
		return "-"
	# a slot may carry "hud" (e.g. " 24/30" or " RELOAD 1.2s"); pve/ PlayerAmmo fills it
	return "ALL (%d)" % ws.size() if sel[side] < 0 else ws[sel[side]]["name"] + str(ws[sel[side]].get("hud", ""))


## Group g on both sides: the slot of that kind where the side has one
## (otherwise it keeps what it had); group 3 = everything on that side.
func select_group(g: int) -> void:
	group = posmod(g, 4)
	for side in weapons:
		if group == 3:
			sel[side] = -1 if weapons[side].size() > 0 else 0
			continue
		for i in weapons[side].size():
			if weapons[side][i]["kind"] == KIND_ORDER[group]:
				sel[side] = i
				break


func _select_input() -> void:
	var wi := Controls.weapon_input()
	if wi["group"] >= 0:
		select_group(wi["group"])
	elif wi["step"] != 0:
		# skip groups no side can use, so the wheel never lands on nothing
		for k in 4:
			var g := posmod(group + int(signf(wi["step"])) * (k + 1), 4)
			if g == 3 or weapons["L"].any(func(w): return w["kind"] == KIND_ORDER[g]) or weapons["R"].any(func(w): return w["kind"] == KIND_ORDER[g]):
				select_group(g)
				break
	for side in ["L", "R"]:
		if wi[side] and weapons[side].size() > 1:
			sel[side] = posmod(maxi(sel[side], 0) + 1, weapons[side].size())


func entry_point() -> Vector3:
	var back := hatch.global_position if hatch else global_position
	return Vector3(back.x, global_position.y, back.z) - fwd() * 1.2


func occupy() -> void:
	super()
	busy = "board"
	_t = 0.0
	climb_from = entry_point()
	aim_yaw = 0.0
	torso_yaw = 0.0
	aim_pitch = 0.0
	throttle = 0.0


## Seconds the board/exit sequence takes: the pod run for small mechs, a
## climb (about 1 m/s up the climb points) for mid and giant.
func _seq_len() -> float:
	return 2.0 if pod else clampf(hatch.global_position.y - global_position.y, 2.0, 12.0) / 3.0 + 1.0


func _pod_slide(u: float) -> void:
	if pod:
		pod.position = pod_rest + Vector3(0, 0, -pod_slide_m * u)    # model -Z = out the back


## Open the pod's hatch (canopy, gull-wing shells or door; names and angles
## from the GLB's boarding.open_deg), s 0 = shut .. 1 = open.
func _pod_hatch(s: float) -> void:
	if pod_rig == null:
		return
	for n in pod_open:
		var deg := {}
		for ax in pod_open[n]:
			deg[ax] = float(pod_open[n][ax]) * s
		pod_rig.pose("pod_shell__" + n, deg)


func tick(delta: float) -> Dictionary:
	_t += delta
	if parts_anim:
		parts_anim.begin()                                  # moved parts back to rest before aiming
	var seq := _seq_len()
	var rider := Vector3.ZERO
	if busy == "board":
		var u := clampf(_t / seq, 0, 1)
		_pod_slide(smoothstep(0.0, 0.3, u) * (1.0 - smoothstep(0.7, 1.0, u)))     # out, hold while boarding, back in
		_pod_hatch(smoothstep(0.25, 0.4, u) * (1.0 - smoothstep(0.6, 0.72, u)))   # open once out, shut before it slides in
		rider = climb_from.lerp(hatch.global_position, smoothstep(0.0, 0.6, u))
		if u >= 1.0:
			busy = ""
	elif busy == "exit":
		var u := clampf(_t / seq, 0, 1)
		_pod_slide(smoothstep(0.0, 0.3, u) * (1.0 - smoothstep(0.7, 1.0, u)))
		_pod_hatch(smoothstep(0.25, 0.4, u) * (1.0 - smoothstep(0.6, 0.72, u)))
		rider = hatch.global_position.lerp(entry_point(), smoothstep(0.4, 1.0, u))
		if u >= 1.0:
			finish_exit(entry_point())
			return {}
	elif Controls.event("interact_hold") and absf(speed) < 0.5:
		busy = "exit"
		_t = 0.0
	var live := busy == "" and shutdown <= 0.0
	shutdown = maxf(shutdown - delta, 0.0)
	_drive(delta, live)
	_aim(delta, live)
	_weapons(delta, live)
	if parts_anim:
		parts_anim.update(delta, live)
	heat = clampf(heat - delta * 0.12, 0.0, 1.0)
	if heat >= 1.0 and shutdown <= 0.0:
		shutdown = 3.0                                       # MW rule: 100 % = shutdown
		throttle = 0.0
	var f := {"fp": eye, "pivot": global_position + Vector3(0, size.y * 0.85, 0),
		"dist": P["cam"], "shoulder": P["cam"] * 0.12,
		"yaw": heading + deg_to_rad(aim_yaw), "pitch": deg_to_rad(aim_pitch),   # the view leads, the torso follows
		"lag": 0.15, "speed": absf(speed), "fov_kick": 4.0}
	if busy != "":
		f["pivot"] = rider + Vector3(0, 1.6, 0)
		f["dist"] = 5.0
		f.erase("fp")
	return f


func _drive(delta: float, live: bool) -> void:
	if live:
		brace_grab_tap()                                         # interact tap: grab / let go (brace.gd)
	var mv := Controls.move() if live else Vector2.ZERO
	var pad := Controls.device == "pad"
	var mode: String = Controls.settings["mech_throttle_pad" if pad else "mech_throttle_kbm"]
	var target: float
	if mode == "throttle":
		throttle = clampf(throttle + mv.y * 0.8 * delta, -P["rev"] / P["top"], 1.0)
		if absf(throttle) < 0.03 and mv.y == 0.0:
			throttle = 0.0
		if live and Controls.pressed("throttle_zero"):
			throttle = 0.0
		target = throttle * P["top"]
	else:
		target = mv.y * (P["top"] if mv.y > 0 else P["rev"])
		throttle = target / P["top"]
	if boost > 0.0:
		boost -= delta
		target = P["top"] * 1.6
	target = Heft.slope_target(target, grade, heft)
	if brace and brace.held:
		target = brace.limit(fwd() * target).dot(fwd())          # a heavy load slows the walk away from it
	_dr.v = speed                                                  # others may set speed (tests, scripted beats)
	speed = _dr.step(target, delta, Heft.num(heft, "acc", P["acc"]) * (2.0 if boost > 0 else 1.0), Heft.num(heft, "brake", P["acc"]),
		0.15 if boost > 0 else Heft.num(heft, "acc_ramp_s", 0.05), Heft.slope_accel(grade, heft), Heft.num(heft, "brake_ramp_s", -1.0))
	# A/D turn the legs and carry the torso with them (MW). The two assists
	# below swing the legs UNDER the torso instead, so the view stays put.
	# The leg turn rate ramps in and coasts out (heft turn_ramp_s).
	_turn_rate = Heft.rate_to(_turn_rate, -mv.x * P["turn"], delta, Heft.num(heft, "turn_ramp_s", 0.0))
	var turn: float = _turn_rate * delta                           # legs (deg)
	var under := 0.0
	if live and Controls.pressed("aux_down"):                # centre legs to torso (MW: F)
		_legs_to_torso = true
	var assist: bool = pad and Controls.settings["mech_legs_follow_pad"] and absf(speed) > 0.5 and absf(mv.x) < 0.1
	if _legs_to_torso or assist:
		under = clampf(torso_yaw, -P["turn"] * delta, P["turn"] * delta)
		if absf(torso_yaw) < 0.5:
			_legs_to_torso = false
	heading += deg_to_rad(turn + under)
	aim_yaw -= under
	torso_yaw -= under
	rotation.y = heading
	if live and Controls.pressed("jump") and heat < 0.85:
		boost = 0.5
		heat += 0.15
		main.cam.add_trauma(0.2)
	var amt := clampf(absf(speed) / 2.0, 0, 1)
	var ground := speed * Heft.surge(gait_phase, amt, heft)          # surges on each step
	var v := fwd() * ground
	velocity.x = v.x
	velocity.z = v.z
	fall(delta)
	move_and_slide()
	track_grade(delta)
	# `speed` stays the commanded speed (destruction's contact rule reads it: a mech leaning on a
	# building still loads it); the feet and the brace go by the ground really covered
	brace_step(cls, v, delta)
	var dist := gait_step(ground, delta)
	var real := dist / maxf(delta, 1e-4)
	var fell := gait(dist, stride_for(real, P["top"], CADENCE[cls], size.y * 0.3), clampf(absf(real) / 2.0, 0, 1))
	footfall_fx(fell, absf(real) / P["top"])


var _legs_to_torso := false
var _dr := Heft.Drive.new()
var _turn_rate := 0.0          # leg turn rate (deg/s), ramps toward the input
var _tw_yaw := Heft.Slew.new()
var _tw_pitch := Heft.Slew.new()
var arm_locked_now := false


const ARM_TOL_DEG := 1.5        # barrel within this of the aim point = on target
const GIMBAL_DEG := {"hip": 3.0, "missiles": 10.0}   # torso mounts swivel this far off their barrel


func _aim(delta: float, live: bool) -> void:
	if live:
		var look := Controls.take_look(delta, 0.7) * _friction()
		aim_yaw -= look.x
		aim_pitch += look.y
		if Controls.pressed("center"):
			aim_yaw = 0.0
	else:
		Controls.take_look(delta)
	aim_yaw = clampf(aim_yaw, twist_lim[0], twist_lim[1])
	aim_pitch = clampf(aim_pitch, pitch_lim[0] - 12.0, pitch_lim[1] + 15.0)
	# the torso chases the aim at the twist rate, and that rate builds up (heft twist_ramp_s)
	var tramp := Heft.num(heft, "twist_ramp_s", 0.0)
	# arms up while driven, down when powered down (exit, heat shutdown, arm_drop from damage)
	var down := maxf(arm_drop, 1.0 if (shutdown > 0.0 or busy == "exit") else 0.0)
	_drop = move_toward(_drop, down, delta / maxf(Heft.num(heft.get("arms", {}), "drop_s", 1.0), 0.05))
	for sd in ["L", "R"]:
		_elbow[sd] = elbow_l[sd] * (1.0 - smoothstep(0.0, 1.0, _drop))
	torso_yaw += _tw_yaw.step(torso_yaw, aim_yaw, delta, P["twist"], tramp)
	torso_pitch += _tw_pitch.step(torso_pitch, aim_pitch, delta, P["twist"], tramp)
	torso_pitch = clampf(torso_pitch, pitch_lim[0], pitch_lim[1])
	# model-space twist: +y turns left (same sense as Godot yaw); +x pitches down
	rig.pose("upper_torso", {"y": torso_yaw, "x": -torso_pitch})
	# the aim point is what the screen centre covers: the view (aim) direction
	# from the camera (eye in first person, the orbit camera in third)
	var dir := view_dir()
	var from := eye.global_position
	if main and main.cam and main.cam.mode == "tp" and main.cam.cam:
		from = main.cam.cam.global_position
		from += dir * maxf(dir.dot(eye.global_position - from), 0.0)   # skip what sits between camera and mech
	aim_point = _ray(from, dir, 800.0)
	var arm_target := aim_point
	arm_locked_now = arm_locked()
	if arm_locked_now:                                 # arms follow the torso, not the view
		arm_target = _ray(eye.global_position, torso_dir(), 800.0)
	else:
		arm_target = _arm_lead_cap(arm_target)
	for side in ["L", "R"]:
		_point_arm(side, arm_target, delta)
	for side in weapons:
		for w in weapons[side]:
			if w["kind"] != "arm":
				_gimbal(w, aim_point)


## Point the view (aim) at a world point from the cockpit: for tests, AI and
## scripted beats. The torso and arm guns then slew onto it at their rates.
func aim_at(p: Vector3) -> void:
	var d := (p - eye.global_position).normalized()
	aim_yaw = clampf(wrapf(rad_to_deg(atan2(-d.x, -d.z) - heading), -180.0, 180.0), twist_lim[0], twist_lim[1])
	aim_pitch = clampf(rad_to_deg(asin(clampf(d.y, -1.0, 1.0))), pitch_lim[0] - 12.0, pitch_lim[1] + 15.0)


## The view (and aim) direction: leads the torso.
func view_dir() -> Vector3:
	return Basis(Vector3.UP, heading + deg_to_rad(aim_yaw)) * Basis(Vector3.RIGHT, deg_to_rad(aim_pitch)) * Vector3.FORWARD


func torso_dir() -> Vector3:
	return Basis(Vector3.UP, heading + deg_to_rad(torso_yaw)) * Basis(Vector3.RIGHT, deg_to_rad(torso_pitch)) * Vector3.FORWARD


## Pad aim assist, friction only (Halo "magnetism" / Insomniac): the aim
## slows while it is over a target; it never pulls. Mouse is untouched.
func _friction() -> float:
	var a: float = Controls.settings["aim_assist"]
	if Controls.device != "pad" or a <= 0.0 or eye == null:
		return 1.0
	var dir := (aim_point - eye.global_position).normalized()
	for t in get_tree().get_nodes_in_group("target"):
		var to: Vector3 = (t.global_position - eye.global_position)
		var cone := atan2(2.5, to.length())                 # ~ target half-width
		if dir.angle_to(to.normalized()) < cone:
			return 1.0 - 0.6 * a
	return 1.0


func arm_locked() -> bool:
	if Controls.pressed("util") and busy == "":
		arm_lock_toggle = not arm_lock_toggle
	return arm_lock_toggle or (Controls.held("sprint") and busy == "")


## Slew an arm gun's real barrel (hardpoint "dir", +Z in the GLB) onto a world
## point. The rigs rest in an A-pose with the guns pointing forward, so the
## barrel axis is not the shoulder-to-hand line: solve shoulder pitch/abduction
## and wrist pitch/yaw by damped least squares through the posed rig, clamped
## to the GLB limits, then move the joints toward that pose at the class arm
## rate (heavy arms chase the centre, they don't snap).
func _point_arm(side: String, target: Vector3, delta := 1.0) -> void:
	var mz: Node3D = muzzles.get(side)
	if mz == null or not rig.nodes.has("upper_arm_" + side):
		return
	var sw = sway.get(side)
	if sw is Vector3:                                    # a damaged arm aims off by this much
		target += sw
	elif sw is Vector2 and sw != Vector2.ZERO:
		var to := target - mz.global_position
		var right := to.cross(Vector3.UP).normalized()
		to = to.rotated(Vector3.UP, deg_to_rad(sw.x))
		if right != Vector3.ZERO:
			to = to.rotated(right, deg_to_rad(sw.y))
		target = mz.global_position + to
	var cur: Dictionary = arm_q[side]
	var goal := cur.duplicate()
	for it in 5:
		var e := _arm_err(side, goal, target)
		if e.length() < 0.002:
			break
		var cols := []
		for k in goal:
			var g2: Dictionary = goal.duplicate()
			g2[k] += 0.5
			cols.append((_arm_err(side, g2, target) - e) / 0.5)
		var mc := [Vector3(0.0004, 0, 0), Vector3(0, 0.0004, 0), Vector3(0, 0, 0.0004)]   # J J^T + lambda^2 I
		for col in cols:
			for c in 3:
				mc[c] += (col as Vector3) * (col as Vector3)[c]
		var y := Basis(mc[0], mc[1], mc[2]).inverse() * e
		var n := 0
		for k in goal:
			goal[k] = goal[k] - (cols[n] as Vector3).dot(y)
			n += 1
		_set_arm(side, goal)                           # clamps goal to the limits
	arm_reach[side] = _arm_err(side, goal, target).length() < sin(deg_to_rad(ARM_TOL_DEG)) and _drop < 0.05
	var hang := smoothstep(0.0, 1.0, _drop)                 # powered down: the arms let go toward hanging
	var step: float = P["arm"] * delta
	for k in cur:
		cur[k] = move_toward(cur[k], lerpf(goal[k], 0.0, hang), step)
	_set_arm(side, cur)
	arm_points[side] = _ray(mz.global_position, barrel(mz), 800.0)


## The torso leads, the arms follow (heft "arms" lead_deg): the arm guns aim at most lead_deg (yaw)
## past where the torso points, so on a big flick the torso swings first and the arms come round
## with it; any aim within lead_deg of the torso (every small correction) is untouched, and once
## the torso is there the arms settle on the same solved aim point as before.
func _arm_lead_cap(target: Vector3) -> Vector3:
	var ld := Heft.num(heft.get("arms", {}), "lead_deg", 0.0)
	if ld <= 0.0:
		return target
	var o := eye.global_position
	var d := target - o
	var tw := heading + deg_to_rad(torso_yaw)
	var diff := wrapf(atan2(-d.x, -d.z) - tw, -PI, PI)
	var cap := deg_to_rad(ld)
	if absf(diff) <= cap:
		return target
	return o + d.rotated(Vector3.UP, signf(diff) * cap - diff)


## The ready pose (heft "arms" elbow_deg): the upper arm hangs near vertical, the elbow is bent so the
## forearm points forward, and the hand's rest is turned by the opposite angle so the gun lies along
## the forearm (the rigs rest with the forearm hanging and the gun forward from the hand). The aim
## solve then works from there (shoulder + wrist), so the L is the default for idle, walk and aim.
## The elbow straightens (arms drop, guns down) when the mech is powered down: parked, exiting, heat
## shutdown, or `arm_drop` (0..1) set by another module for a death or a big stagger.
var elbow_l := {"L": 0.0, "R": 0.0}  # the ready elbow angle per side (deg, GLB-clamped)
var _elbow := {"L": 0.0, "R": 0.0}   # the elbow now
var _drop := 1.0                     # 0 ready .. 1 hanging (starts powered down)
var arm_drop := 0.0                  # set by other modules (death, stagger); 0 = ready
var parts_anim: MechPartsAnim        # small-part life (mech_parts_anim.gd), from heft "parts"


func _l_pose_setup() -> void:
	var want := Heft.num(heft.get("arms", {}), "elbow_deg", 0.0)
	for side in ["L", "R"]:
		var hn: String = "hand_" + side
		if not rig.nodes.has("lower_arm_" + side) or not rig.rest.has(hn):
			continue
		var lim := rig.limits("lower_arm_" + side, "x")
		var el := clampf(want, lim[0], lim[1]) if lim.size() == 2 else 0.0
		elbow_l[side] = el
		var r: Transform3D = rig.rest[hn]
		rig.rest[hn] = Transform3D(Basis(Vector3.RIGHT, deg_to_rad(-el)) * r.basis, r.origin)
		if absf(el) > 20.0:
			# with the forearm forward the wrist's yaw axis lies along it (it would only roll the gun), so
			# the arm aims sideways by turning the upper arm about the vertical (shoulder twist) instead
			var sy := Heft.num(heft.get("arms", {}), "shoulder_yaw_deg", 35.0)
			var ua: Dictionary = rig.ex.get("upper_arm_" + side, {})
			var lims: Dictionary = (ua.get("limits_deg", {}) as Dictionary).duplicate()
			lims["y"] = [-sy, sy]
			ua["limits_deg"] = lims
			arm_q[side]["sy"] = 0.0
	_hang(99.0)


## Arms toward their powered-down hang (parked mechs, idle_tick), no aiming.
func _hang(delta: float) -> void:
	_drop = move_toward(_drop, 1.0, delta / maxf(Heft.num(heft.get("arms", {}), "drop_s", 1.0), 0.05))
	for side in ["L", "R"]:
		_elbow[side] = elbow_l[side] * (1.0 - smoothstep(0.0, 1.0, _drop))
		if not rig.nodes.has("upper_arm_" + side):
			continue
		var cur: Dictionary = arm_q[side]
		for k in cur:
			cur[k] = move_toward(cur[k], 0.0, P["arm"] * 0.5 * delta)
		_set_arm(side, cur)
		arm_reach[side] = false


## Pose one arm (shoulder x/z, elbow at _elbow, wrist x/y); q is clamped in place.
func _set_arm(side: String, q: Dictionary) -> void:
	var u := rig.pose("upper_arm_" + side, {"x": q["sx"], "y": q.get("sy", 0.0), "z": q["sz"]})
	rig.pose("lower_arm_" + side, {"x": _elbow[side]})
	var h := rig.pose("hand_" + side, {"x": q["wx"], "y": q["wy"]})
	q["sx"] = u.get("x", 0.0)
	q["sz"] = u.get("z", 0.0)
	if q.has("sy"):
		q["sy"] = u.get("y", 0.0)
	q["wx"] = h.get("x", 0.0)
	q["wy"] = h.get("y", 0.0)


## Barrel-to-target error for a trial pose: barrel x target-direction (|e| = sin of the miss).
func _arm_err(side: String, q: Dictionary, target: Vector3) -> Vector3:
	_set_arm(side, q)
	var mz: Node3D = muzzles[side]
	var b := barrel(mz)
	var t := (target - mz.global_position).normalized()
	var e := b.cross(t)
	return e if b.dot(t) > 0.0 else e.normalized() * (2.0 - e.length())


## World direction a weapon hardpoint fires along (its extras "dir", default +Z).
func barrel(n: Node3D) -> Vector3:
	var d: Array = rig.ex.get(String(n.name), {}).get("dir", [0.0, 0.0, 1.0])
	return (n.global_basis * Vector3(d[0], d[1], d[2])).normalized()


## Torso-mounted slots (hip guns, missile pods) swivel up to GIMBAL_DEG off
## their own barrel toward the aim point; w.point = where a shot would go.
func _gimbal(w: Dictionary, target: Vector3) -> void:
	var n: Node3D = w["node"]
	var b := barrel(n)
	var t := (target - n.global_position).normalized()
	var a := b.angle_to(t)
	var cone := deg_to_rad(GIMBAL_DEG[w["kind"]])
	w["on"] = a <= cone
	w["point"] = _ray(n.global_position, b.slerp(t, minf(1.0, cone / maxf(a, 1e-4))), 800.0)


## Where a slot's shot goes this tick, and whether that's on the aim point.
func slot_point(side: String, w: Dictionary) -> Vector3:
	return arm_points.get(side, aim_point) if w["kind"] == "arm" else w.get("point", aim_point)


func slot_on(side: String, w: Dictionary) -> bool:
	if w["kind"] == "arm":
		return arm_reach[side] and arm_points.has(side) and \
			(arm_points[side] - muzzles[side].global_position).angle_to(aim_point - muzzles[side].global_position) < deg_to_rad(ARM_TOL_DEG * 2.0)
	return w.get("on", false)


func _ray(from: Vector3, dir: Vector3, dist: float) -> Vector3:
	var q := PhysicsRayQueryParameters3D.create(from, from + dir * dist)
	q.exclude = [get_rid()]
	var hit := get_world_3d().direct_space_state.intersect_ray(q)
	return hit["position"] if not hit.is_empty() else from + dir * dist


func _weapons(delta: float, live: bool) -> void:
	fired.clear()
	if live:
		_select_input()
	for side in ["L", "R"]:
		_cool[side] = maxf(_cool[side] - delta, 0.0)
		for w in weapons[side]:
			w["cool"] = maxf(w["cool"] - delta, 0.0)
		var want := Controls.held("primary" if side == "L" else "secondary")
		if not (live and want):
			continue
		for w in active_weapons(side):
			if w["cool"] > 0.0:
				continue
			w["cool"] = 1.0 / w["rof"]
			heat += w["heat"]
			shots += 1
			var from: Vector3 = (w["node"] as Node3D).global_position
			var to: Vector3
			if w["kind"] == "arm":
				if not arm_points.has(side):
					continue
				_cool[side] = 1.0 / P["rof"]                  # destruction module's per-round hook
			to = slot_point(side, w)                            # along the barrel, never straight to the reticle
			for k in w["salvo"]:
				var spread := Vector3(randf_range(-1, 1), randf_range(-1, 1), randf_range(-1, 1)) * (0.0 if k == 0 else from.distance_to(to) * 0.03)
				_tracer(from, to + spread)
				fired.append({"side": side, "weapon": w["name"], "kind": w["kind"], "slot": w, "from": from, "to": to + spread})
			main.cam.add_trauma(0.05 * w["salvo"])
			Controls.rumble(0.3 if side == "L" else 0.0, 0.0 if side == "L" else 0.3, 0.05)
	for tr in tracers.duplicate():
		tr[1] -= delta
		if tr[1] <= 0:
			tr[0].queue_free()
			tracers.erase(tr)


func _tracer(a: Vector3, b: Vector3) -> void:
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
	tracers.append([mi, 0.08])


func drive_speed() -> float:
	if brace and brace.amt > 0.0:
		return lerpf(speed, brace.real_v.dot(fwd()), brace.amt)   # braced: the body isn't going anywhere
	return speed


func idle_tick(delta: float) -> void:
	if parts_anim:
		parts_anim.begin()
		parts_anim.update(delta, false)
	_hang(delta)
	_dr.v = speed
	speed = _dr.step(0.0, delta, Heft.num(heft, "acc", P["acc"]), Heft.num(heft, "brake", P["acc"]), Heft.num(heft, "acc_ramp_s", 0.05), 0.0,
		Heft.num(heft, "brake_ramp_s", -1.0))
	_turn_rate = 0.0
	super(delta)


func hud() -> Dictionary:
	var pad := Controls.device == "pad"
	var mode: String = Controls.settings["mech_throttle_pad" if pad else "mech_throttle_kbm"]
	var lines := ["speed %4.1f m/s   throttle %+4d %%  (%s)" % [speed, int(throttle * 100), mode],
		"torso twist %+4.0f deg  [%d..%d]   pitch %+3.0f" % [torso_yaw, twist_lim[0], twist_lim[1], torso_pitch],
		"arms %s" % ("LOCKED to torso" if arm_lock_toggle or Controls.held("sprint") else "free (lead the torso)"),
		"weapons  L: %s   R: %s   (group %d)" % [weapon_label("L"), weapon_label("R"), group + 1],
		"heat %3d %%%s" % [int(heat * 100), "   SHUTDOWN" if shutdown > 0 else ""]]
	var ret := [{"pos": aim_point, "kind": "aim"}]
	for side in ["L", "R"]:                              # where each side's active guns point
		for w in active_weapons(side):
			ret.append({"pos": slot_point(side, w), "kind": "arm" if slot_on(side, w) else "arm_off"})
	if eye:
		ret.append({"pos": eye.global_position + torso_dir() * 200.0, "kind": "torso"})
	return {"title": title, "lines": lines, "reticles": ret, "bars": {"heat": heat, "throttle": throttle},
		"weapons": {"L": weapon_label("L"), "R": weapon_label("R")},
		"hints": [["move_f", "throttle"], ["move_l", "turn legs"], ["center", "centre torso"],
			["aux_down", "legs to torso"], ["throttle_zero", "stop"], ["sprint", "arm lock (hold)"],
			["primary", "fire L"], ["secondary", "fire R"], ["weapon_1", "groups 1-4 / wheel"],
			["layer_l", "next L weapon"], ["layer_r", "next R weapon"], ["jump", "boost"], ["interact", "hold: exit"]]
			+ ([["aux_up", "reload"]] if weapons["L"].any(func(w): return w.has("ammo")) or weapons["R"].any(func(w): return w.has("ammo")) else [])}
