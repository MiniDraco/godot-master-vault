extends Node
## Machine sounds for SfxHooks (slice_sfx.gd): vehicle engines and running gear, mech servos and
## hydraulics, the pilot's footsteps, and what surface a foot lands on. Duck-typed reads only.
##
## - Vehicles: the player's truck and PvE vehicles (PveUnit.vbody). Each near one gets an engine
##   idle + load loop pair (truck or heavy V12) crossfaded by throttle and pitched by speed, plus
##   tyres or tracks pitched and levelled by speed. Only the nearest MAX_VEHICLE_VOICES within
##   VEHICLE_RANGE_M have voices; a destroyed one gets a blast and a burning-wreck loop.
## - Mechs (controls Walker/Mech): torso twist -> servo_heavy_loop by slew rate; jump boost ->
##   hydraulic_push; heat shutdown -> hydraulic_hiss (+ cockpit error tone if it's yours); boarding
##   and exiting -> hydraulic hiss + servo.
## - Pilot on foot: a foot_human_<surface> step every stride while on the floor.
## - surface_at(pos): footfall surface from the collider under the foot (building material,
##   rubble, ground). SfxBank.play_footfall uses it when immersion passes its default "dirt".

const VEHICLE_RANGE_M := 240.0
const MAX_VEHICLE_VOICES := 6
const TRUCK_TOP_MS := 25.0
const WRECK_FIRE_S := 40.0

var hooks: Node
var bank: SfxBank
var stats := {"vehicle_voices_max": 0, "steps": 0, "servo_starts": 0, "wrecks": 0}
var _voices := {}            # vehicle node -> {idle, load, gear}
var _mechs := {}             # mech -> {yaw, servo, quiet, boost, shutdown, busy}
var _step_d := 0.0
var _fires: Array = []       # [player, t_left]
var _died_hooked := {}


func setup(h: Node) -> void:
	hooks = h
	bank = h.bank
	bank.surface_resolver = surface_at


func tick(delta: float) -> void:
	_vehicles()
	_mech_systems(delta)
	_pilot_steps(delta)
	for f in _fires.duplicate():
		f[1] -= delta
		if f[1] <= 0.0 or not is_instance_valid(f[0]):
			bank.stop_loop(f[0], 3.0)
			_fires.erase(f)


# ---- vehicles -------------------------------------------------------------------------------------
func _vehicles() -> void:
	var lp = bank.listener_pos()
	if lp == null:
		return
	var cands: Array = []        # [dist, node, info]
	var main: Node = hooks.main
	var tr = main.get("truck")
	if tr != null and is_instance_valid(tr) and tr.has_method("speed"):
		cands.append([(lp as Vector3).distance_to(tr.global_position), tr, {"truck": true}])
	var b = main.get("pve")
	if b != null and is_instance_valid(b) and b.get("world") != null:
		for u in b.world.units:
			if not is_instance_valid(u) or u.get("vbody") == null:
				continue
			if not _died_hooked.has(u) and u.has_signal("died"):
				_died_hooked[u] = true
				u.died.connect(_on_unit_died)
			if u.dead:
				continue
			cands.append([(lp as Vector3).distance_to(u.global_position), u, {"truck": false}])
	cands.sort_custom(func(a, c): return a[0] < c[0])
	var keep := {}
	for c in cands:
		if c[0] > VEHICLE_RANGE_M or keep.size() >= MAX_VEHICLE_VOICES:
			break
		keep[c[1]] = c[2]
	for v in _voices.keys():
		if not keep.has(v) or not is_instance_valid(v):
			_drop_voice(v)
	for v in keep:
		if not _voices.has(v):
			_voices[v] = _make_voice(v, keep[v]["truck"])
		_drive_voice(v, _voices[v])
	stats["vehicle_voices_max"] = maxi(stats["vehicle_voices_max"], _voices.size())


func _make_voice(v: Node, truck: bool) -> Dictionary:
	var tracked: bool = not truck and v.vbody.tracked
	var eng := "engine_heavy" if tracked or (not truck and float(v.get("mass_t")) > 25.0) else "engine_truck"
	var p: Vector3 = v.global_position
	return {"idle": bank.start_loop(eng + "_idle_loop", p, -60.0, v),
		"load": bank.start_loop(eng + "_load_loop", p, -60.0, v),
		"gear": bank.start_loop("tracks_loop" if tracked else "tyres_loop", p, -60.0, v),
		"truck": truck}


func _drive_voice(v: Node, vo: Dictionary) -> void:
	var s := 0.0
	var thr := 0.0
	if vo["truck"]:
		s = absf(v.speed()) / TRUCK_TOP_MS
		thr = float(v.get("_thr_s"))
	else:
		var top := maxf(float(v.get("top_speed")), 1.0)
		s = absf(v.vbody.forward_speed()) / top
		thr = clampf(absf(float(v.vbody.cmd_v)) / top, 0.0, 1.0) if v.vbody.cmd_on else 0.0
		thr = maxf(thr, clampf(s * 0.7, 0.0, 1.0))
	s = clampf(s, 0.0, 1.3)
	var pitch := 0.85 + 0.5 * s + 0.08 * thr
	for k in ["idle", "load"]:
		if is_instance_valid(vo[k]):
			vo[k].pitch_scale = pitch
	bank.set_loop_db(vo["idle"], linear_to_db(lerpf(1.0, 0.3, thr)))
	bank.set_loop_db(vo["load"], linear_to_db(maxf(thr, 0.03)))
	if is_instance_valid(vo["gear"]):
		vo["gear"].pitch_scale = 0.55 + 0.9 * s
		bank.set_loop_db(vo["gear"], linear_to_db(clampf(s * 1.6, 0.001, 1.0)))


func _drop_voice(v) -> void:
	var vo: Dictionary = _voices.get(v, {})
	for k in ["idle", "load", "gear"]:
		bank.stop_loop(vo.get(k), 0.4)
	_voices.erase(v)


func _on_unit_died(u: Node, _by: Node) -> void:
	if not is_instance_valid(u):
		return
	var at: Vector3 = u.global_position
	if u.get("vbody") != null or str(u.get("kind")) in ["mech", "vehicle"]:
		stats["wrecks"] += 1
		hooks._play("explosion_large", at + Vector3(0, 1.0, 0))
		var f := bank.start_loop("fire_loop", at, -3.0)
		if f:
			_fires.append([f, WRECK_FIRE_S])
	elif str(u.get("kind")) == "infantry":
		hooks._play("infantry_bodyfall", at)


# ---- mechs ----------------------------------------------------------------------------------------
func _mech_systems(delta: float) -> void:
	var ms: Array = hooks.main.get("machines") if hooks.main.get("machines") != null else []
	for m in ms:
		if not is_instance_valid(m) or not ("torso_yaw" in m):
			continue
		var st: Dictionary = _mechs.get(m, {})
		if st.is_empty():
			st = {"yaw": float(m.torso_yaw), "servo": null, "quiet": 0.0, "boost": 0.0, "shutdown": 0.0, "busy": ""}
			_mechs[m] = st
		var rate := absf(angle_difference(deg_to_rad(st["yaw"]), deg_to_rad(float(m.torso_yaw)))) / maxf(delta, 1e-4)
		rate = rad_to_deg(rate)
		st["yaw"] = float(m.torso_yaw)
		var torso: Vector3 = m.global_position + Vector3(0, 3.0, 0)
		if rate > 8.0:
			st["quiet"] = 0.0
			if not is_instance_valid(st["servo"]):
				st["servo"] = bank.start_loop("servo_heavy_loop", torso, -60.0, m)
				stats["servo_starts"] += 1
			if is_instance_valid(st["servo"]):
				st["servo"].pitch_scale = clampf(0.85 + rate / 220.0, 0.85, 1.35)
				bank.set_loop_db(st["servo"], linear_to_db(clampf(rate / 60.0, 0.15, 1.0)))
		elif is_instance_valid(st["servo"]):
			st["quiet"] += delta
			if st["quiet"] > 0.25:
				bank.stop_loop(st["servo"], 0.25)
				st["servo"] = null
		var boost := float(m.get("boost")) if m.get("boost") != null else 0.0
		if boost > 0.0 and st["boost"] <= 0.0:
			hooks._play("hydraulic_push", m.global_position + Vector3(0, 1.5, 0), 2.0, 0.85)
		st["boost"] = boost
		var sd := float(m.get("shutdown")) if m.get("shutdown") != null else 0.0
		if sd > 0.0 and st["shutdown"] <= 0.0:
			hooks._play("hydraulic_hiss", torso, 0.0, 0.8)
			if m == hooks.main.get("active"):
				hooks._play("ui_error", torso)
		st["shutdown"] = sd
		var busy := str(m.get("busy")) if m.get("busy") != null else ""
		if busy != st["busy"] and busy in ["board", "exit"]:
			hooks._play("hydraulic_hiss", torso, -3.0)
			hooks._play("servo_small_move", torso, -4.0)
		st["busy"] = busy
	for m in _mechs.keys():
		if not is_instance_valid(m):
			_mechs.erase(m)


# ---- the pilot on foot ----------------------------------------------------------------------------
func _pilot_steps(delta: float) -> void:
	var main: Node = hooks.main
	var p = main.get("pilot")
	if p == null or not is_instance_valid(p) or main.get("active") != p or not p.is_on_floor():
		_step_d = 0.0
		return
	var v: Vector3 = p.velocity
	var hs := Vector2(v.x, v.z).length()
	if hs < 0.6:
		_step_d = 0.0
		return
	_step_d += hs * delta
	var stride := 0.7 + 0.12 * clampf(hs / 6.0, 0.0, 1.0)
	if _step_d < stride:
		return
	_step_d -= stride
	stats["steps"] += 1
	var feet: Vector3 = p.global_position
	var crouch := float(p.get("_crouch")) if p.get("_crouch") != null else 0.0
	var surf := surface_at(feet, "dirt", true)
	hooks._play("foot_human_" + surf, feet, -5.0 * crouch + linear_to_db(clampf(hs / 4.0, 0.5, 1.2)))


## Footfall surface under pos: "dirt" | "rock" | "concrete" | "metal" (| "grass" for people).
func surface_at(pos: Vector3, fallback := "dirt", human := false) -> String:
	var q := PhysicsRayQueryParameters3D.create(pos + Vector3.UP * 1.5, pos + Vector3.DOWN * 2.5, 1 | 8)
	var r := hooks.get_viewport().get_world_3d().direct_space_state.intersect_ray(q)
	if r.is_empty():
		return fallback
	var body: Object = r["collider"]
	if body is CollisionObject3D and ((body as CollisionObject3D).collision_layer & 8) != 0 and not body.has_meta("building"):
		return "rock"                                         # settled rubble and wrecks
	var mat: String = preload("sfx_combat.gd").material_of(r)
	match mat:
		"metal", "armour":
			return "metal"
		"concrete", "wood":
			return "concrete"
		"rock":
			return "rock"
		"grass":
			return "grass" if human else "dirt"
	return fallback
