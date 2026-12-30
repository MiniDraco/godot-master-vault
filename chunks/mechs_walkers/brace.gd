class_name Brace
extends RefCounted
## Brace, push and drag for anything that walks (pilot, suit, loader, mechs).
##
## A walker that presses into something and stops leans into it with its feet planted and takes a
## short shuffle step now and then, instead of stepping in place. Each body calls step() right after
## its move_and_slide() with the velocity it *wanted*:
##   - blocked = it wants to move (cmd above min_ms) into a contact (the slide normal faces the wish)
##     and its real ground speed along the wish is under `ratio` x the wish, for enter_s; it lets go
##     after exit_s free of that.
##   - push: a loose RigidBody it presses into gets an impulse along the contact: the walker's push
##     force (mu x its mass x g x grip, heft.json mass_t) at a standstill, falling to 0 as the body
##     reaches shove_k x the walk, and never more than that speed change (a giant can't launch a
##     60 kg crate). Light
##     bodies shove away and the walker keeps walking; heavy ones creep (friction eats most of the
##     force) and the walker braces; frozen bodies, static walls and buildings don't move at all.
##     Felled trees are the forest module's (push_walker), so they are left alone here, and nothing
##     under the feet (a floor contact) is ever pushed: no tree launch.
##   - drag: try_grab() takes hold of a loose body in reach (not a vehicle, not a log); step() then
##     pulls the held point toward the hand with the same force cap. limit() slows the walker's own
##     wish away from a load that lags (heavy ones creep), and a load that lags past break_m is lost.
##     The pose leans back while it pulls.
## Visual state for the rig (walker.gd gait(), human_body.gd): `lean` (-1 pull .. +1 push, eased over
## pose_s), `amt` = |lean|, `shuffle` (0..1 progress of a step on `shuffle_side`). Feet: the gait phase
## is fed the real displacement (get_position_delta), and while braced a creep of shuffle_m, or
## shuffle_s standing, makes one shuffle step, so planted feet never slide far.
## Tunables: heft.json "brace" ("_all" merged with the walker's kind); the DEF values below are the
## fallback.

const DEF := {"mu": 0.6, "shove_k": 1.25, "ratio": 0.5, "min_ms": 0.25, "facing": 0.45, "enter_s": 0.15,
	"exit_s": 0.3, "pose_s": 0.35, "lean_deg": 12.0, "split_deg": 12.0, "knee_deg": 18.0, "drop_k": 0.03,
	"arms_deg": 70.0, "shuffle_s": 1.6, "shuffle_m": 0.25, "shuffle_dur": 0.35, "shuffle_deg": 8.0,
	"reach_m": 1.0, "slack_m": 0.25, "break_m": 1.5, "hold_tau": 0.18, "creep_ms": 0.4, "shoulder_k": 0.75}
const SKIP_GROUP := "felled_tree"

var kind := ""
var h := {}
var mass_t := 0.1
var lean := 0.0                 # -1 (pull) .. +1 (push), eased
var amt := 0.0                  # |lean|
var on := false                 # braced now
var real := 0.0                 # actual horizontal ground speed (m/s), low-passed
var real_v := Vector3.ZERO      # ... as a vector
var into := Vector3.ZERO        # the last contact's push direction (horizontal)
var contact: Object = null      # what it pressed into last (any collider)
var held: RigidBody3D = null    # grabbed load
var shuffle := 0.0              # 0 = feet planted; else progress 0..1 of a shuffle step
var shuffle_side := 1           # +1 left foot, -1 right
var stats := {"braced_s": 0.0, "pushed_n_s": 0.0, "pulled_n_s": 0.0, "grabs": 0, "drops": 0, "shuffles": 0,
	"max_push_ms": 0.0}
var _t_block := 0.0
var _t_free := 0.0
var _since := 0.0
var _creep := 0.0
var _hold_local := Vector3.ZERO   # the hand, in the walker's frame
var _anchor_off := Vector3.ZERO   # grip -> load centre, in the walker's frame (a tumbling load still follows)
var _edir := Vector3.ZERO         # load -> hand (horizontal)
var _lag := 0.0
var _pull := false
var _held_back := 0.0
var _lin := 0.0                   # lean before easing             # share of the wish limit() took off this tick


static func make(kind_name: String, heft: Dictionary) -> Brace:
	var b := Brace.new()
	b.kind = kind_name
	b.mass_t = float(heft.get("mass_t", 0.1))
	b.h = DEF.duplicate()
	var all: Dictionary = Heft.of("brace")
	b.h.merge(all.get("_all", {}), true)
	b.h.merge(all.get(kind_name, {}), true)
	return b


## How much of the brace stance the legs take (0..1): all of it standing, none once the body
## really moves at creep_ms (a load shoved along: the legs walk it, the body stays leaned).
func legs() -> float:
	return clampf(1.0 - real / maxf(num("creep_ms"), 0.05), 0.0, 1.0)


func num(k: String) -> float:
	return float(h.get(k, DEF.get(k, 0.0)))


## The most this walker can lean into something with (N).
func force_n(grip := 1.0) -> float:
	return num("mu") * mass_t * 1000.0 * 9.81 * grip


## Call right after move_and_slide(). `cmd` = the horizontal velocity the body wanted this tick.
## `push` = false leaves rigid bodies to the caller (the pilot pushes through pilot_health.gd).
## Returns +1/-1 when a shuffle step lands this tick (for footfall_fx), else 0.
func step(b: CharacterBody3D, cmd: Vector3, delta: float, grip := 1.0, push := true) -> int:
	if delta <= 0.0:
		return 0
	var d := b.get_position_delta()
	real_v = Vector3(d.x, 0.0, d.z) / delta
	real = lerpf(real, real_v.length(), 1.0 - exp(-delta / 0.12))   # low-passed: terrain jitter stays out of the pose
	var ch := Vector3(cmd.x, 0.0, cmd.z)
	var cs := ch.length()
	var cdir := ch / cs if cs > 0.01 else Vector3.ZERO
	# the contact it presses into hardest (walls, crates, buildings; never the floor)
	var best := -1.0
	var hit: KinematicCollision3D = null
	for k in b.get_slide_collision_count():
		var c := b.get_slide_collision(k)
		var n := c.get_normal()
		if n.y > 0.7:
			continue
		var nh := Vector3(n.x, 0.0, n.z)
		if nh.length() < 0.3:
			continue
		var f := -nh.normalized().dot(cdir)
		if f > best:
			best = f
			hit = c
	var pressing := hit != null and cs > num("min_ms") and best > num("facing")
	contact = hit.get_collider() if hit else null
	if pressing:
		var n := hit.get_normal()
		into = -Vector3(n.x, 0.0, n.z).normalized()
		if push:
			_push(hit, cs * best, delta, grip)
	var along := real_v.dot(cdir)
	var blocked := pressing and along < cs * num("ratio")
	# a load that lags while the walker walks away from it: a pull, braced the other way
	_pull = false
	if held:
		_drag(b, delta, grip, cs)
		_pull = held != null and (_held_back > 0.2 or (cs > num("min_ms") and cdir.dot(_edir) > 0.3 and along < cs * 0.8))
	_held_back = 0.0
	if blocked or _pull:
		_t_block += delta
		_t_free = 0.0
	else:
		_t_free += delta
		_t_block = maxf(_t_block - delta, 0.0)
	if not on and _t_block >= num("enter_s"):
		on = true
		_since = 0.0
		_creep = 0.0
	elif on and _t_free >= num("exit_s"):
		on = false
	var lt := 0.0
	if on:
		lt = -1.0 if _pull or (held and not blocked) else 1.0
		stats["braced_s"] += delta
	# eased in and out (quintic: no step in speed or acceleration), or the cockpit eye riding the
	# leaning rig jolts at the start and end of the lean (immersion's first-person jerk check)
	_lin = move_toward(_lin, lt, delta / maxf(num("pose_s"), 0.05))
	var x := absf(_lin)
	lean = signf(_lin) * x * x * x * (x * (x * 6.0 - 15.0) + 10.0)
	amt = absf(lean)
	return _shuffle(delta)


func _push(c: KinematicCollision3D, v_in: float, delta: float, grip: float) -> void:
	var rb := c.get_collider() as RigidBody3D
	if rb == null or rb.freeze or rb.is_in_group(SKIP_GROUP) or rb.has_meta("no_brace_push"):
		return
	# the push falls off as the body gets going (a motor's stall-to-free-speed line), so a body whose
	# friction eats most of the force creeps at a fraction of the walk instead of speeding up
	var v0 := maxf(v_in * num("shove_k"), 0.05)
	var vb := rb.linear_velocity.dot(into)
	var dv := maxf(v0 - vb, 0.0)
	var j := minf(force_n(grip) * clampf(1.0 - vb / v0, 0.0, 1.0) * delta, rb.mass * dv)
	if j <= 0.0:
		return
	var at := c.get_position()
	at.y = minf(at.y, rb.global_position.y + 0.25)          # at or under its middle: a shove, not a flip
	rb.sleeping = false
	rb.apply_impulse(into * j, at - rb.global_position)
	stats["pushed_n_s"] += j
	stats["max_push_ms"] = maxf(stats["max_push_ms"], rb.linear_velocity.length())


## Shuffle steps while braced: one each shuffle_s, or each shuffle_m the body creeps.
func _shuffle(delta: float) -> int:
	if shuffle > 0.0:
		shuffle += delta / maxf(num("shuffle_dur"), 0.05)
		if shuffle >= 1.0:
			shuffle = 0.0
			return shuffle_side
		return 0
	if not on:
		_since = 0.0
		_creep = 0.0
		return 0
	_since += delta
	_creep += real * delta
	var jit := 0.7 + 0.6 * fposmod(sin(float(stats["shuffles"]) * 12.9898) * 43758.5453, 1.0)
	if legs() > 0.5 and (_creep > num("shuffle_m") or _since > num("shuffle_s") * jit):
		shuffle = 0.001
		shuffle_side = -shuffle_side
		stats["shuffles"] += 1
		_since = 0.0
		_creep = 0.0
	return 0


## Grab a loose body in reach: a ray from `from` along `dir`, reach_m + `extra` long. Vehicles, logs and frozen bodies
## can't be taken. Returns true if it now holds one.
func try_grab(b: CharacterBody3D, from: Vector3, dir: Vector3, extra := 0.0) -> bool:
	var reach := num("reach_m") + extra
	var q := PhysicsRayQueryParameters3D.create(from, from + dir.normalized() * reach)
	q.exclude = [b.get_rid()]
	q.collision_mask = b.collision_mask
	var r := b.get_world_3d().direct_space_state.intersect_ray(q)
	var rb := r.get("collider") as RigidBody3D if not r.is_empty() else null
	if rb == null:
		return false
	if rb == null or rb is VehicleBody3D or rb.freeze or rb.is_in_group(SKIP_GROUP) or rb.has_meta("no_brace_grab"):
		return false
	var at: Vector3 = r.get("position", rb.global_position)
	held = rb
	_hold_local = b.global_transform.affine_inverse() * at
	_anchor_off = b.global_basis.inverse() * (rb.global_position - at)
	_lag = 0.0
	stats["grabs"] += 1
	return true


## Nobody driving: ease the pose back to standing.
func settle(delta: float) -> void:
	on = false
	_lin = move_toward(_lin, 0.0, delta / maxf(num("pose_s"), 0.05))
	var x := absf(_lin)
	lean = signf(_lin) * x * x * x * (x * (x * 6.0 - 15.0) + 10.0)
	amt = absf(lean)


func release() -> void:
	if held:
		stats["drops"] += 1
	held = null
	_lag = 0.0
	_edir = Vector3.ZERO


func _drag(b: CharacterBody3D, delta: float, grip: float, v_cmd: float) -> void:
	if not is_instance_valid(held) or not held.is_inside_tree() or held.freeze:
		release()
		return
	var hand := b.global_transform * _hold_local
	var e := hand + b.global_basis * _anchor_off - held.global_position   # where its centre should be
	e.y = 0.0
	_lag = e.length()
	_edir = e / _lag if _lag > 0.001 else Vector3.ZERO
	if _lag > num("break_m"):
		release()                                             # it got away (or the walker did)
		return
	# follow the hand at the walker's own speed plus a capped catch-up (no fling into the walker),
	# pulled through its centre (it slides, it isn't spun)
	var catch := (e / maxf(num("hold_tau"), 0.05)).limit_length(num("slack_m") * 6.0)
	var dv := real_v + catch - held.linear_velocity
	dv.y = 0.0                                                # drag along the ground, never lift
	var j := dv * held.mass * 0.5
	# the same stall-to-free-speed line as a push: a load whose friction eats most of the pull creeps
	var v0 := maxf(v_cmd * num("shove_k"), 0.3)
	var vl := maxf(held.linear_velocity.dot(_edir), 0.0)
	var cap := force_n(grip) * clampf(1.0 - vl / v0, 0.0, 1.0) * delta
	if j.length() > cap:
		j = j.normalized() * cap
	held.sleeping = false
	held.apply_central_impulse(j)
	stats["pulled_n_s"] += j.length()


## A walker's wish with the part that walks away from a lagging load slowed (call before driving).
func limit(wish: Vector3) -> Vector3:
	if held == null or _lag <= num("slack_m"):
		return wish
	var away := wish.dot(_edir)
	if away <= 0.0:
		return wish
	var k := clampf(1.0 - (_lag - num("slack_m")) / maxf(num("slack_m") * 2.0, 0.01), 0.0, 1.0)
	_held_back = (1.0 - k) * away / maxf(wish.length(), 0.01)
	return wish - _edir * away * (1.0 - k)


## Interact tap: grab what is in reach, or let go. True if it used the tap (the caller claims it).
## `froms` = ray starts tried in turn (chest, then low for things on the ground).
func toggle_grab(b: CharacterBody3D, froms: Array, dir: Vector3, extra := 0.0) -> bool:
	if held:
		release()
		return true
	for f in froms:
		if try_grab(b, f, dir, extra):
			return true
	return false


func summary() -> Dictionary:
	var s := stats.duplicate()
	s["on"] = on
	s["lean"] = snappedf(lean, 0.01)
	s["holding"] = held != null
	return s
