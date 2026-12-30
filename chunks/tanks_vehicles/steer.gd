class_name PveSteer
extends RefCounted
## Getting a machine to a point without pinning it on trees, buildings, wrecks or other machines.
##
## Layers, cheapest last:
## 1. **Path:** a NavigationServer3D path on the world's navmesh for this machine's size (PveNav;
##    trunks this machine snaps at a walk are left out, so it ploughs through saplings).
## 2. **Feelers:** three rays ahead at hip height for what the navmesh doesn't know (new wrecks,
##    felled logs, rubble). Each pushes the heading away, scaled by how close it is.
## 3. **RVO:** one NavigationServer3D avoidance agent per machine, for the other machines.
## 4. **Stuck recovery:** no progress for STUCK_S while trying to move. Each stage has a timeout:
##    ram (a breakable trunk and enough mass: back off and charge it), reverse, detour to a side
##    point, re-path from there, and finally give up the goal so the brain picks a new one.

const STUCK_S := 2.5            # no progress this long while trying = stuck
const PROGRESS_M := 0.6         # ... progress means moving at least this far
const REVERSE_S := 1.6
const DETOUR_S := 6.0
const RAM_BACK_S := 1.8
const RAM_RUN_S := 3.0
const GIVE_UP_AFTER := 4        # recoveries without real progress, then the goal is dropped
const RESET_PROGRESS_M := 8.0   # this far from where the trouble started = the trouble is over
const PIN_M := 1.5               # net move from the pin anchor that counts as getting anywhere
const NUDGE_S := 9.0            # last resort: pinned this long, it is set down on clear ground nearby
const FEELER_MASK := 1 | 8 | 16 # world (ground, buildings, trees) + rubble / wrecks + felled logs (forest LOG_LAYER)

var unit: Node3D                # PveUnit
var goal := Vector3.INF
var path := PackedVector3Array()
var path_i := 0
var want_speed := 0.0
var arrive_m := 3.0
var mode := "idle"              # idle, path, reverse, detour, ram_back, ram_run, gave_up
var mode_t := 0.0
var detour := Vector3.ZERO
var stats := {"stuck": 0, "reverse": 0, "detour": 0, "ram": 0, "gave_up": 0, "repath": 0, "nudge": 0, "pinned_max_s": 0.0}
var agent := RID()
var safe_v := Vector3.ZERO
var _safe_t := -1.0
var _watch_p := Vector3.ZERO
var _watch_t := 0.0
var _trouble_p := Vector3.INF
var _tries := 0
var _pinned := 0.0
var _repath_t := 0.0
var _last_block := {}
var _done := false
var _pin_anchor := Vector3.INF
var _pinned_rung := 0.0                 # _pinned when the last rung fired


func setup(u: Node3D, avoid_map: RID) -> void:
	unit = u
	if avoid_map.is_valid():
		agent = NavigationServer3D.agent_create()
		NavigationServer3D.agent_set_map(agent, avoid_map)
		NavigationServer3D.agent_set_radius(agent, u.nav_radius())
		NavigationServer3D.agent_set_height(agent, u.height)
		NavigationServer3D.agent_set_max_speed(agent, u.top_speed)
		NavigationServer3D.agent_set_neighbor_distance(agent, 25.0)
		NavigationServer3D.agent_set_max_neighbors(agent, 8)
		NavigationServer3D.agent_set_time_horizon_agents(agent, 1.5)
		NavigationServer3D.agent_set_avoidance_enabled(agent, true)
		NavigationServer3D.agent_set_avoidance_callback(agent, _on_safe)
		NavigationServer3D.agent_set_position(agent, u.global_position)


func free_agent() -> void:
	if agent.is_valid():
		NavigationServer3D.free_rid(agent)
		agent = RID()


func _on_safe(v: Vector3) -> void:
	safe_v = v
	_safe_t = unit.t


func go(to: Vector3, speed: float, arrive := 3.0) -> void:
	if goal.is_finite() and goal.distance_to(to) < 2.0 and mode != "gave_up" and mode != "idle":
		want_speed = speed
		return
	goal = to
	want_speed = speed
	arrive_m = arrive
	_done = false
	_repath()
	mode = "path"
	mode_t = 0.0
	_tries = 0
	_watch_p = unit.global_position
	_watch_t = 0.0


func stop() -> void:
	goal = Vector3.INF
	want_speed = 0.0
	mode = "idle"
	path = PackedVector3Array()


func arrived() -> bool:
	return goal.is_finite() and (_done or _flat(unit.global_position - goal).length() <= arrive_m)


func _repath() -> void:
	path = unit.world.nav_path(unit, unit.global_position, goal)
	path_i = 0
	_repath_t = 0.0


static func _flat(v: Vector3) -> Vector3:
	return Vector3(v.x, 0.0, v.z)


## Desired horizontal velocity this tick (before RVO).
func desired(delta: float) -> Vector3:
	mode_t += delta
	_repath_t += delta
	if not goal.is_finite() or mode == "idle" or mode == "gave_up":
		return Vector3.ZERO
	if arrived():
		mode = "idle"
		_done = true                                  # stays arrived even if it coasts past the circle
		return Vector3.ZERO
	var p := unit.global_position
	var v := Vector3.ZERO
	match mode:
		"reverse":
			v = -unit.fwd() * minf(want_speed, 3.0) + _flat(detour - p).normalized() * 1.0
			if mode_t > REVERSE_S:
				_begin_detour()
		"detour":
			v = _flat(detour - p).normalized() * want_speed * 0.7
			if _flat(detour - p).length() < 2.0 or mode_t > DETOUR_S:
				mode = "path"
				mode_t = 0.0
				stats["repath"] += 1
				_repath()
		"ram_back":
			v = -unit.fwd() * 3.0
			if mode_t > RAM_BACK_S:
				mode = "ram_run"
				mode_t = 0.0
		"ram_run":
			v = _flat(_last_block.get("at", goal) - p).normalized() * unit.top_speed
			if mode_t > RAM_RUN_S:
				mode = "path"
				mode_t = 0.0
				_repath()
		_:
			v = _follow(p) * want_speed
			v = _feel(v)
			if _repath_t > 8.0:                       # the world changes (wrecks, logs): refresh
				_repath()
	_watch(delta, v)
	return v


func _follow(p: Vector3) -> Vector3:
	if path.is_empty():
		return _flat(goal - p).normalized()
	var look := maxf(unit.radius + 2.5, 4.0)
	while path_i < path.size() - 1 and _flat(path[path_i] - p).length() < look:
		path_i += 1
	var d := _flat(path[path_i] - p)
	if d.length() < 0.3:
		d = _flat(goal - p)
	return d.normalized()


## Feelers: rays at hip height ahead and either side; obstacles the navmesh doesn't hold push the
## heading away. A trunk this machine snaps at its present speed doesn't count.
func _feel(v: Vector3) -> Vector3:
	if v.length() < 0.1:
		return v
	var space := unit.get_world_3d().direct_space_state
	var dir := v.normalized()
	var side := dir.cross(Vector3.UP)
	var reach := clampf(unit.speed_now() * 1.2 + unit.radius + 2.0, 4.0, 14.0)
	var push := Vector3.ZERO
	var y := Vector3(0, minf(unit.height * 0.4, 1.4), 0)
	for k in [[0.0, 1.0], [0.6, 0.75], [-0.6, 0.75]]:
		var a: float = k[0]
		var ray_dir := (dir * cos(a) + side * sin(a)).normalized()
		var from: Vector3 = unit.global_position + y + side * signf(a) * unit.radius * 0.6
		var q := PhysicsRayQueryParameters3D.create(from, from + ray_dir * reach * k[1], FEELER_MASK | PveUnit.LAYER)
		q.exclude = [unit.get_rid()]
		var r := space.intersect_ray(q)
		if r.is_empty():
			continue
		var n: Vector3 = r["normal"]
		if absf(n.y) > 0.7:                    # ground rising ahead, not a wall
			continue
		if unit.world.breakable(unit, r["rid"], r["shape"]):
			continue
		var close: float = 1.0 - from.distance_to(r["position"]) / (reach * k[1])
		var away := _flat(n).normalized()
		if away.length() < 0.1:
			away = -side * signf(a if a != 0.0 else 1.0)
		# slide along the obstacle rather than only bouncing off it
		var along := side if side.dot(away) >= 0.0 else -side
		push += (away * 0.6 + along * 0.8) * close * (1.4 if a == 0.0 else 0.8)
	if push.length() < 0.01:
		return v
	return (dir + push).normalized() * v.length()


## Stuck watch: real progress resets it; otherwise the recovery ladder.
func _watch(delta: float, v: Vector3) -> void:
	var p := unit.global_position
	if v.length() < 0.5:
		_watch_p = p
		_watch_t = 0.0
		return
	_watch_t += delta
	# pinned = no net move of PIN_M from an anchor: catches a machine dithering back and forth
	# in place too, which the short progress window below counts as moving
	if _flat(p - _pin_anchor).length() > PIN_M:
		_pin_anchor = p
		_pinned = 0.0
		_pinned_rung = 0.0
	else:
		_pinned += delta
	stats["pinned_max_s"] = maxf(stats["pinned_max_s"], _pinned)
	if _flat(p - _watch_p).length() >= PROGRESS_M:
		_watch_p = p
		_watch_t = 0.0
		if _trouble_p.is_finite() and _flat(p - _trouble_p).length() > RESET_PROGRESS_M:
			_tries = 0
			_trouble_p = Vector3.INF
		if _pinned - _pinned_rung < STUCK_S * 1.6:
			return
		_watch_t = STUCK_S                              # dithering: treat as stuck now
	if _pinned > NUDGE_S:
		# every move failed (boxed in by trunks it can't snap, both ways): what shipped games do
		# for AI — put it down on clear navmesh a few metres off, and count it
		var q: Vector3 = unit.world.clear_spot_near(unit)
		if q.is_finite():
			unit.global_position = q
			stats["nudge"] += 1
			unit.world.note(unit, "nudged %.1f m clear after %.1f s pinned" % [_flat(q - p).length(), _pinned])
			_pinned = 0.0
			_pinned_rung = 0.0
			_pin_anchor = q
			_watch_t = 0.0
			_watch_p = q
			mode = "path"
			mode_t = 0.0
			_repath()
			return
	if _watch_t < STUCK_S:
		return
	_watch_t = 0.0
	_watch_p = p
	_pinned_rung = _pinned
	stats["stuck"] += 1
	if not _trouble_p.is_finite():
		_trouble_p = p
	_tries += 1
	if _tries > GIVE_UP_AFTER:
		mode = "gave_up"
		stats["gave_up"] += 1
		unit.world.note(unit, "gave up on a goal %.0f m away after %d recoveries" % [_flat(goal - p).length(), _tries - 1])
		return
	_last_block = unit.world.blocker(unit)
	if _last_block.get("breakable_at_speed", false) and _tries <= 2 and mode != "ram_run":
		mode = "ram_back"
		stats["ram"] += 1
	elif _tries % 2 == 1:
		mode = "reverse"
		stats["reverse"] += 1
		_pick_detour()
	else:
		_pick_detour()
		_begin_detour()
	mode_t = 0.0


func _pick_detour() -> void:
	var p := unit.global_position
	var to_goal := _flat(goal - p).normalized()
	if to_goal.length() < 0.1:
		to_goal = unit.fwd()
	var side := to_goal.cross(Vector3.UP)
	var best := Vector3.ZERO
	var best_score := -INF
	var space := unit.get_world_3d().direct_space_state
	var dist := 7.0 + 3.0 * _tries
	for s in [1.0, -1.0]:
		for ang in [60.0, 100.0, 140.0]:
			var a: float = deg_to_rad(ang) * s
			var d := (to_goal * cos(a) + side * sin(a)).normalized()
			var from := p + Vector3(0, 1.2, 0)
			var q := PhysicsRayQueryParameters3D.create(from, from + d * dist, FEELER_MASK | PveUnit.LAYER)
			q.exclude = [unit.get_rid()]
			var r := space.intersect_ray(q)
			var free := dist if r.is_empty() else from.distance_to(r["position"])
			var score := free - absf(ang - 90.0) * 0.03 + randf() * 0.5
			if score > best_score:
				best_score = score
				best = p + d * maxf(free - unit.radius - 0.5, 2.0)
	detour = best


func _begin_detour() -> void:
	mode = "detour"
	mode_t = 0.0
	stats["detour"] += 1


## RVO: the safe velocity the server worked out last physics frame (if it's fresh).
func avoid(v: Vector3) -> Vector3:
	if not agent.is_valid():
		return v
	NavigationServer3D.agent_set_position(agent, unit.global_position)
	NavigationServer3D.agent_set_velocity(agent, v)
	if mode.begins_with("ram") or mode == "reverse":
		return v                                  # recovery moves are deliberate
	if unit.t - _safe_t > 0.1 or v.length() < 0.1:
		return v
	return Vector3(safe_v.x, 0.0, safe_v.z)
