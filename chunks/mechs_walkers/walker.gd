class_name Walker
extends CharacterBody3D
## Shared base for legged machines (suit, mechs, loader): loads the rigged
## GLB, faces it forward (library models face +Z, Godot bodies face -Z), sizes
## a collider from the mesh, runs a gait through the GLB joint limits, and
## handles the board/exit hand-off with the pilot.

signal exited(pos: Vector3, yaw: float)

var title := ""
var cam_pref := "tp"
var rig: Rig
var model: Node3D
var occupied := false
var busy := ""                 # "" or the name of a running board/exit sequence
var heading := 0.0
var size := Vector3.ONE        # mesh AABB size (m)
var gait_phase := 0.0
var _last_foot := 0
var _shape: CollisionShape3D
var main: Node                 # set by main.gd
var heft := {}                 # this machine's weight tunables (heft.json via Heft.of), set in setup()
var grade := 0.0               # smoothed floor slope along the body's forward (+ = uphill ahead)
var _feet := {}                # "L"/"R" -> ankle node (dust at the planted foot)
var brace: Brace               # brace / push / drag state (brace.gd), made by brace_step()
var lean_node: Node3D          # between model and rig.root: the brace lean pivots here (model is immersion's)


func load_model(abs_path: String) -> bool:
	rig = Rig.load_glb(abs_path)
	if rig == null:
		return false
	model = Node3D.new()
	model.name = "model"
	model.rotation.y = PI
	add_child(model)
	lean_node = Node3D.new()
	lean_node.name = "lean"
	model.add_child(lean_node)
	lean_node.add_child(rig.root)
	return true


## Call after the body is in the tree: drops the mesh onto y = 0 and fits a
## box collider around it.
func fit_collider(shrink := Vector3(0.8, 1.0, 0.8)) -> void:
	var box := Rig.aabb_of(model)
	var local := box
	local.position -= global_position
	rig.root.position.y -= local.position.y
	size = local.size
	_shape = CollisionShape3D.new()
	var b := BoxShape3D.new()
	b.size = size * shrink
	_shape.shape = b
	_shape.position = Vector3(0, size.y * 0.5, 0)
	add_child(_shape)


func set_collider_height(h: float, base := 0.0) -> void:
	if _shape:
		var b: BoxShape3D = _shape.shape
		b.size.y = h
		_shape.position.y = base + h * 0.5


## Walk cycle through the GLB limits (as godot/main.gd), scaled by `amt`
## (0 = standing, 1 = full stride). Returns +1/-1 on a footfall this tick.
## `dist_step` must follow the distance really travelled (gait_step()), not the commanded speed x dt,
## or a blocked walker steps in place. While braced (brace.amt) the walk blends into the brace
## stance: body leaned about the feet (lean_node), legs split, knees bent, feet flat, and the odd
## shuffle step (brace.shuffle) on one leg.
func gait(dist_step: float, stride: float, amt: float) -> int:
	gait_phase += dist_step / maxf(stride, 0.1) * PI
	var bw := brace.amt if brace else 0.0
	if brace:
		bw *= brace.legs()                                         # shoving something along: the legs walk it
	var walk := amt * (1.0 - bw)
	var th := 0.0          # body lean (deg, + forward)
	var sp := 0.0          # leg split (deg): + = left leg forward
	var kn := 0.0
	var sh := 0.0          # shuffle bump on brace.shuffle_side
	if brace:
		th = brace.lean * brace.num("lean_deg")
		sp = brace.num("split_deg") * bw * (1.0 if brace.lean >= 0.0 else -1.0)
		kn = brace.num("knee_deg") * bw
		sh = sin(PI * brace.shuffle) * brace.num("shuffle_deg") * bw if brace.shuffle > 0.0 else 0.0
	for n in rig.ex:
		var e: Dictionary = rig.ex[n]
		var side := str(e.get("side", ""))
		var p := gait_phase + (PI if side.ends_with("R") else 0.0) + (PI / 2 if side.begins_with("B") else 0.0)
		var left := not side.ends_with("R")
		# brace stance in the body frame (+x on a hip = the leg swings back)
		var bh := (-sp if left else sp * 0.5)
		var bk := kn if left else kn * 0.3
		if sh != 0.0 and left == (brace.shuffle_side > 0):
			bh -= sh
			bk += sh * 2.0
		var ba := -(th + bh + bk)                                  # keeps the sole flat on the ground
		match e.get("joint", ""):
			"hip": rig.pose(n, {"x": -25 * sin(p) * walk + bh})
			"knee": rig.pose(n, {"x": 45 * maxf(0, sin(p + 1.2)) * walk + bk})
			"knee_rev": rig.pose(n, {"x": -45 * maxf(0, sin(p + 1.2)) * walk - bk})
			"ankle": rig.pose(n, {"x": 12 * sin(p - 0.6) * walk + ba})
			"ankle_rev": rig.pose(n, {"x": (-35 * maxf(0, sin(p + 1.2)) + 10 * sin(p - 0.6)) * walk - (th + bh - bk)})
	if lean_node:
		var drop := brace.num("drop_k") * bw * size.y if brace else 0.0
		# the lean pivots about the feet, then the body slides back so the shoulders stay at the
		# contact (not through the wall) and the feet plant behind it (model frame: +Z = forward)
		var back := sin(deg_to_rad(th)) * size.y * (brace.num("shoulder_k") if brace else 0.0)
		lean_node.transform = Transform3D(Basis(Vector3.RIGHT, deg_to_rad(th)), Vector3(0, -drop, -back))
	var foot := 1 if sin(gait_phase) >= 0 else -1
	var fell := 0
	if foot != _last_foot and amt > 0.2:
		fell = foot
	_last_foot = foot
	return fell


## Step length for gait(): it grows with speed so cadence rises only as sqrt(speed). A walker at
## full throttle takes long, heavy strides instead of scurrying, and the first-person bob
## (immersion/) follows the same steps. `cadence_top` = steps per second at `v_top`.
func stride_for(v: float, v_top: float, cadence_top: float, min_len: float) -> float:
	var f := cadence_top * sqrt(clampf(absf(v) / maxf(v_top, 0.1), 0.0, 2.0))
	return maxf(absf(v) / maxf(f, 0.05), min_len)


## Put these rig nodes' own meshes on the first-person hidden layer (the
## eye sits inside them); their child joints are untouched.
func hide_in_fp(names: Array) -> void:
	for n in names:
		var node = rig.nodes.get(n)
		if node is VisualInstance3D:
			node.layers = CamRig.FP_HIDDEN


var _real_f := 0.0             # real ground speed, low-passed (gait_step)


## The distance to feed gait() this tick: the commanded step (`cmd_v` = the drive's ground speed)
## while the body really covers it (90 % or more: exactly the old smooth cadence, so terrain jitter
## never reaches the feet or immersion's phase-driven bob), easing down to the real, low-passed
## ground speed as it is held up, to nothing when it is blocked: a walker pressing on a wall stops
## stepping. Call after move_and_slide(). `signed` = false for strafing walkers.
func gait_step(cmd_v: float, delta: float, signed := true) -> float:
	var d := get_position_delta()
	var real := Vector2(d.x, d.z).length() / maxf(delta, 1e-4)
	_real_f = lerpf(_real_f, real, 1.0 - exp(-delta / 0.12))
	var c := absf(cmd_v)
	if c < 0.01:
		return 0.0
	var ratio := clampf(_real_f / c, 0.0, 1.0)
	var k := lerpf(ratio, 1.0, smoothstep(0.7, 0.9, ratio))
	return c * k * delta * (signf(cmd_v) if signed else 1.0)


## Brace / push / drag (brace.gd): call right after move_and_slide() with the horizontal velocity the
## walker wanted. `kind` names the heft.json "brace" block. Plays a light footfall on a shuffle step.
func brace_step(kind: String, cmd: Vector3, delta: float, grip := 1.0) -> void:
	if brace == null:
		brace = Brace.make(kind, heft)
	var fell := brace.step(self, cmd, delta, grip)
	if fell != 0:
		footfall_fx(fell, 0.15)


## Interact tap while on the controls: grab the loose body in front (or let go). True if it used it.
func brace_grab_tap() -> bool:
	if brace == null or not Controls.event("interact_tap"):
		return false
	var froms := [global_position + Vector3(0, size.y * 0.45, 0), global_position + Vector3(0, size.y * 0.15, 0)]
	var used := brace.toggle_grab(self, froms, fwd(), size.z * 0.5)
	if used:
		Controls.claim("interact_tap")
	return used


## Floor slope along the body's forward, smoothed (Heft.grade); call once per tick after moving.
func track_grade(delta: float) -> float:
	grade = Heft.grade(grade, get_floor_normal() if is_on_floor() else Vector3.UP, fwd(), delta)
	return grade


## A footfall (gait() returned +-1): third-person shake and rumble scaled by mass and stride
## (heft tp_shake; first person gets its kick from immersion/), dust under the planted foot and
## a hop for light loose bodies nearby. `sf` = stride fraction (speed / top).
func footfall_fx(fell: int, sf: float) -> void:
	if fell == 0:
		return
	var e := clampf(0.35 + 0.65 * sf, 0.0, 1.2)
	var shake := Heft.num(heft, "tp_shake", 0.08)
	if main and main.get("cam"):
		main.cam.add_step_trauma(shake * e)
	Controls.rumble(shake * e, shake * e * 1.5, 0.12)
	if _feet.is_empty():
		for n in rig.ex:
			var j := str(rig.ex[n].get("joint", ""))
			var side := str(rig.ex[n].get("side", ""))
			if j.begins_with("ankle") and side.right(1) in ["L", "R"] and not _feet.has(side.right(1)):
				_feet[side.right(1)] = rig.nodes[n]
		if _feet.is_empty():
			_feet["-"] = self
	var foot: Node3D = _feet.get("L" if fell > 0 else "R", _feet.values()[0])
	var p := foot.global_position
	p.y = global_position.y
	Heft.footfall(self, p, sf, heft, _surface())


## Signed forward speed without the stride surge (immersion/ reads it for the body's pitch).
func drive_speed() -> float:
	return Vector2(velocity.x, velocity.z).length() * signf(velocity.dot(fwd()) + 0.001)


func _surface() -> String:
	for k in get_slide_collision_count():
		var c: Object = get_slide_collision(k).get_collider()
		if c is Node and (c as Node).has_meta("surface"):
			return str((c as Node).get_meta("surface"))
	return "dirt"


func fall(delta: float, g := 9.8) -> void:
	if is_on_floor():
		velocity.y = maxf(velocity.y, -0.5)
	else:
		velocity.y -= g * delta


## Model-space point -> world.
func mpt(p: Vector3) -> Vector3:
	return model.global_transform * p


func fwd() -> Vector3:
	return -global_basis.z


func anchor_on(node_name: String, world_pos: Vector3) -> Node3D:
	var a := Node3D.new()
	var host: Node3D = rig.nodes.get(node_name, model)
	host.add_child(a)
	a.global_position = world_pos
	return a


# Overridden by each machine.
func entry_point() -> Vector3:
	return global_position + global_basis.z * (size.z * 0.5 + 0.8)


func occupy() -> void:
	occupied = true


func idle_tick(delta: float) -> void:
	if brace and (brace.amt > 0.0 or brace.held):           # nobody on the controls: let go, stand up
		brace.release()
		brace.settle(delta)
		gait(0.0, 1.0, 0.0)
	fall(delta)
	velocity.x = move_toward(velocity.x, 0, 6 * delta)
	velocity.z = move_toward(velocity.z, 0, 6 * delta)
	move_and_slide()


func finish_exit(pos: Vector3) -> void:
	occupied = false
	busy = ""
	exited.emit(pos, heading)
