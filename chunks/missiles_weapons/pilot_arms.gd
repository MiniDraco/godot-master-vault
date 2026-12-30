class_name PilotArms
extends Node3D
## The pilot's weapons on foot (child "Arms" of the pilot, game/modules/controls/pilot.gd):
## slots, swapping, aim-down-sights, firing through the same round paths as the mech (PvE units,
## destruction's buildings), magazines and reloads (InfantryWeapon), grenades and rockets in
## flight (InfantryProjectile), the cutting torch, binoculars, the medkit, and the looks:
## - first person: a viewmodel (weapon + sleeves + gloves) on the camera;
## - third person: the weapon held on the HumanBody, both arms laid onto its grips (two-bone IK on
##   the body's rigid arm segments), the launcher slung on the back when not in hand.
##
## Inputs (agreed with controls/): mouse+keyboard LMB (primary) = fire, RMB (secondary) = aim
## (Controls.state: hold/toggle); pad RT (secondary) = fire, LT (primary) = aim (the controls
## session's pad convention, as truck.gd's RT throttle; the aim toggle is kept here on the pad).
## aux_up (R) = reload, weapon_input() = 1-4 / wheel / Tab / N to swap, Q = fire mode,
## util (G) = quick grenade, aux_down (F) = medkit, center (C / R3) = binoculars.
## `bot` overrides any of them (tests): "primary" = fire, "secondary" = aim, "<action>_pressed".

signal fired(slot: String, spec: Dictionary, from: Vector3, to: Vector3)
signal hit_unit(unit: Node, spec: Dictionary)
signal reload_started(slot: String)
signal swapped(slot: String)

const SLOTS := ["long", "side", "heavy", "throw", "tool"]
const KEY_SLOTS := ["long", "side", "heavy", "throw"]          # keys 1-4; the torch by wheel / Tab
const SWAP_S := 0.55
const SHOULDER := Vector3(0.17, 1.42, 0.0)                     # right shoulder pocket, pilot frame (stand)
const FP_HIP := Vector3(0.15, -0.17, -0.30)                     # grip in camera space, hip
const FP_ADS_Z := -0.28
const MOVE_SPREAD := 2.5                                        # mrad added per m/s of speed
const THROW_V := 16.0
const MASK := 1 | 2 | 4 | 8 | 32                                # world, building, mech, rubble, PvE units

var main: Node
var pilot: CharacterBody3D
var gear: PilotGear
var cam: CamRig
var weapons := {}                 # slot -> InfantryWeapon (or missing)
var current := "long"
var swap_left := 0.0
var _swap_to := ""
var ads := 0.0
var binocs := false
var binoc_range := -1.0
var medkit_left := 0.0
var bot := {}                     # action -> bool (held), "<action>_pressed" -> bool, "select" -> slot
var events: Array = []
var counters := {"shots": 0, "hits_units": 0, "hits_buildings": 0, "hits_targets": 0, "grenades": 0, "rockets": 0,
	"reloads": 0, "dry": 0, "swaps": 0, "torch_ticks": 0, "heals": 0, "loots": 0}
var last_aim := Vector3.ZERO
var last_shot := {}
var t := 0.0

var _view: Node3D                 # first-person viewmodel root (on the camera)
var _view_w: Node3D
var _view_arms: Array = []        # [sleeve_R, glove_R, sleeve_L, glove_L]
var _world_w: Node3D              # third-person weapon (pilot child, FP_HIDDEN)
var _world_id := ""
var _view_id := ""
var _sling: Node3D                # the launcher on the back
var _flash: MeshInstance3D
var _flash_t := 0.0
var _kick := 0.0                  # viewmodel recoil (m back)
var _held_prev := false
var _arm := {}                    # IK data per side
var _torch_t := 0.0
var _rng := RandomNumberGenerator.new()
var _pad_aim := false


func _init() -> void:
	name = "Arms"
	process_physics_priority = 50          # after main.gd ticked the pilot and the camera
	process_priority = 50                  # after HumanBody posed the walk: we set the arms


func setup(host: Node, g: PilotGear, loadout: Dictionary) -> void:
	main = host
	pilot = main.pilot
	cam = main.cam
	gear = g
	for s in loadout:
		var w := InfantryWeapon.make(str(loadout[s]), gear)
		if w:
			weapons[s] = w
			if s == "throw":                                 # the grenade in hand is one of the carried ones
				w.mag = float(gear.take_ammo(w.cal, 1))
	gear.weapons_kg = _weapons_kg()
	current = "long" if weapons.has("long") else str(weapons.keys()[0])
	_rng.seed = 7


func _weapons_kg() -> float:
	var kg := 0.0
	for s in weapons:
		if s != "throw":
			kg += float((weapons[s] as InfantryWeapon).spec["mass_kg"])
	return kg


func weapon() -> InfantryWeapon:
	return weapons.get(current)


# ---- input --------------------------------------------------------------------------------------
func _held(a: String) -> bool:
	if bot.has(a):
		return bool(bot[a])
	var pad := Controls.device == "pad"
	if a == "primary":                                          # fire
		return Controls.held("secondary" if pad else "primary")
	if a == "secondary":                                        # aim
		if not pad:
			return Controls.state("secondary")
		if Controls.settings["aim_mode"] == "toggle":
			if Controls.pressed("primary"):
				_pad_aim = not _pad_aim
			return _pad_aim
		return Controls.held("primary")
	return Controls.held(a)


func _pressed(a: String) -> bool:
	if bot.has(a + "_pressed"):
		var v := bool(bot[a + "_pressed"])
		bot.erase(a + "_pressed")                            # one tick
		return v
	return Controls.pressed(a) if bot.is_empty() else false


func active() -> bool:
	return main != null and main.active == pilot and pilot.visible


## Down, dead or stunned (PilotHealth.can_act): no firing, aiming, reloading or swapping.
func can_act() -> bool:
	var h := _health()
	return h == null or not h.has_method("can_act") or h.can_act()


# ---- per tick ---------------------------------------------------------------------------------
func _physics_process(delta: float) -> void:
	if main == null:
		return
	t += delta
	var on := active()
	_visuals_on(on)
	if not on:
		ads = 0.0
		binocs = false
		return
	var menu = main.get("hud")
	if menu != null and menu.get("menu_open"):
		return
	if not can_act():
		ads = 0.0
		binocs = false
		medkit_left = 0.0
		_held_prev = true                                         # no shot on the tick they get back up
		return
	_select()
	var w := weapon()
	if swap_left > 0.0:
		swap_left -= delta
		if swap_left <= SWAP_S * 0.5 and _swap_to != "":
			current = _swap_to
			_swap_to = ""
			swapped.emit(current)
	# binoculars (B): a look through, no weapon
	if _pressed("center") and gear.has("binoculars"):
		binocs = not binocs
	# medkit (F)
	if medkit_left > 0.0:
		medkit_left -= delta
		if medkit_left <= 0.0:
			_heal()
	elif _pressed("aux_down") and gear.has("medkit") and gear.medkit_uses > 0:
		medkit_left = float(gear.utility("medkit")["apply_s"])
		events.append({"t": snappedf(t, 0.01), "what": "medkit_start"})
	var busy := swap_left > 0.0 or medkit_left > 0.0 or binocs
	# reload (R)
	if w and _pressed("aux_up") and not busy and w.start_reload():
		_on_reload(w)
	var aim := _held("secondary") and not busy and not _sprinting()
	var ads_s := float(w.spec["ads_s"]) if w else 0.25
	ads = move_toward(ads, 1.0 if aim else 0.0, delta / maxf(ads_s, 0.05))
	# quick grenade (G) from any slot
	if _pressed("util") and not busy and weapons.has("throw") and current != "throw":
		var g: InfantryWeapon = weapons["throw"]
		if g.can_fire():
			_throw(g)
	# trigger
	var held := _held("primary")
	var pulled := held and not _held_prev
	_held_prev = held
	if w and not busy and not _sprinting():
		var want := held if w.auto() else pulled
		if want:
			if w.can_fire():
				_fire(w)
			elif pulled and w.reload_left <= 0.0 and w.mag < w.per_shot():
				counters["dry"] += 1
				_sound("weapon_dry_click", pilot.global_position, -6.0)
				if w.start_reload():
					_on_reload(w)
	for s in weapons:
		var ws: InfantryWeapon = weapons[s]
		if s == current or s == "throw":                       # the next grenade comes out of the pouch in any slot
			var r0 := ws.reload_left
			ws.tick(delta)
			if r0 > 0.9 and ws.reload_left <= 0.9:
				_sound("weapon_reload_done", pilot.global_position, -4.0)
		else:
			ws.cool = maxf(ws.cool - delta, 0.0)
	_flash_t -= delta
	if _flash:
		_flash.visible = _flash_t > 0.0
	_kick = move_toward(_kick, 0.0, delta * 0.6)
	_fov()


func _sprinting() -> bool:
	return Controls.state("sprint") and Vector2(pilot.velocity.x, pilot.velocity.z).length() > 4.0 and bot.is_empty()


func _select() -> void:
	var to := ""
	if bot.has("select"):
		to = str(bot["select"])
		bot.erase("select")
	else:
		var wi := Controls.weapon_input()
		if int(wi["group"]) >= 0:
			to = KEY_SLOTS[int(wi["group"])]
		elif int(wi["step"]) != 0:
			var have := SLOTS.filter(func(s): return weapons.has(s))
			var i := have.find(current)
			to = have[posmod(i + int(wi["step"]), have.size())]
		if wi["L"] and weapon():                               # Q: fire mode
			weapon().next_mode()
	if to != "" and to != current and weapons.has(to):
		select(to)


func select(slot: String) -> void:
	if not weapons.has(slot):
		return
	var w := weapon()
	if w:
		w.cancel_reload()
	_swap_to = slot
	swap_left = SWAP_S
	ads = 0.0
	counters["swaps"] += 1
	events.append({"t": snappedf(t, 0.01), "what": "swap", "to": slot})


func _on_reload(w: InfantryWeapon) -> void:
	counters["reloads"] += 1
	reload_started.emit(current)
	events.append({"t": snappedf(t, 0.01), "what": "reload", "slot": current, "mag": w.mag})
	_sound("weapon_reload_start", pilot.global_position, -4.0)


# ---- aim and fire -----------------------------------------------------------------------------
## The point under the screen centre (the camera's own ray), as the mech's aim does.
func aim_point() -> Vector3:
	var c := cam.cam
	var from := c.global_position
	var dir := -c.global_basis.z
	var q := PhysicsRayQueryParameters3D.create(from, from + dir * 1500.0, MASK)
	q.exclude = [pilot.get_rid()]
	var r := get_world_3d().direct_space_state.intersect_ray(q)
	last_aim = from + dir * 1500.0 if r.is_empty() else r["position"]
	return last_aim


func muzzle_point() -> Vector3:
	var w := weapon()
	if w == null:
		return pilot.global_position + Vector3(0, 1.4, 0)
	var host := _view_w if (cam.mode == "fp" and _view_w and _view_w.is_inside_tree()) else _world_w
	if host == null or not host.is_inside_tree():
		return cam.cam.global_position - cam.cam.global_basis.z * 0.5
	return host.global_transform * InfantryModel.point(w.spec, "muzzle")


func spread_mrad(w: InfantryWeapon) -> float:
	var v := Vector2(pilot.velocity.x, pilot.velocity.z).length()
	var base := float(w.spec["spread_mrad"])
	var hip := base * 4.0 + 4.0                                     # unaimed: point-shooting, not the sights
	return lerpf(hip, base, ads) + v * MOVE_SPREAD * (1.0 - 0.5 * ads) * (0.0 if bot.has("no_move_spread") else 1.0)


func _fire(w: InfantryWeapon) -> void:
	var spec := InfantryDB.round_spec(w.spec)
	var aim := aim_point()
	var from := muzzle_point()
	# a muzzle inside a wall: fire from the eye instead, so a shot can't start past the wall
	var eye: Vector3 = pilot.eye.global_position
	var q0 := PhysicsRayQueryParameters3D.create(eye, from, MASK)
	q0.exclude = [pilot.get_rid()]
	if not get_world_3d().direct_space_state.intersect_ray(q0).is_empty():
		from = eye
	match str(w.spec["slot"]):
		"throw":
			_throw(w)
			return
		"tool":
			_torch(w, spec)
			return
	if not w.fire():
		return
	counters["shots"] += 1
	var dir := (aim - from).normalized()
	var sp := spread_mrad(w) * 0.001
	var side := dir.cross(Vector3.UP).normalized()
	var up := side.cross(dir).normalized()
	dir = (dir + side * _rng.randfn(0.0, sp * 0.5) + up * _rng.randfn(0.0, sp * 0.5)).normalized()
	if bool(w.spec.get("projectile", false)):
		counters["rockets"] += 1
		var p := InfantryProjectile.new()
		p.setup(self, spec, from + dir * 0.3, dir * float(w.spec["muzzle_velocity_ms"]), "rocket")
		main.add_child(p)
		_sound("rocket_launch", from, -2.0)
		fired.emit(current, spec, from, from + dir * 300.0)
		last_shot = {"slot": current, "from": from, "dir": dir, "t": t}
	else:
		var to := resolve(spec, from, dir)
		fired.emit(current, spec, from, to)
		last_shot = {"slot": current, "from": from, "to": to, "dir": dir, "t": t}
		_sound("rifle_shot", from)                              # the bank swaps in rifle_shot_far by distance
	# recoil: the muzzle climbs (the view goes with it), the viewmodel kicks back
	var r := float(w.spec["recoil_deg"]) * (1.0 - 0.35 * ads) * (0.4 if gear and Controls.state("crouch") else 1.0)
	if bot.is_empty() or bot.get("recoil", false):
		Controls.add_look(Vector2(_rng.randf_range(-0.35, 0.35) * r, r))
	_kick = clampf(_kick + 0.012 + r * 0.01, 0.0, 0.06)
	cam.add_trauma(clampf(r * 0.03, 0.0, 0.15))
	_flash_t = 0.05
	events.append({"t": snappedf(t, 0.01), "what": "shot", "slot": current, "mag": w.mag})


## One round: whatever it meets first takes it, through the same paths as the mech's rounds:
## PvE units (PveWorld.player_shot: hull, crits, near misses, tracer), destruction's buildings
## (DestructionWorld._shoot), and the range targets (meta "infantry_target"). Returns the end point.
func resolve(spec: Dictionary, from: Vector3, dir: Vector3) -> Vector3:
	var reach := float(spec["range_m"]) * 1.3
	var q := PhysicsRayQueryParameters3D.create(from, from + dir * reach, MASK)
	q.exclude = [pilot.get_rid()]
	var r := get_world_3d().direct_space_state.intersect_ray(q)
	var end: Vector3 = from + dir * reach if r.is_empty() else r["position"]
	var obj: Object = null if r.is_empty() else r["collider"]
	var world = _pve_world()
	if world:
		world.player_shot(from - dir * 0.5, end, spec)            # it steps 0.5 m out itself
		var hu := PveUnit.of_collider(obj)                      # a unit, or a PvE vehicle's own body
		if hu:
			counters["hits_units"] += 1
			hit_unit.emit(hu, spec)
	else:
		_tracer(from, end)
	if obj is Node:
		var n := obj as Node
		if n.has_meta("building") or n.has_meta("town_proxy") or n.has_meta("mech"):
			if main.get("destruction"):
				main.destruction._shoot(spec, from, dir, float(spec["damage_kJ"]), 0, pilot)
				counters["hits_buildings"] += 1
			_sound("round_hit_concrete", end, -8.0)
		elif n.has_meta("infantry_target"):
			counters["hits_targets"] += 1
			var tg = n.get_meta("infantry_target")
			if tg is Object and (tg as Object).has_method("on_hit"):
				tg.on_hit(end, spec)
		elif PveUnit.of_collider(obj) == null:
			_sound("round_hit_dirt", end, -10.0)
	return end


func _pve_world():
	var pve = main.get("pve")
	if pve != null and is_instance_valid(pve) and pve.get("world") != null:
		return pve.world
	return null


func _throw(g: InfantryWeapon) -> void:
	if not g.fire():
		return
	counters["grenades"] += 1
	var spec := InfantryDB.round_spec(g.spec)
	var c := cam.cam
	var dir := (-c.global_basis.z + Vector3(0, 0.25, 0)).normalized()
	var from: Vector3 = pilot.eye.global_position + dir * 0.4 + c.global_basis.x * 0.15
	var p := InfantryProjectile.new()
	p.setup(self, spec, from, dir * THROW_V + pilot.velocity, "grenade")
	p.fuse = float(g.spec.get("fuse_s", 4.0))
	main.add_child(p)
	g.start_reload()                                            # the next one comes out of the pouch
	events.append({"t": snappedf(t, 0.01), "what": "throw"})


func _torch(w: InfantryWeapon, spec: Dictionary) -> void:
	if not w.fire():
		return
	counters["torch_ticks"] += 1
	var c := cam.cam
	var from: Vector3 = pilot.eye.global_position
	var dir := -c.global_basis.z
	var q := PhysicsRayQueryParameters3D.create(from, from + dir * float(spec["range_m"]) + dir * 0.4, MASK)
	q.exclude = [pilot.get_rid()]
	var r := get_world_3d().direct_space_state.intersect_ray(q)
	_flash_t = 0.3
	if r.is_empty():
		return
	var obj: Object = r["collider"]
	var tu := PveUnit.of_collider(obj)
	if tu:
		tu.take_hit(spec, float(spec["damage_kJ"]), true, pilot, dir)
		counters["hits_units"] += 1
	elif obj is Node and ((obj as Node).has_meta("building") or (obj as Node).has_meta("town_proxy")) and main.get("destruction"):
		main.destruction._shoot(spec, from, dir, float(spec["damage_kJ"]), 0, pilot)
		counters["hits_buildings"] += 1
	if t - _torch_t > 1.0:
		_torch_t = t
		_sound("plasma_torch_loop", r["position"], -8.0)


func _heal() -> void:
	gear.medkit_uses -= 1
	counters["heals"] += 1
	var share := float(InfantryDB.gear("medkit")["utility"]["heal_share"])
	var healed := false
	var h := _health()
	if h:                                                        # PilotHealth (vehicle-fixes): 100 HP, revives from "down"
		h.heal(share * 100.0)
		healed = true
	events.append({"t": snappedf(t, 0.01), "what": "medkit", "healed": healed, "left": gear.medkit_uses})


## A hit on the pilot from anything (AI rounds, blasts, own grenades): through the gear first,
## then into the pilot's damage model if it has one (vehicle-fixes owns pilot health).
## PilotHealth.hit() calls Gear.protect() itself, so with Health present the gear is not applied here.
func hurt(hit: Dictionary) -> Dictionary:
	var h := _health()
	var r: Dictionary
	if h:
		var before := gear.log.size()
		var res = h.hit(hit)
		r = gear.log[-1].duplicate() if gear.log.size() > before else {"kj": float(hit.get("kj", 0.0)), "stopped": false, "piece": ""}
		r["health"] = res
	else:
		r = gear.protect(hit)
	events.append({"t": snappedf(t, 0.01), "what": "hurt", "kj": snappedf(float(r["kj"]), 0.001), "stopped": r["stopped"], "piece": r["piece"]})
	return r


## The pilot's health node (game/modules/controls/pilot_health.gd, owned by the pilot-physics
## session), duck-typed so this module runs with or without it.
func _health() -> Node:
	var h := pilot.get_node_or_null("Health")
	return h if h != null and h.has_method("hit") and h.has_method("heal") else null


func _fov() -> void:
	var base: float = Controls.settings["fov"]
	var f := base
	if binocs:
		f = base / float(gear.utility("binoculars").get("zoom", 7.0))
		var q := PhysicsRayQueryParameters3D.create(cam.cam.global_position, cam.cam.global_position - cam.cam.global_basis.z * 2500.0, MASK)
		q.exclude = [pilot.get_rid()]
		var r := get_world_3d().direct_space_state.intersect_ray(q)
		binoc_range = -1.0 if r.is_empty() else cam.cam.global_position.distance_to(r["position"])
	elif weapon() and cam.mode == "fp":
		f = lerpf(base, base * float(weapon().spec["ads_fov"]), ads)
	elif weapon():
		f = lerpf(base, base * 0.75, ads)
	cam.cam.fov = f


func _sound(id: String, at: Vector3, vol := 0.0, pitch := 1.0) -> void:
	var sh = main.get("sfx_hooks")
	if sh != null and "bank" in sh and sh.bank != null and sh.bank.has(id):
		sh._play(id, at, vol, pitch)


func _tracer(a: Vector3, b: Vector3) -> void:
	if DisplayServer.get_name() == "headless":
		return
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
	get_tree().create_timer(0.06).timeout.connect(mi.queue_free)


# ---- looks --------------------------------------------------------------------------------------
func _visuals_on(on: bool) -> void:
	var fp := on and cam.mode == "fp"
	var w := weapon()
	var show_id := "" if (w == null or binocs or medkit_left > 0.0) else w.id
	if show_id != _view_id:
		_build_view(w if show_id != "" else null)
	if show_id != _world_id:
		_build_world(w if show_id != "" else null)
	if _view:
		_view.visible = fp and show_id != ""
	if _world_w:
		_world_w.visible = on and show_id != ""
	_update_sling(on)


func _build_view(w: InfantryWeapon) -> void:
	if _view:
		_view.queue_free()
	_view = null
	_view_w = null
	_flash = null
	_view_arms.clear()
	_view_id = w.id if w else ""
	if w == null:
		return
	_view = Node3D.new()
	_view.name = "viewmodel"
	cam.cam.add_child(_view)
	_view_w = InfantryModel.build(w.spec, 1)
	_view.add_child(_view_w)
	for k in [["sleeve", 0.042], ["glove", 0.036], ["sleeve", 0.04], ["glove", 0.034]]:
		var mi := InfantryModel.limb(Vector3.ZERO, Vector3(0, 0.1, 0), k[1], k[0])
		_view.add_child(mi)
		_view_arms.append(mi)
	_flash = _flash_mesh()
	_view_w.add_child(_flash)
	_flash.position = InfantryModel.point(w.spec, "muzzle") + Vector3(0, 0, -0.05)
	for mi in _view.find_children("*", "MeshInstance3D", true, false):
		(mi as MeshInstance3D).cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF


func _build_world(w: InfantryWeapon) -> void:
	if _world_w:
		_world_w.queue_free()
	_world_w = null
	_world_id = w.id if w else ""
	if w == null:
		return
	_world_w = InfantryModel.build(w.spec, CamRig.FP_HIDDEN)
	_world_w.name = "held_weapon"
	_world_w.top_level = true
	add_child(_world_w)


func _update_sling(on: bool) -> void:
	var want := on and weapons.has("heavy") and current != "heavy" and _body() != null
	if want and _sling == null:
		_sling = InfantryModel.build((weapons["heavy"] as InfantryWeapon).spec, CamRig.FP_HIDDEN)
		_sling.name = "slung_launcher"
		var torso: Node3D = _body().bones["torso"]
		torso.add_child(_sling)
		# across the back, muzzle up to the left (library body frame: +Z forward, +X left)
		_sling.transform = InfantrySling.transform()           # upright beside the pack (infantry_sling.gd)
	if _sling:
		_sling.visible = want


func _flash_mesh() -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	var q := QuadMesh.new()
	q.size = Vector2(0.18, 0.18)
	mi.mesh = q
	var m := StandardMaterial3D.new()
	m.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	m.blend_mode = BaseMaterial3D.BLEND_MODE_ADD
	m.billboard_mode = BaseMaterial3D.BILLBOARD_ENABLED
	m.albedo_color = Color(1.0, 0.8, 0.45)
	mi.material_override = m
	mi.visible = false
	return mi


func _body() -> HumanBody:
	return pilot.get_node_or_null("Human") as HumanBody


## Per frame (after the body posed its walk): place the viewmodel and the held weapon, lay the
## arms onto the grips.
func _process(delta: float) -> void:
	if main == null or not active():
		return
	var w := weapon()
	if w == null:
		return
	var swap := 0.0
	if swap_left > 0.0:
		swap = 1.0 - absf(swap_left / SWAP_S - 0.5) * 2.0                  # 0 -> 1 -> 0 through the swap
	var rel := 0.0
	if w.reload_left > 0.0 and w.reload_total > 0.0:
		rel = sin(PI * (1.0 - w.reload_left / w.reload_total))
	for host: Node3D in [_view_w, _world_w]:                                    # the rocket shows while one is loaded
		if host:
			var rnd: Node = (host as Node).get_node_or_null("round")
			if rnd:
				rnd.visible = w.mag >= 1.0
	if _view and _view.visible:
		_place_view(w, swap, rel, delta)
	if _world_w and _world_w.visible:
		_place_world(w, swap, rel)


func _place_view(w: InfantryWeapon, swap: float, rel: float, _delta: float) -> void:
	var sight := InfantryModel.point(w.spec, "sight")
	var grip_ads := Vector3(-sight.x, -sight.y, FP_ADS_Z)
	var hip := FP_HIP
	if str(w.spec["slot"]) in ["throw", "tool"]:
		hip = Vector3(0.18, -0.2, -0.34)
	var flat := Vector2(pilot.velocity.x, pilot.velocity.z).length()
	# the weapon lags the head's step bob a little (immersion's smooth pilot gait when it's there)
	var bob := Vector3.ZERO
	var imm = main.get("immersion")
	var pb = imm.get("pilot_bob") if imm != null else null
	if pb != null and pb.get("last") is Vector3:
		bob = -(pb.last as Vector3) * 0.4
	else:
		var ph := t * 7.0
		bob = Vector3(sin(ph) * 0.006, (1.0 - cos(2.0 * ph)) * 0.004, 0) * clampf(flat / 3.2, 0, 1.5)
	bob *= 1.0 - ads * 0.8
	var p := hip.lerp(grip_ads, ads) + bob + Vector3(0, -0.25 * swap - 0.08 * rel, _kick)
	var tilt := Basis(Vector3.FORWARD, deg_to_rad(-25.0 * rel)) * Basis(Vector3.RIGHT, deg_to_rad(-35.0 * swap - 10.0 * rel))
	_view_w.transform = Transform3D(tilt, p)
	# sleeves from below the screen edge to the grips
	var gr: Vector3 = _view_w.transform * Vector3(0.0, -0.03, 0.02)
	var gl: Vector3 = _view_w.transform * (InfantryModel.point(w.spec, "support") + Vector3(0, -0.03, 0))
	if rel > 0.05:
		gl = gl.lerp(_view_w.transform * Vector3(0, -0.1, -0.12), rel)      # the support hand goes to the magazine
	var er := Vector3(0.26, -0.42, 0.12)
	var el := Vector3(-0.22, -0.44, 0.0)
	InfantryModel.place_limb(_view_arms[0], er, gr + Vector3(0.0, 0.0, 0.05))
	InfantryModel.place_limb(_view_arms[1], gr + Vector3(0.0, 0.0, 0.05), gr - Vector3(0, 0, 0.03))
	var one_hand := str(w.spec["slot"]) in ["throw"]
	_view_arms[2].visible = not one_hand
	_view_arms[3].visible = not one_hand
	InfantryModel.place_limb(_view_arms[2], el, gl + Vector3(-0.02, 0, 0.06))
	InfantryModel.place_limb(_view_arms[3], gl + Vector3(-0.02, 0, 0.06), gl)


## Third person: the weapon in the shoulder (pilot yaw, view pitch), arms on its grips.
func _place_world(w: InfantryWeapon, swap: float, rel: float) -> void:
	var crouch = pilot.get("_crouch")
	var c := float(crouch) if crouch != null else 0.0
	var basis := Basis(Vector3.UP, pilot.yaw) * Basis(Vector3.RIGHT, pilot.pitch * 0.9)
	var low := 1.0 - ads                                                  # unaimed: muzzle down a little
	basis = basis * Basis(Vector3.RIGHT, deg_to_rad(-14.0 * low - 40.0 * swap - 12.0 * rel))
	var sh := SHOULDER - Vector3(0, 0.44 * c, 0)
	var slot := str(w.spec["slot"])
	var pos: Vector3
	var yb := Basis(Vector3.UP, pilot.yaw)
	if slot == "long" or slot == "heavy":
		pos = pilot.global_position + yb * sh - basis * InfantryModel.point(w.spec, "stock")
		if slot == "heavy":
			pos += yb * Vector3(0, 0.06, 0)
	elif slot == "side":
		pos = pilot.global_position + yb * Vector3(0.05, 1.40 - 0.44 * c, -0.56)       # both arms out
	else:
		pos = pilot.global_position + yb * Vector3(0.2, 1.05 - 0.44 * c, -0.3)
	_world_w.global_transform = Transform3D(basis, pos)
	var b := _body()
	if b == null:
		return
	var gr := _world_w.global_transform * Vector3(0, -0.02, 0.0)
	var gl := _world_w.global_transform * InfantryModel.point(w.spec, "support")
	if slot in ["throw", "tool"] and slot == "throw":
		gl = pilot.global_position + yb * Vector3(-0.2, 1.0 - 0.44 * c, -0.15)
	if rel > 0.05:
		gl = gl.lerp(_world_w.global_transform * Vector3(0, -0.12, -0.12), rel)
	_ik(b, "R", gr)
	_ik(b, "L", gl)


## Two-bone IK on the body's rigid arm: upper arm and forearm(+hand) point the forearm's tip at
## the target, the elbow bent down and out.
func _ik(b: HumanBody, side: String, target: Vector3) -> void:
	var ua: Node3D = b.bones.get("upper_arm_" + side)
	var fa: Node3D = b.bones.get("forearm_" + side)
	if ua == null or fa == null:
		return
	if not _arm.has(side):
		_arm[side] = _arm_data(ua, fa)
	var d: Dictionary = _arm[side]
	var a: float = d["a"]
	var l2: float = d["b"]
	var s := ua.global_position
	var to := target - s
	var dist := clampf(to.length(), absf(a - l2) + 0.02, a + l2 - 0.005)
	var dir := to.normalized()
	var out := (pilot.global_basis.x * (1.0 if side == "R" else -1.0)).normalized()
	var pole := (Vector3.DOWN * 0.8 + out * 0.6).normalized()
	pole = (pole - dir * pole.dot(dir)).normalized()
	var cos_a := clampf((a * a + dist * dist - l2 * l2) / (2.0 * a * dist), -1.0, 1.0)
	var ang := acos(cos_a)
	var elbow := s + (dir * cos(ang) + pole * sin(ang)) * a
	var tip := s + dir * dist
	var pb: Basis = (ua.get_parent() as Node3D).global_basis
	ua.basis = Basis(_arc(d["rest"], (pb.inverse() * (elbow - s)).normalized()))
	var ub: Basis = ua.global_basis
	fa.basis = Basis(_arc(d["rest_f"], (ub.inverse() * (tip - elbow)).normalized()))


func _arc(from: Vector3, to: Vector3) -> Quaternion:
	var c := from.cross(to)
	var dt := from.dot(to)
	if c.length() < 1e-6:
		return Quaternion.IDENTITY if dt > 0.0 else Quaternion(Vector3.FORWARD, PI)
	return Quaternion(c.normalized(), acos(clampf(dt, -1.0, 1.0)))


## Upper arm length (shoulder -> elbow), forearm reach (elbow -> grip, from the forearm mesh) and
## the rest directions, in each bone's own frame.
func _arm_data(ua: Node3D, fa: Node3D) -> Dictionary:
	var rest := fa.position.normalized()                                  # elbow in the upper arm's frame
	var a := fa.position.length()
	var reach := 0.3
	if fa is MeshInstance3D and (fa as MeshInstance3D).mesh:
		var m := (fa as MeshInstance3D).mesh
		var far := 0.0
		for s in m.get_surface_count():
			var arr := m.surface_get_arrays(s)
			for v in arr[Mesh.ARRAY_VERTEX]:
				far = maxf(far, (v as Vector3).dot(rest))
		reach = far - 0.05                                                # the grip sits in the palm
	return {"a": a, "b": reach, "rest": rest, "rest_f": rest}


func summary() -> Dictionary:
	var ws := {}
	for s in weapons:
		ws[s] = (weapons[s] as InfantryWeapon).to_dict()
	return {"current": current, "weapons": ws, "counters": counters.duplicate(), "ads": snappedf(ads, 0.01), "binocs": binocs}
