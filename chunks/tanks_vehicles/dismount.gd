class_name CrewDismount
extends Node3D
## A crew member who got out of a knocked-out vehicle, on foot (humans/ body + FootMotion):
##   bail   up out of the hatch / door and down to the ground beside the hull, away from the threat
##   run    to cover (behind the wreck or a nearby trunk / building: PveWorld.find_cover), else
##          out to the side 25-35 m away
##   cover  crouched, facing the threat, weapon up; now and then it rises to look (peek) and
##          reloads; it holds its fire (no small-arms model for AI on foot yet)
##   go     after a while it withdraws, running away from the threat, and leaves when far off
## hurt(dir) staggers it, kill(dir) drops it (the death animation, then it lies there).

const RUN_MS := [3.8, 4.6]
const COVER_S := [18.0, 34.0]
const LEAVE_M := 160.0           # gone this far from where it bailed
const LIFE_S := 120.0
const BAIL_S := 0.6

static var live := 0

var ground: Callable
var threat := Vector3.INF
var body: HumanBody
var fm: FootMotion
var state := "bail"
var state_t := 0.0
var heading := 0.0
var speed := 0.0
var goal := Vector3.INF
var start := Vector3.ZERO
var cover_fn: Callable
var t := 0.0
var _from := Vector3.ZERO
var _land := Vector3.ZERO
var _cover_for := 20.0
var _run_v := 4.0
var _reload := -1.0
var _peek := 0.0
var events: Array = []


func setup(ground_fn: Callable, from: Vector3, threat_p: Vector3, look: String, cover: Callable = Callable(), weapon_id := "carbine") -> void:
	ground = ground_fn
	threat = threat_p
	cover_fn = cover
	_from = from
	body = HumanLib.build(look)
	add_child(body)
	body.rotation.y = PI                                  # library +Z forward -> Godot -Z forward
	body.set_pose("stand")
	fm = FootMotion.for_human(body)
	var spec := InfantryDB.weapon(weapon_id)
	if not spec.is_empty():
		fm.hold(spec)
	_run_v = randf_range(RUN_MS[0], RUN_MS[1])
	_cover_for = randf_range(COVER_S[0], COVER_S[1])
	name = "dismount_%d" % get_instance_id()


func _enter_tree() -> void:
	live += 1
	global_position = _from
	var away := _flat(_from - threat).normalized() if threat.is_finite() else Vector3.BACK
	if away.length() < 0.1:
		away = Vector3.BACK
	var side := away.cross(Vector3.UP) * (1.0 if randf() < 0.5 else -1.0)
	_land = _from + (away * 1.6 + side * 1.2)
	_land.y = _gy(_land)
	start = _land
	heading = atan2(-away.x, -away.z)
	rotation.y = heading


func _exit_tree() -> void:
	live = maxi(live - 1, 0)


func _gy(p: Vector3) -> float:
	return float(ground.call(p.x, p.z)) if ground.is_valid() else p.y


static func _flat(v: Vector3) -> Vector3:
	return Vector3(v.x, 0.0, v.z)


func _go(s: String) -> void:
	events.append({"t": snappedf(t, 0.01), "to": s})
	state = s
	state_t = 0.0


func hurt(dir: Vector3) -> void:
	if state != "dead":
		fm.hit(dir)


func kill(dir: Vector3) -> void:
	if state == "dead":
		return
	fm.hit(dir)
	_go("dead")


func _process(delta: float) -> void:
	t += delta
	state_t += delta
	var crouch := 0.0
	var aim := 0.0
	var v_f := 0.0
	match state:
		"bail":
			# up and over the side: a short hop from the hatch to the ground
			var k := clampf(state_t / BAIL_S, 0.0, 1.0)
			var p := _from.lerp(_land, k)
			p.y = lerpf(_from.y, _land.y, k * k) + sin(k * PI) * 0.5
			global_position = p
			crouch = 0.4 * sin(k * PI)
			if k >= 1.0:
				_pick_goal()
				_go("run")
		"run":
			v_f = _move_to(goal, _run_v, delta)
			if _flat(goal - global_position).length() < 1.2 or state_t > 14.0:
				_go("cover")
		"cover":
			_face(threat, delta)
			# down behind it; every few seconds up to look, a reload once
			_peek = move_toward(_peek, 1.0 if fmod(state_t, 7.0) > 4.5 else 0.0, delta * 1.5)
			crouch = lerpf(0.85, 0.35, _peek)
			aim = lerpf(0.25, 1.0, _peek)
			if state_t > 9.0 and state_t < 9.0 + 2.6:
				_reload = (state_t - 9.0) / 2.6
			else:
				_reload = -1.0
			if state_t > _cover_for:
				var away := _flat(global_position - threat).normalized() if threat.is_finite() else -global_basis.z
				goal = global_position + away * 200.0
				_go("go")
		"go":
			v_f = _move_to(goal, _run_v, delta)
			if _flat(global_position - start).length() > LEAVE_M or state_t > 60.0:
				queue_free()
		"dead":
			pass
	if t > LIFE_S and state != "dead":
		queue_free()
	var ap := 0.0
	if threat.is_finite():
		var d := threat - (global_position + Vector3(0, 1.4, 0))
		ap = atan2(d.y, _flat(d).length())
	fm.step(delta, {"v_f": v_f, "crouch": crouch, "aim": aim, "aim_pitch": ap, "reload": _reload, "dead": state == "dead"})


func _pick_goal() -> void:
	var c := Vector3.INF
	if cover_fn.is_valid():
		c = cover_fn.call(global_position, threat)
	if c is Vector3 and (c as Vector3).is_finite() and _flat(c - global_position).length() < 45.0:
		goal = c
	else:
		var away := _flat(global_position - threat).normalized() if threat.is_finite() else -global_basis.z
		var side := away.cross(Vector3.UP) * (1.0 if randf() < 0.5 else -1.0)
		goal = global_position + away * randf_range(14.0, 22.0) + side * randf_range(10.0, 20.0)
	goal.y = _gy(goal)


func _move_to(p: Vector3, v: float, delta: float) -> float:
	var to := _flat(p - global_position)
	var d := to.length()
	if d < 0.3:
		speed = move_toward(speed, 0.0, delta * 6.0)
		return speed
	var want := atan2(-to.x, -to.z)
	heading = rotate_toward(heading, want, delta * 6.0)
	rotation.y = heading
	speed = move_toward(speed, minf(v, d * 2.0), delta * 5.0)
	var f := Vector3(-sin(heading), 0, -cos(heading))
	var np := global_position + f * speed * delta
	np.y = _gy(np)
	global_position = np
	return speed


func _face(p: Vector3, delta: float) -> void:
	if not p.is_finite():
		return
	var to := _flat(p - global_position)
	if to.length() < 0.5:
		return
	heading = rotate_toward(heading, atan2(-to.x, -to.z), delta * 3.0)
	rotation.y = heading
