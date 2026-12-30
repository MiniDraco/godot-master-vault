class_name PveUnit
extends CharacterBody3D
## One real machine spawned from a hidden-4X formation: a mech, a vehicle or a power-armour suit,
## with the sim's exact unit record (uid, design, loadout, condition, ammo).
##
## Body: walkers are a kinematic CharacterBody3D; they turn on the spot at their class rate and can
## side-step. Vehicles are a physical PveVehicleBody (a RigidBody3D child with its library mass,
## suspension, traction and slope limits; tracked ones skid-steer, wheeled ones turn no tighter than
## their turn radius) that this node follows; the brain only commands its speed and heading. Damage uses destruction's
## machine rule over the whole hull (armour soaks, then structure; DRules constants) so the sim's
## one number per unit, `condition`, is structure left.
##
## Brain (every state has a timeout, so nothing waits forever):
##   travel -> engage: close to the kind's BAND by bounds (bound -> hold), cover to cover, while at
##   most half the squad moves and the rest overwatch (PveSquad.may_bound); each unit works round
##   its own flank; blind near the band it goes to a firing spot that sees over the crest
##   (PveWorld.firing_spot); inside the band it strafes and fires; holds fire beyond FIRE_BAND x band
##   -> evade (sidestep under fire) ->
##   cover (put a trunk / building / wreck between it and the shooter, reload there) ->
##   retreat (squad order, condition < RETREAT_COND, or dry) -> gone (out of range: written back)

signal died(unit: PveUnit, by: Node)

const LAYER := 32                              # PvE units; destruction uses 1, 2, 4, 8
const LOG_LAYER := 16                          # felled logs (game/modules/forest/forest.gd LOG_LAYER)
const GRAVITY := 9.81
const RETREAT_COND := 0.3
## Hull damage, crits and knock-outs: PveHull (hull.gd), shared with the player's mech.
## state -> longest it may last before the brain re-decides (s)
const TIMEOUT := {"travel": 90.0, "engage": 4.0, "evade": 1.6, "cover": 12.0, "hold": 6.0, "bound": 15.0, "retreat": 150.0, "rearm": 30.0}
## Where each kind fights from (m): squads close to this band through cover, then hold and fire.
## The band also stays inside the unit's own guns' reach (a flamethrower mech comes to ~60 m).
const BAND := {"pa": [50.0, 150.0], "vehicle": [100.0, 200.0], "small": [60.0, 140.0], "mid": [100.0, 220.0], "giant": [150.0, 350.0]}
## The band is this share of the longest gun's reach, clamped to BAND: walkers (mechs, suits) use
## the ground and come in close; vehicles stand off at their guns' range.
const BAND_REACH := {"vehicle": 0.25, "walker": 0.15}
## Gunnery, per round: a random error (rad, 1 sigma) = gun spread + base x (1 + SETTLE_K x
## e^(-settled s / SETTLE_S)) + own speed x MOVE_ERR, plus a lead misjudge held for the whole burst
## (the burst trails or overshoots a crossing target by target speed x LEAD_ERR, shrinking as the
## gunner tracks it: x (0.35 + e^(-tracked s / TRACK_S))), all x (1 + SUPPRESS_K x suppression,
## capped at SUPPRESS_CAP).
## "Settled" builds while the shooter stands (under 0.8 m/s) and resets on a new target. Hitscan
## rounds land at once, so the lead itself would be perfect; the misjudge is the gunner's.
## Automatic guns fire bursts (BURST_S of fire, then a BURST_GAP pause to re-lay), so a gun that
## fires 500 rpm puts maybe a third of that downrange, as crews do.
const AIM_BASE := {"mech": 0.0035, "vehicle": 0.0045, "pa": 0.006}
const SETTLE_K := 1.5
const SETTLE_S := 1.5
const MOVE_ERR := 0.0015
const LEAD_ERR := 0.0016
const TRACK_S := 3.0
const SUPPRESS_K := 0.25
const SUPPRESS_CAP := 2.0          # suppression past this doesn't spoil the aim further (x1.5 at most)
const BURST_S := [0.8, 1.6]
const BURST_GAP := [0.6, 1.3]
const ACQUIRE_S := 0.8
const FIRE_BAND := 1.3              # holds fire beyond this x its fighting band              # a new target: the gunner lays on before the first round
const WALKER_TURN := {"small": 70.0, "mid": 40.0, "giant": 16.0, "pa": 140.0}       # controls mech.gd CLASS
## Sensor range (m) against a signature-1.0 target (a small mech standing, powered on, cool); the
## detection range is this x the target's PveSignature, with line of sight (PveWorld.detects).
const SENSOR_M := {"mech": 420.0, "vehicle": 380.0, "pa": 300.0}
const WALKER_ACC := {"small": 3.5, "mid": 2.0, "giant": 0.9, "pa": 2.5}

static var _catalog := {}
## Where a unit's tick goes (usec, summed over all units; the stress test reads and resets it).
static var PROF := {"think": 0, "move": 0, "shoot": 0, "ticks": 0}
static var _glb_cache := {}
## Visible motion (game/modules/motion: running gear, turret lay, crews, suit gait). Loaded by path so
## pve/godot, which has no motion module, runs without it.
const MOTION_PATH := "res://modules/motion/unit_motion.gd"
static var _motion_script: Variant = null

var world: Node                                # PveWorld
var squad: Node                                # PveSquad
var rec: Dictionary                            # the sim record (uid, design, kind, class, condition, loadout, ammo)
var stats: Dictionary
var uid := ""
var kind := "mech"
var cls := "small"
var faction := ""
var mass_t := 8.0
var radius := 1.6
var height := 4.5
var top_speed := 6.0
var wheeled := false
var turn_radius := 0.0
var vbody: PveVehicleBody                      # vehicles: the physical body (this node follows it)
var hull: PveHull
var weapons: Array = []                        # {id, ammo: PveAmmo, cool, spec}
var heading := 0.0
var speed := 0.0                               # signed, along heading
var lateral := 0.0
var t := 0.0
var steer: PveSteer
var state := "travel"
var state_t := 0.0
var target: Node3D
var threat_p := Vector3.INF
var suppression := 0.0
var strafe_sign := 1.0
var flank_sign := 1.0                          # which side this unit works round on the way in (alternates through the squad)
var cover_p := Vector3.INF
var dead := false
var dead_reason := ""
var gone := false
var killed_by := ""
var events: Array = []
var counters := {"shots": 0, "hits_taken": 0, "kj_taken": 0.0, "evades": 0, "covers": 0, "switches": 0, "dry": 0}
var _los_t := 0.0
var _los_ok := false
var _vis: Node3D
var _last_weapon := -1
var _last_pd := INF
var _blind_t := 0.0
var _vis_frac := 0.55                          # what part of the target shows (PveWorld.los_frac)
var _blind_total := 0.0                        # engaged and blind this long without a break
var _settle := 0.0
var _track_t := 0.0                            # seconds on the same target in sight
var _aim_target: Node3D
var _burst_left := 0.0                         # seconds of the current burst left
var _gap := 0.0                                # pause before the next burst
var _lead_bias := 0.0                          # this burst's lead misjudge (rad, + = ahead of the target)
var bound_goal := Vector3.INF
var last_fired_t := -INF                       # unit time (t) of its last round
var bad_spots: Array = []                      # {p, until}: bound goals it failed to reach (PveWorld skips them)
var _hold_for := 3.0
var motion: Node                               # UnitMotion when the game has it (else null)
var muzzle_lead := -1.0                        # PveWorld.fire: muzzle flash this far ahead of the round's start (-1: radius + 0.5)


static func catalog() -> Dictionary:
	if _catalog.is_empty():
		var dir: String = (PveUnit as Script).resource_path.get_base_dir()
		_catalog = JSON.parse_string(FileAccess.get_file_as_string(dir + "/data/units.json"))
	return _catalog


## Stats for a design id; rolled mech designs resolve by class (and template for the look).
static func stats_of(design: String, kind_: String, cls_: String, template := "") -> Dictionary:
	var c := catalog()
	if c["designs"].has(design):
		return c["designs"][design]
	if kind_ == "mech":
		var s: Dictionary = c["mech_class"].get(cls_, c["mech_class"]["small"]).duplicate()
		var tpl := template
		if tpl == "":
			tpl = "quad" if design.contains("quad") else ("reverse_joint" if design.contains("reverse") else "biped")
		s["glb"] = c["mech_glb"].get(cls_ + "/" + tpl, c["mech_glb"]["small/biped"])
		s["class"] = cls_
		s["length_m"] = s["radius_m"] * 1.4
		s["width_m"] = s["radius_m"] * 1.4
		return s
	return c["designs"]["civ_utility_4x4"]


func setup(w: Node, record: Dictionary, at: Vector3, yaw: float, visuals: bool) -> void:
	world = w
	rec = record
	uid = record["uid"]
	kind = record["kind"]
	cls = record["class"]
	faction = record.get("faction", "")
	stats = stats_of(record["design"], kind, cls, record.get("template", ""))
	name = "%s_%s" % [uid, record["design"]]
	mass_t = float(stats["mass_t"])
	radius = float(stats["radius_m"]) if kind != "vehicle" else float(stats["width_m"]) * 0.5 + 0.2
	height = float(stats["height_m"])
	wheeled = kind == "vehicle"
	turn_radius = maxf(float(stats.get("turn_radius_m", 0.0)), 4.0) if wheeled else 0.0
	# cross-country: vehicles at their off-road speed, walkers at their pace
	top_speed = float(stats["offroad_ms"]) if wheeled else float(stats["speed_ms"])
	if kind == "pa":
		top_speed = maxf(top_speed, 1.5)
	hull = PveHull.make(stats, float(record.get("condition", 1.0)))
	var cond := clampf(float(record.get("condition", 1.0)), 0.0, 1.0)
	var fill := float(record.get("ammo", 1.0))
	var ids: Array = record.get("loadout", {}).get("weapons", []).duplicate()
	if record.get("loadout", {}).get("held"):
		ids.append(record["loadout"]["held"])
	if ids.is_empty():
		ids = stats.get("weapons", []).duplicate()
	for id in ids:
		var a := PveAmmo.make(str(id), fill)
		if a:
			weapons.append({"id": id, "ammo": a, "cool": randf() * 0.5, "spec": a.spec})
	collision_layer = LAYER
	collision_mask = 1 | 8 | LAYER | LOG_LAYER
	platform_floor_layers &= ~LOG_LAYER              # a log it stands on is not a platform to ride (as forest.gd does for anchors)
	platform_wall_layers &= ~LOG_LAYER
	floor_snap_length = 1.2
	floor_max_angle = deg_to_rad(42.0)
	safe_margin = 0.02
	if wheeled:
		# the vehicle is its physical body; this node carries no collision of its own
		collision_layer = 0
		collision_mask = 0
		vbody = PveVehicleBody.new()
		vbody.setup(self, stats)
		add_child(vbody)                                # top_level: entering the tree it takes this node's transform
	else:
		var cs := CollisionShape3D.new()
		var c := CapsuleShape3D.new()
		c.radius = radius * 0.75
		c.height = maxf(height, c.radius * 2.0 + 0.1)
		cs.shape = c
		cs.position.y = c.height * 0.5
		add_child(cs)
	if squad and "units" in squad:
		flank_sign = 1.0 if squad.units.size() % 2 == 0 else -1.0
		strafe_sign = flank_sign
	heading = yaw
	position = at
	rotation.y = yaw
	if visuals:
		_load_visual(str(stats["glb"]))
	steer = PveSteer.new()


func _ready() -> void:
	steer.setup(self, world.avoid_map())


func _exit_tree() -> void:
	steer.free_agent()


func _load_visual(rel: String) -> void:
	var path: String = world.ws_path(rel)
	if not _glb_cache.has(path):
		var doc := GLTFDocument.new()
		var st := GLTFState.new()
		if doc.append_from_file(path, st) != OK:
			_glb_cache[path] = null
		else:
			_glb_cache[path] = doc.generate_scene(st)
	var src: Node3D = _glb_cache[path]
	if src == null:
		return
	_vis = Node3D.new()
	_vis.rotation.y = PI                            # library GLBs face +Z; bodies face -Z
	var inst := src.duplicate()
	_vis.add_child(inst)
	add_child(_vis)
	if kind != "mech":
		if _motion_script == null:
			_motion_script = load(MOTION_PATH) if ResourceLoader.exists(MOTION_PATH) else false
		if _motion_script is Script and (_motion_script as Script).can_instantiate():
			motion = (_motion_script as Script).new()
			motion.attach(self, inst, path)
			add_child(motion)


func fwd() -> Vector3:
	return Vector3(-sin(heading), 0.0, -cos(heading))


## The PveUnit a ray or contact hit: the unit itself, or a vehicle's physical body. null otherwise.
static func of_collider(o: Object) -> PveUnit:
	if o is PveUnit:
		return o
	if o is Node and (o as Node).has_meta("pve_unit"):
		return (o as Node).get_meta("pve_unit") as PveUnit
	return null


## Its physics RIDs (for ray / shape query excludes).
func rids() -> Array[RID]:
	var out: Array[RID] = [get_rid()]
	if vbody:
		out.append(vbody.get_rid())
	return out


## Footprint for path planning: vehicles need most of their length, they turn on wheels.
func nav_radius() -> float:
	return maxf(radius, float(stats.get("length_m", 0.0)) * 0.42) if wheeled else radius


func speed_now() -> float:
	return Vector2(velocity.x, velocity.z).length()


func condition() -> float:
	return hull.condition()


func ammo_fraction() -> float:
	if weapons.is_empty():
		return 0.0
	return weapons.reduce(func(a, w): return a + (w["ammo"] as PveAmmo).fraction(), 0.0) / weapons.size()


func armed() -> bool:
	return weapons.any(func(w): return (w["ammo"] as PveAmmo).state() != PveAmmo.DRY)


func _set_state(s: String, why := "") -> void:
	if s == state:
		return
	events.append({"t": snappedf(t, 0.01), "from": state, "to": s, "why": why})
	if events.size() > 60:
		events.pop_front()
	state = s
	state_t = 0.0


# ---- per tick -------------------------------------------------------------------------------
func _physics_process(delta: float) -> void:
	if dead or gone:
		return
	t += delta
	state_t += delta
	suppression = maxf(suppression - delta * 0.35, 0.0)
	for w in weapons:
		(w["ammo"] as PveAmmo).tick(delta)
		w["cool"] = maxf(float(w["cool"]) - delta, 0.0)
	var t0 := Time.get_ticks_usec()
	_think(delta)
	var t1 := Time.get_ticks_usec()
	_move(delta)
	var t2 := Time.get_ticks_usec()
	_shoot_tick(delta)
	PROF["think"] += t1 - t0
	PROF["move"] += t2 - t1
	PROF["shoot"] += Time.get_ticks_usec() - t2
	PROF["ticks"] += 1


func _think(_delta: float) -> void:
	_los_t -= _delta
	if target and (not is_instance_valid(target) or target.get("dead") == true):
		target = null
	if _los_t <= 0.0:
		_los_t = 0.4 + randf() * 0.2
		var cand: Node3D = world.nearest_enemy(self)
		if cand:
			target = cand
		var fr: float = world.los_frac(self, target) if target != null else -1.0
		_los_ok = fr >= 0.0
		if _los_ok:
			_vis_frac = fr
	if state in ["engage", "bound", "hold"]:
		_blind_total = 0.0 if _los_ok else _blind_total + _delta
	var order: String = squad.order if squad else "attack"
	var p := global_position
	# the reasons to leave, in order
	if state != "retreat" and (order == "retreat" or condition() < RETREAT_COND or (not armed() and not weapons.is_empty())):
		var why := "squad order" if order == "retreat" else ("damage %.0f %%" % (condition() * 100) if condition() < RETREAT_COND else "out of ammo")
		if not armed():
			counters["dry"] += 1
		_set_state("retreat", why)
	match state:
		"travel":
			var to: Vector3 = squad.rally_point(self) if squad else p
			var hurry := 1.0 if order == "pass" and suppression > 0.2 else 0.7
			steer.go(to, top_speed * (0.5 + 0.5 * condition()) * (hurry if wheeled else 1.0), 6.0)
			# a convoy is out of the fight once it's past the player and pulling away (a bend can
			# take the road outside the ring on the way in)
			var pd := _flat(p - world.player.global_position).length() if world.player else INF
			var leaving := pd > _last_pd + 0.01
			_last_pd = pd
			var on_route: bool = squad != null and squad.mode == "route" and order != "pass"
			if order == "pass" and ((world.out_of_range(self) and leaving and state_t > 5.0) or _flat(p - to).length() < 12.0):
				gone = true
				steer.free_agent()
				world.unit_gone(self, "drove on")
			elif on_route and target == null and world.out_of_range(self) and (leaving or steer.arrived()) and state_t > 5.0:
				gone = true                              # on its way somewhere: out of the player's ring it goes back to the sim
				steer.free_agent()
				world.unit_gone(self, "drove on")
			elif armed() and target and _los_ok and _dist(target) < _engage_range() * 1.3:
				_set_state("engage", "contact")
			elif armed() and target and order == "attack" and (steer.arrived() or steer.mode == "idle") and state_t > 2.0:
				# at the rally point and the target is out of sight (a crest, a building): go and find it
				_set_state("engage", "hunting")
			elif state_t > TIMEOUT["travel"] or steer.mode == "gave_up":
				state_t = 0.0
				steer.stop()
		"engage":
			if target == null:
				_set_state("travel", "lost target")
			else:
				_engage()
		"evade":
			if state_t > TIMEOUT["evade"]:
				_set_state("engage", "evade done")
		"cover":
			if not cover_p.is_finite():
				_set_state("engage", "no cover")
			else:
				steer.go(cover_p, top_speed, 1.5)
				if steer.arrived():
					_set_state("hold", "in cover")
				elif state_t > TIMEOUT["cover"] or steer.mode == "gave_up":
					_set_state("engage", "cover timeout")
		"hold":
			steer.stop()
			var reloading := weapons.any(func(w): return (w["ammo"] as PveAmmo).state() == PveAmmo.RELOADING)
			if state_t > TIMEOUT["hold"] or (state_t > _hold_for and not reloading and suppression < 0.5):
				_set_state("engage", "peek")
		"bound":
			# a dash to the next cover on the way in; then hold there, settle and fire
			steer.go(bound_goal, top_speed, 2.0)
			if steer.arrived() or state_t > TIMEOUT["bound"] or steer.mode == "gave_up":
				if not steer.arrived():
					# didn't get there: don't pick that spot again for a while
					bad_spots.append({"p": bound_goal, "until": t + 30.0})
					if bad_spots.size() > 8:
						bad_spots.pop_front()
				_hold_for = randf_range(2.5, 4.5)
				_set_state("hold", "bounded")
		"retreat":
			var exit_p: Vector3 = squad.exit_point(self) if squad else p + (p - (target.global_position if target else p + fwd())).normalized() * 300.0
			steer.go(exit_p, top_speed, 10.0)
			if steer.mode == "gave_up":
				steer.stop()
			if state_t > TIMEOUT["retreat"] or world.out_of_range(self) or _flat(p - exit_p).length() < 12.0:
				gone = true
				steer.free_agent()
				world.unit_gone(self, "withdrew")


func _engage() -> void:
	var tp := target.global_position
	var d := _dist(target)
	var band := _engage_range()
	var to := _flat(tp - global_position).normalized()
	var side := to.cross(Vector3.UP) * strafe_sign
	if randf() < 0.004 or state_t > TIMEOUT["engage"]:
		strafe_sign = -strafe_sign
		state_t = 0.0
	var all_reloading := not weapons.is_empty() and weapons.all(func(w): return not (w["ammo"] as PveAmmo).ready())
	var far := d > band * 1.2
	# under fire inside the band: get behind something. Still out of range: being shot at is a
	# reason to bound to the next cover forward, not to hide where it is (that's how a squad gets
	# pinned at 500 m); only a real pounding stops the approach for a while.
	if (suppression > (3.0 if far else 1.5) or (all_reloading and suppression > 0.3 and not far)) and _find_cover():
		counters["covers"] += 1
		_set_state("cover", "suppressed" if suppression > 1.5 else "reloading under fire")
		return
	var goal: Vector3
	_blind_t = 0.0 if _los_ok else _blind_t + get_physics_process_delta_time()
	if _blind_t > 8.0:                                     # this side stays blind: try the other flank
		_blind_t = 0.0
		strafe_sign = -strafe_sign
		side = -side
	if not _los_ok or far:
		# bounding overwatch: while a squad-mate is on the move and we can see the target, stay put
		# and cover it (we fire from here); then it's our turn
		if _los_ok and squad and squad.has_method("may_bound") and not squad.may_bound(self):
			steer.stop()
			_hold_for = randf_range(1.5, 3.0)
			_set_state("hold", "overwatch")
			return
		# close in by bounds: the next cover 20-70 m nearer (up to 120 m when far out; off to this
		# unit's flank, wider when blind), else open ground at that point; hold there before the next
		# Already inside the band but blind (a crest, a building, trees): work round the side
		# rather than walk on into the player's face.
		# Inside the band and blind, it's in dead ground under the target's crest: step back out to
		# where it saw from, not further in.
		var step := clampf(d - band, 20.0, 120.0 if d > band * 2.0 else 70.0) if far else (-10.0 if d < band else clampf(d - band * 0.75, 0.0, 15.0))
		var lateral_m := clampf(d * 0.2, 15.0, 45.0) if not _los_ok else randf_range(0.0, clampf(d * 0.12, 8.0, 30.0))
		if not far and not _los_ok:
			lateral_m = randf_range(20.0, 40.0)
		var flank := side if not _los_ok else to.cross(Vector3.UP) * flank_sign
		var around: Vector3 = global_position + to * step + flank * lateral_m
		var c: Vector3 = world.cover_near(self, tp, around, 25.0)
		if c.is_finite() and _flat(c - tp).length() < band * 0.6:
			c = Vector3.INF                                # cover that close is in the player's lap
		if not _los_ok and d < band * 2.0:
			# blind near the band: go where the gun can see from (over the crest, past the trees)
			var long_blind := _blind_total > 25.0
			var fs := Vector3.INF
			if d < band * 1.5:
				fs = world.firing_spot_near(self, target, minf(band * 0.5, 25.0))
			if not fs.is_finite():
				fs = world.firing_spot(self, target, band, 160.0 if long_blind else 90.0, 30.0 if long_blind else 45.0)
			if fs.is_finite():
				c = fs
				counters["firing_spots"] = counters.get("firing_spots", 0) + 1
		bound_goal = c if c.is_finite() else around
		counters["bounds"] = counters.get("bounds", 0) + 1
		_set_state("bound", "closing in" if _los_ok else "flanking")
		return
	elif d < band * 0.6:
		goal = global_position - to * 15.0 + side * 6.0    # too close: back off, sideways
		steer.go(goal, top_speed * 0.8, 2.0)
	else:
		goal = global_position + side * 14.0 + to * (d - band) * 0.3   # strafe across its aim
		steer.go(goal, top_speed * 0.55, 2.0)


## The band it closes to: where its most damaging gun that still has rounds works (kJ x rpm), so
## a flamethrower mech with a sidearm comes in to flame rather than plinking from 115 m.
func _engage_range() -> float:
	var best := -1.0
	var reach := 0.0
	for w in weapons:
		if (w["ammo"] as PveAmmo).state() != PveAmmo.DRY:
			var s: Dictionary = w["spec"]
			var dps := float(s.get("damage_kJ", 0.0)) * float(s.get("rpm", 60.0))
			if dps > best:
				best = dps
				reach = float(s["range_m"])
	return _band_for(reach)


## The fighting band for a gun of this reach (BAND for the kind, BAND_REACH share, never past
## 0.85 x reach).
func _band_for(reach: float) -> float:
	var b: Array = BAND.get(cls if kind == "mech" else kind, BAND["vehicle"])
	var band := clampf(reach * float(BAND_REACH["vehicle" if wheeled else "walker"]), b[0], b[1])
	return minf(band, maxf(reach * 0.85, 30.0))


## Cover: a big trunk, a building or a wreck within 45 m that sits between us and the shooter.
func _find_cover() -> bool:
	var from: Vector3 = threat_p if threat_p.is_finite() else (target.global_position if target else Vector3.INF)
	if not from.is_finite():
		return false
	cover_p = world.find_cover(self, from)
	return cover_p.is_finite()


## Something shot at us (hit or near miss): suppression builds, a hit triggers a sidestep.
func on_threat(from: Vector3, hit: bool) -> void:
	if dead:
		return
	threat_p = from
	suppression += 1.0 if hit else 0.4
	# shot at on the way in: fight back now rather than drive on into it
	if state == "travel" and armed() and (squad == null or squad.order == "attack"):
		_los_t = 0.0
		_set_state("engage", "under fire")
	if hit and state == "engage" and randf() < 0.6:
		var to := _flat(from - global_position).normalized()
		var side := to.cross(Vector3.UP) * (1.0 if randf() < 0.5 else -1.0)
		steer.go(global_position + side * 10.0, top_speed, 1.5)
		counters["evades"] += 1
		_set_state("evade", "hit")


static func _flat(v: Vector3) -> Vector3:
	return Vector3(v.x, 0.0, v.z)


func _dist(n: Node3D) -> float:
	return _flat(n.global_position - global_position).length()


# ---- body -----------------------------------------------------------------------------------
func _move(delta: float) -> void:
	var want := steer.desired(delta) if hull.systems["drive"] > 0.0 else Vector3.ZERO   # immobilised: no steering, no stuck ladder
	want = steer.avoid(want)
	var mob: float = (0.5 + 0.5 * condition()) * hull.systems["drive"]   # damage slows it; a dead drive stops it
	var acc: float = (3.0 if wheeled else WALKER_ACC.get(cls if kind == "mech" else "pa", 2.5)) * mob
	var face := fwd()
	var wl := want.length()
	if wheeled:
		# backing up: a recovery move, or the way on lies behind us (a three-point turn, not a
		# circle through the trees)
		var reverse := wl > 0.1 and ((face.dot(want / wl) < -0.3 and (steer.mode == "reverse" or steer.mode == "ram_back"))
			or face.dot(want / wl) < -0.35)
		var target_v := -wl if reverse else wl * clampf(face.dot(want / maxf(wl, 1e-3)) + 0.3, 0.15, 1.0)
		var want_yaw := heading
		if wl > 0.1:
			want_yaw = atan2(-want.x, -want.z) + (PI if reverse else 0.0)
		if reverse and steer.mode in ["reverse", "ram_back"] and steer.goal.is_finite():
			# backing out: wheel over so the nose swings toward where it's going (a three-point
			# turn), not straight back and into the same trunk again
			var tg := _flat(steer.goal - global_position)
			if tg.length() > 1.0:
				want_yaw = atan2(-tg.x, -tg.z)
		# the body does the rest: engine, grip, slope, steering geometry, collisions
		vbody.command(clampf(target_v, -4.0, top_speed * mob), want_yaw, wl > 0.1 and hull.systems["drive"] > 0.0)
		heading = vbody.heading()
		speed = vbody.forward_speed()
		world.after_move(self, delta)
		var gy0: float = world.ground.call(global_position.x, global_position.z)
		if vbody.global_position.y < gy0 - 2.0:              # through the ground (a spawn in a body): put it back on top
			vbody.place(Vector3(vbody.global_position.x, gy0 + 0.5, vbody.global_position.z), heading)
			counters["ground_fix"] = counters.get("ground_fix", 0) + 1
		return
	else:
		var turn: float = deg_to_rad(WALKER_TURN.get(cls if kind == "mech" else "pa", 60.0))
		var aim_yaw := heading
		if state in ["engage", "evade", "hold"] and target:
			var tt := _flat(target.global_position - global_position)
			aim_yaw = atan2(-tt.x, -tt.z)                 # walkers face the fight and step sideways
		elif wl > 0.1:
			aim_yaw = atan2(-want.x, -want.z)
		if steer.mode in ["reverse", "ram_back"]:
			aim_yaw = heading
		heading += clampf(wrapf(aim_yaw - heading, -PI, PI), -turn * delta, turn * delta)
		face = fwd()
		var side := face.cross(Vector3.UP)
		var fv := want.dot(face)
		var sv := want.dot(side)
		speed = move_toward(speed, clampf(fv, -top_speed * 0.5, top_speed * mob), acc * delta * 2.0)
		lateral = move_toward(lateral, clampf(sv, -top_speed * 0.45, top_speed * 0.45) * mob, acc * delta * 2.0)
		velocity.x = face.x * speed + side.x * lateral
		velocity.z = face.z * speed + side.z * lateral
	if is_on_floor():
		velocity.y = -0.5
	else:
		velocity.y -= GRAVITY * delta
	rotation.y = heading
	move_and_slide()
	world.after_move(self, delta)
	# blocked head-on: the body's real speed falls, so the next tick doesn't build on a fiction
	var real := get_real_velocity()
	var along := Vector2(real.x, real.z).dot(Vector2(face.x, face.z))
	if absf(along) < absf(speed) * 0.5:
		speed = lerpf(speed, along, 0.5)
	# never under the ground (a spawn inside another body, a physics tunnel): put it back on top
	var gy: float = world.ground.call(global_position.x, global_position.z)
	if global_position.y < gy - 2.0:
		global_position.y = gy + 0.5
		velocity.y = 0.0
		counters["ground_fix"] = counters.get("ground_fix", 0) + 1


# ---- weapons --------------------------------------------------------------------------------
func _shoot_tick(_delta: float) -> void:
	_settle = _settle + _delta if speed_now() < 0.8 else maxf(_settle - _delta * 3.0, 0.0)
	_gap = maxf(_gap - _delta, 0.0)
	if target != _aim_target:
		_aim_target = target
		_track_t = 0.0
		_settle = minf(_settle, 0.3)                     # a new target: lay on afresh
		_gap = maxf(_gap, ACQUIRE_S)
	if target == null or not _los_ok or state in ["retreat", "cover"]:
		_track_t = maxf(_track_t - _delta * 2.0, 0.0)
		return
	_track_t += _delta
	if _gap > 0.0:
		return
	var d := _dist(target)
	# fire discipline: each gun holds fire past FIRE_BAND x its own band (rounds wasted, and the
	# squad runs dry before it gets there); an immobilised unit fires at whatever it can
	var discipline: bool = hull.systems["drive"] > 0.0
	var to := _flat(target.global_position - global_position).normalized()
	var arc := 1.0 if wheeled else 0.75                  # pintle / turret mounts vs torso arc
	if fwd().dot(to) < cos(arc * PI * 0.5) and not wheeled:
		return
	for i in weapons.size():
		var w: Dictionary = weapons[i]
		var a: PveAmmo = w["ammo"]
		var s: Dictionary = w["spec"]
		if w["cool"] > 0.0 or not a.ready() or d > float(s["range_m"]) or d < float(s.get("min_range_m", 0.0)):
			continue
		if discipline and d > _band_for(float(s["range_m"])) * FIRE_BAND:
			continue
		if _last_weapon != i:
			if _last_weapon >= 0 and (weapons[_last_weapon]["ammo"] as PveAmmo).state() == PveAmmo.DRY:
				counters["switches"] += 1
				events.append({"t": snappedf(t, 0.01), "switch": "%s -> %s" % [weapons[_last_weapon]["id"], w["id"]]})
			_last_weapon = i
		# a turret or weapon station has to come round onto the target first (motion's rate-limited lay)
		if motion and not motion.laid(str(w["id"]), i, world.aim_point(target, _vis_frac)):
			counters["lay_wait"] = counters.get("lay_wait", 0) + 1
			continue
		var n := a.take(a.per_shot())
		if n <= 0:
			continue
		var cycle := 60.0 / maxf(float(s["rpm"]), 1.0) * maxf(n, 1)
		w["cool"] = cycle
		var auto := float(s["rpm"]) > 120.0
		if not auto:
			w["cool"] = cycle * 1.15                     # single shots: a moment to re-lay
		if _burst_left <= 0.0:
			# a new burst: how long it runs, and this burst's lead misjudge on a crossing target
			_burst_left = randf_range(BURST_S[0], BURST_S[1]) if auto else 0.01
			var lat: float = world.target_lateral_speed(self, target)
			_lead_bias = lat * LEAD_ERR * (0.35 + exp(-_track_t / TRACK_S)) * randfn(0.0, 1.0)
		_burst_left -= cycle
		if _burst_left <= 0.0 and auto:
			_gap = randf_range(BURST_GAP[0], BURST_GAP[1])
		var aim: Vector3 = world.aim_point(target, _vis_frac)
		var side_v := _flat(aim - global_position).normalized().cross(Vector3.UP)
		aim += side_v * _lead_bias * d
		var muzzle := global_position + Vector3(0, height * 0.7, 0)
		var mz: Variant = motion.muzzle_for(str(w["id"]), i) if motion else null
		if mz is Vector3:
			muzzle = mz                                 # the round leaves the gun's own muzzle
			muzzle_lead = 0.4
		else:
			muzzle_lead = -1.0
		if world.friendly_in_line(self, muzzle, aim):
			a.mag += n                                  # held fire: a friendly is in the way
			a.fired -= n
			w["cool"] = 0.4
			strafe_sign = -strafe_sign                  # and step out of their line
			counters["held_fire"] = counters.get("held_fire", 0) + 1
			break
		var base: float = AIM_BASE.get(kind, 0.0045)
		var err: float = float(s.get("spread_mrad", 1.0)) * 0.001 + base * (1.0 + SETTLE_K * exp(-_settle / SETTLE_S)) \
			+ speed_now() * MOVE_ERR
		var sup := 1.0 + SUPPRESS_K * minf(suppression, SUPPRESS_CAP)
		err *= sup
		aim += side_v * _lead_bias * d * (sup - 1.0)     # suppressed: the lead goes worse too
		counters["aim_err_mrad"] = counters.get("aim_err_mrad", 0.0) + err * 1000.0 * n
		for k in n:
			world.fire(self, s, muzzle, aim, err)
		if motion:
			motion.fired(str(w["id"]), i)
		counters["shots"] += n
		last_fired_t = t                                # for sensors (muzzle flash and noise: PveSignature.FIRE_S)
		break                                           # one weapon a tick: the best ready one


## A round or splash reached us (destruction's machine rule, whole hull). `dir`: the round's travel
## direction (else from the shooter), so a vehicle takes it on the face it strikes.
func take_hit(spec: Dictionary, kj: float, direct: bool, by: Node, dir := Vector3.ZERO) -> Dictionary:
	if dead:
		return {}
	var face := ""
	if hull.profile == "vehicle":
		var d := dir
		if d == Vector3.ZERO and by is Node3D and (by as Node3D).is_inside_tree() and is_inside_tree():
			d = global_position + Vector3(0, height * 0.5, 0) - (by as Node3D).global_position
		if d != Vector3.ZERO:
			face = PveHull.face_of(global_basis if is_inside_tree() else basis, d.normalized(), bool(spec.get("top_attack", false)))
	var r := hull.hit(spec, kj, direct, face)
	counters["hits_taken"] += 1
	counters["kj_taken"] += kj
	if r["crit"] != "":
		counters["crits"] = counters.get("crits", 0) + 1
		events.append({"t": snappedf(t, 0.01), "crit": r["crit"], "left": snappedf(hull.systems.get(r["crit"], 1.0), 0.01)})
		if r["crit"] == "weapons" and hull.systems["weapons"] <= 0.0:
			_wreck_a_gun()
	# a vehicle that can neither move nor shoot is finished: the crew bails out (mission kill)
	if r["out"] == "" and hull.profile == "vehicle" and hull.systems["drive"] <= 0.0 and not weapons.is_empty() 			and weapons.all(func(w): return w.get("wrecked", false) or (w["ammo"] as PveAmmo).state() == PveAmmo.DRY):
		hull.out = "mission kill"
		r["out"] = hull.out
	if r["out"] != "":
		dead_reason = r["out"]
		_die(by)
	return r


## A weapons crit at 0: one working gun is wrecked; the rest still fire.
func _wreck_a_gun() -> void:
	var live := weapons.filter(func(w): return (w["ammo"] as PveAmmo).state() != PveAmmo.DRY)
	if not live.is_empty():
		var w: Dictionary = live[randi() % live.size()]
		w["wrecked"] = true
		(w["ammo"] as PveAmmo).mag = 0
		(w["ammo"] as PveAmmo).reserve = 0
		(w["ammo"] as PveAmmo).reload_left = 0.0
	hull.systems["weapons"] = 0.5


func _die(by: Node) -> void:
	dead = true
	killed_by = str(by.name) if by else "?"
	steer.free_agent()
	velocity = Vector3.ZERO
	collision_layer = 8                                # a wreck: rubble layer, still solid
	collision_mask = 0
	if vbody:
		vbody.command(0.0, heading, false)             # brakes on; the wreck stays a physical body
		vbody.collision_layer = 8
		collision_layer = 0
	_set_state("dead", "killed by " + killed_by)
	if motion:
		motion.on_died(by)
	if _vis:
		if motion == null or not motion.handles_death():
			_vis.rotation.z = randf_range(-0.25, 0.25)
			_vis.position.y -= 0.3
		for mi in _vis.find_children("*", "MeshInstance3D", true, false):
			var m := StandardMaterial3D.new()
			m.albedo_color = Color(0.09, 0.08, 0.07)
			m.roughness = 1.0
			(mi as MeshInstance3D).material_overlay = m
	died.emit(self, by)


## The record to write back to the sim.
func result() -> Dictionary:
	return {"uid": uid, "alive": not dead, "condition": snappedf(condition(), 0.001),
		"ammo": snappedf(ammo_fraction(), 0.001), "pos": global_position, "state": state,
		"killed_by": killed_by, "weapons": weapons.map(func(w): return (w["ammo"] as PveAmmo).to_dict()),
		"events": events.duplicate(), "counters": counters.duplicate(), "steer": steer.stats.duplicate(),
		"systems": hull.systems.duplicate(), "dead_reason": dead_reason}
