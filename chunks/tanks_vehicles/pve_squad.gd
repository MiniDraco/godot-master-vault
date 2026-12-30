class_name PveSquad
extends Node
## The units of one engaged formation. Holds the order (attack / retreat) and the morale check:
## the squad pulls out when its strength falls under BREAK_AT of what it came with, when half its
## units are gone, when its ammo is nearly spent, or after MAX_FIGHT_S. Each unit still decides its
## own moves (PveUnit's brain); the squad gives them a place in the line and a way out.
##
## Two modes:
## - "player": sent at the player (a raid, --pve-now): the objective is the player, as before;
## - "route": on an overlord directive (patrol, attack, escort): it keeps to its formation's road,
##   a column with the objective a little ahead, and fights whatever its faction is at war with.
##   It turns on the player only when hostile by Rep's stance or provoked (provoke(), for PROVOKE_S,
##   refreshed by every further poke); out of the player's ring it drives on and goes back to the
##   sim, still on its way.

const BREAK_AT := 0.35
const AMMO_OUT := 0.15
const MAX_FIGHT_S := 420.0
const SPACING := 16.0
const PROVOKE_S := 180.0                        # how long a poked squad stays hostile to the player
const AHEAD_M := 80.0                           # route mode: the objective this far up the road

var fid := ""
var world: Node
var units: Array = []
var order := "attack"
var why := ""
var objective := Vector3.ZERO
var exit_p := Vector3.ZERO
var strength_start := 0.0
var t := 0.0
var _check := 0.0
var done := false
var won := false
var provoked := false                         # the player has poked it (a hit, or a round through a sensor bubble)
var provoked_t := 0.0
var provoked_why := ""
var vs_player := true                          # sent at the player: hostile to them whatever the stance
var mode := "player"                            # "player" | "route" (see above)
var route := PackedVector3Array()
var kind := "raid"
var faction := ""
var home := ""
var fight_t := 0.0                              # route mode: time spent fighting (the morale timeout counts this)
var stall_t := 0.0                              # route mode: seconds with no fight and no progress
var _stall_p := Vector3.INF
const STALL_S := 30.0                           # ... then it goes back to the sim, still on its way ("passed")
const STALL_M := 10.0
var off_screen := 0                             # its units over the live budget, kept in the sim (PveWorld.MAX_LIVE)
var alerted_t := 0.0                            # a unit detected the player's military machine (PveWorld._hostile_to_player)
const ALERT_S := 30.0                           # ... and the squad remembers it this long after the last sighting


func alert() -> void:
	if alerted_t <= 0.0:
		world.note(null, "squad %s detects the player's machine" % fid)
	alerted_t = ALERT_S


func provoke(why: String) -> void:
	provoked = true
	provoked_t = PROVOKE_S
	provoked_why = why


func hostile_to_player() -> bool:
	return vs_player or provoked


func fighting() -> bool:
	return units.any(func(u): return not u.dead and not u.gone and u.target != null and u.state in ["engage", "evade", "hold", "bound", "cover"])


func strength_now() -> float:
	var s := 0.0
	for u in units:
		if not u.dead and not u.gone:
			s += world.link.unit_strength({"uid": u.uid, "design": u.rec["design"], "kind": u.kind, "class": u.cls,
				"loadout": u.rec["loadout"], "condition": u.condition(), "ammo": u.ammo_fraction()})
	return s


func _physics_process(delta: float) -> void:
	if done:
		return
	t += delta
	_check -= delta
	alerted_t = maxf(alerted_t - delta, 0.0)
	if provoked and not vs_player:
		provoked_t -= delta
		if provoked_t <= 0.0:
			provoked = false
			world.note(null, "squad %s calms down (provoked by %s)" % [fid, provoked_why])
	var live := units.filter(func(u): return not u.dead and not u.gone)
	if live.is_empty():
		done = true
		world.squad_done(self)
		return
	if _check > 0.0:
		return
	_check = 1.0
	var busy := fighting()
	if busy:
		fight_t += 1.0
	# a route squad with nothing to fight that has stopped getting anywhere (survivors at the edge of
	# the baked navmesh after a win, a road the navmesh doesn't cover): it carries on in the sim
	if mode == "route" and order != "retreat" and not busy:
		var cc := Vector3.ZERO
		for u in live:
			cc += u.global_position
		cc /= live.size()
		if not _stall_p.is_finite() or cc.distance_to(_stall_p) > STALL_M:
			_stall_p = cc
			stall_t = 0.0
		else:
			stall_t += 1.0
		if stall_t > STALL_S:
			why = "no enemy, not moving: back to the sim on its way"
			world.note(null, "squad %s: %s" % [fid, why])
			for u in live:
				u.gone = true
				u.steer.free_agent()
				world.unit_gone(u, "drove on")
			return
	else:
		stall_t = 0.0
		_stall_p = Vector3.INF
	if mode == "route" and route.size() >= 2:
		var c := Vector3.ZERO
		for u in live:
			c += u.global_position
		c /= live.size()
		var s := StrategyLink._nearest_s(route, c)
		if kind == "patrol" and s > StrategyLink._length(route) - 25.0:
			route.reverse()                            # a patrol at the end of its road turns round
			s = StrategyLink._nearest_s(route, c)
		objective = StrategyLink._point_at(route, minf(s + AHEAD_M, StrategyLink._length(route)))
	elif world.player and is_instance_valid(world.player):
		objective = world.player.global_position
	if order == "attack" and world.player_out and hostile_to_player():
		won = true
		_retreat("the player's machine is knocked out")
	elif order == "attack" and (mode == "player" or busy or fight_t > 0.0):
		var dead := units.filter(func(u): return u.dead).size()
		var ammo: float = live.reduce(func(a, u): return a + u.ammo_fraction(), 0.0) / live.size()
		var s := strength_now()
		if s < strength_start * BREAK_AT:
			_retreat("strength %.2f of %.2f" % [s, strength_start])
		elif dead * 2 >= units.size():
			_retreat("lost %d of %d" % [dead, units.size()])
		elif ammo < AMMO_OUT:
			_retreat("ammo %.0f %%" % (ammo * 100))
		elif (fight_t if mode == "route" else t) > MAX_FIGHT_S:
			_retreat("fight timeout")


## Bounding overwatch: at most half the squad (at least one unit) on the move at once; the rest
## hold where they are and fire.
func may_bound(u: Node) -> bool:
	var live := units.filter(func(x): return not x.dead and not x.gone)
	var moving := live.filter(func(x): return x != u and x.state == "bound").size()
	return moving < maxi(1, live.size() / 2)


func _retreat(reason: String) -> void:
	order = "retreat"
	why = reason
	world.note(null, "squad %s retreats: %s" % [fid, reason])


## Each unit's place: a line abreast across the approach, short of the objective; on a route, a
## staggered column behind the objective.
func rally_point(u: Node) -> Vector3:
	if order == "pass":
		return exit_point(u)
	var i := units.find(u)
	if mode == "route" and route.size() >= 2:
		var s := StrategyLink._nearest_s(route, objective)
		var fwd := StrategyLink._point_at(route, s + 5.0) - StrategyLink._point_at(route, maxf(s - 5.0, 0.0))
		fwd.y = 0.0
		fwd = fwd.normalized() if fwd.length() > 0.01 else Vector3.FORWARD
		var side := fwd.cross(Vector3.UP)
		return objective - fwd * (14.0 * i) + side * (6.0 if i % 2 == 0 else -6.0)
	var dir := (objective - exit_p)
	dir.y = 0
	dir = dir.normalized()
	var side := dir.cross(Vector3.UP)
	return objective - dir * 60.0 + side * (i - (units.size() - 1) * 0.5) * SPACING


func exit_point(u: Node) -> Vector3:
	var i := units.find(u)
	var dir := (exit_p - objective)
	dir.y = 0
	var side := dir.normalized().cross(Vector3.UP)
	return exit_p + side * (i - (units.size() - 1) * 0.5) * 8.0
