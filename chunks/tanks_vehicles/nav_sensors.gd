class_name NavSensors
extends RefCounted
## The player's side of detection: which enemy units the machine you're in actually picks up.
## It mirrors PveWorld.detects (enemy -> player): inside your sensor range x the unit's signature,
## and with line of sight. Without this the satnav would be a radar that sees through hills.
##
##   var s := NavSensors.new()
##   s.world = pve_world                       # duck-typed: los(u, target) -> bool
##   s.observer = func(): return {"node": truck, "kind": "truck"}
##   s.detects(unit)                           # -> bool
##
## Unit signature: PveSignature.compute (game/modules/pve/signature.gd) when that script exists,
## else the same formula's size term. A unit that fired in the last 3 s shows up further away; a
## powered-down one (`powered` false) only very close. Numbers marked "ours".

## Sensor range of what you're in, against a signature-1.0 target (a small mech, powered, cool).
## Ours: a mech's sensor suite, a suit's helmet set, eyes and mirrors from a truck cab or the
## loader's cage, a pilot on foot.
const RANGE := {"mech": 600.0, "suit": 400.0, "truck": 350.0, "loader": 250.0, "pilot": 300.0}
const SIGHT_M := 700.0               # PveWorld.SIGHT_M: nobody sees further
const SIG_SCRIPT := "res://modules/pve/signature.gd"
## PveSignature.SIZE, used when that script isn't there (the nav test project)
const SIZE := {"pilot": 0.12, "civilian": 0.5, "suit": 0.45, "small": 1.0, "mid": 1.7, "giant": 3.0, "vehicle": 0.8}

var world                            # PveWorld or anything with los(u, target)
var observer := Callable()           # () -> {node: Node3D, kind: String} or {}
var los_fn := Callable()             # (unit, observer node) -> bool; default world.los
var clock := 0.0
var _sig = null                      # the PveSignature script, if present
var _shots := {}                     # uid -> [shots seen, clock when that count last went up]


func _init() -> void:
	if ResourceLoader.exists(SIG_SCRIPT):
		_sig = load(SIG_SCRIPT)


func step(dt: float) -> void:
	clock += dt


func detects(u: Node3D) -> bool:
	if not observer.is_valid():
		return false
	var ob: Dictionary = observer.call()
	if ob.is_empty() or ob.get("node") == null or not is_instance_valid(ob["node"]):
		return false
	var me: Node3D = ob["node"]
	var reach := minf(float(RANGE.get(ob.get("kind", "pilot"), 300.0)) * signature(u), SIGHT_M)
	reach *= float(me.get_meta("sensor_mult", 1.0))     # damaged sensors see less (game/modules/regions)
	var d := Vector2(u.global_position.x - me.global_position.x, u.global_position.z - me.global_position.z).length()
	if d > reach:
		return false
	if los_fn.is_valid():
		return los_fn.call(u, me)
	return eye_line(me, u)


## Line of sight from your eye to the unit's upper body (mask 1 | 8: terrain, buildings and wrecks,
## as PveWorld's own rays), the way the PvE-AI session suggested; PveWorld.los starts at the unit's
## gun height, which is the enemy's view, not yours.
func eye_line(me: Node3D, u: Node3D) -> bool:
	if not me.is_inside_tree():
		return true
	var space := me.get_world_3d().direct_space_state
	var eye: Vector3 = me.eye.global_position if me.get("eye") != null and me.eye is Node3D else me.global_position + Vector3(0, 2.0, 0)
	var h: float = float(u.get("height")) if u.get("height") != null else 3.0
	var to := u.global_position + Vector3(0, h * 0.6, 0)
	var q := PhysicsRayQueryParameters3D.create(eye, to, 1 | 8)
	var ex: Array[RID] = []
	for n in [me, u]:
		if n is CollisionObject3D:
			ex.append(n.get_rid())
	q.exclude = ex
	var r := space.intersect_ray(q)
	return r.is_empty() or r["collider"] == u or (r["position"] as Vector3).distance_to(to) < 1.5


## How visible this unit is (1.0 = a small mech standing powered on and cool).
func signature(u: Node3D) -> float:
	# PveUnit inputs (PvE-AI session, 2026-11-04): kind mech / vehicle / pa; speed_now(); no heat
	# state (0); last_fired_t on the unit's own clock t; no signature_mult yet; always powered unless dead
	var k := str(u.get("kind")) if u.get("kind") != null else "mech"
	var kind: String = {"pa": "suit", "vehicle": "vehicle", "suit": "suit"}.get(k, "mech")
	var cls := str(u.get("cls")) if u.get("cls") != null else "small"
	var powered: bool = bool(u.get("powered")) if u.get("powered") != null else not bool(u.get("dead"))
	var heat: float = float(u.get("heat")) if u.get("heat") != null else 0.0
	var spd := 0.0
	if u.has_method("speed_now"):
		spd = absf(float(u.speed_now()))
	elif u.get("speed") != null:
		spd = absf(float(u.get("speed")))
	var mult: float = float(u.get("signature_mult")) if u.get("signature_mult") != null else 1.0
	var fired_ago := INF
	var c = u.get("counters")
	var id := str(u.get("uid")) if u.get("uid") != null else str(u.get_instance_id())
	if u.get("last_fired_t") != null and u.get("t") != null:
		fired_ago = float(u.get("t")) - float(u.get("last_fired_t"))
	elif c is Dictionary and c.has("shots"):
		var n := int(c["shots"])
		var seen: Array = _shots.get(id, [n, -INF])
		if n > int(seen[0]):
			seen = [n, clock]
		_shots[id] = seen
		fired_ago = clock - float(seen[1])
	if _sig != null:
		return _sig.compute(kind, cls, powered, heat, spd, fired_ago, mult)
	var size: float = SIZE.get(cls if kind == "mech" else kind, 1.0)
	if not powered:
		return size * 0.12 * mult
	return size * (0.8 + 0.4 * heat) * minf(1.0 + 0.04 * spd, 1.5) * (1.5 if fired_ago < 3.0 else 1.0) * mult
