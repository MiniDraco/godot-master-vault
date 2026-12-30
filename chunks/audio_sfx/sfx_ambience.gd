extends Node
## Ambience for SfxHooks (slice_sfx.gd): non-positional beds faded by place, time and weather,
## plus positional sweeteners. All on the Ambience bus, so gunfire ducks it (SfxBank DUCKED).
##
## - Outdoors: wind always; forest birdsong by day, insects at night (Render preset sun);
##   rain light/heavy and storm wind from immersion.weather.rain; distant/close thunder in heavy rain.
## - Birds: single calls placed 25-70 m round the listener by day. They go quiet for
##   HUSH_AFTER_COMBAT_S after gunfire; one crow calls when it has been quiet that long.
## - Garage (host's `garage` dict): inside the bay the outdoor beds drop and the hangar room tone
##   comes up, and an Area3D sends sounds made inside to the GarageVerb reverb bus.

const FADE_DB_PER_S := 14.0
const HUSH_AFTER_COMBAT_S := 25.0
const GARAGE_HALF := Vector3(9.0, 7.0, 10.0)     # side, up, out (m), around garage.centre

var hooks: Node
var bank: SfxBank
var combat: Node                                  # sfx_combat.gd (last_combat_t), optional
var stats := {"birds": 0, "thunder": 0, "crows": 0, "inside_s": 0.0}
var _beds := {}                                   # id -> AudioStreamPlayer
var _bird_t := 6.0
var _thunder_t := 20.0
var _crow_armed := false
var _area: Area3D


func setup(h: Node, combat_node: Node = null) -> void:
	hooks = h
	bank = h.bank
	combat = combat_node
	_garage_area()


func tick(delta: float) -> void:
	var lp = bank.listener_pos()
	if lp == null:
		return
	var inside := in_garage(lp)
	if inside:
		stats["inside_s"] += delta
	var day := is_day()
	var rain := rain_level()
	var out := -16.0 if inside else 0.0
	var want := {
		"amb_wind_loop": out + (-6.0 if rain > 0.55 else 0.0),
		"amb_wind_strong_loop": out - 2.0 if rain > 0.55 else -80.0,
		"amb_forest_day_loop": out - 2.0 if day and rain < 0.3 else -80.0,
		"amb_night_loop": out if not day and rain < 0.3 else -80.0,
		"amb_rain_loop": out + linear_to_db(clampf(rain / 0.55, 0.0, 1.0)) if rain > 0.03 and rain <= 0.6 else -80.0,
		"amb_rain_heavy_loop": out + linear_to_db(clampf(rain, 0.0, 1.0)) if rain > 0.6 else -80.0,
		"garage_room_loop": 0.0 if inside else -80.0,
	}
	for id in want:
		_bed(id, maxf(want[id], -80.0), delta)
	var quiet_s := 1e9 if combat == null else Time.get_ticks_msec() / 1000.0 - float(combat.last_combat_t)
	if quiet_s < HUSH_AFTER_COMBAT_S:
		_crow_armed = true
	_bird_t -= delta
	if _bird_t <= 0.0:
		_bird_t = randf_range(5.0, 14.0)
		if not inside and rain < 0.3 and quiet_s > HUSH_AFTER_COMBAT_S:
			if _crow_armed:
				_crow_armed = false
				stats["crows"] += 1
				hooks._play("amb_crow", _around(lp, 60.0, 120.0))
			elif day:
				stats["birds"] += 1
				hooks._play("amb_bird", _around(lp, 25.0, 70.0))
	if rain > 0.6:
		_thunder_t -= delta
		if _thunder_t <= 0.0:
			_thunder_t = randf_range(18.0, 45.0)
			stats["thunder"] += 1
			hooks._play("amb_thunder" if randf() < 0.3 else "amb_thunder_far", lp, -6.0 if inside else 0.0)


func _bed(id: String, target_db: float, delta: float) -> void:
	var p: AudioStreamPlayer = _beds.get(id)
	if target_db <= -79.0 and p == null:
		return
	if p == null or not is_instance_valid(p):
		if not bank.has(id):
			return
		p = bank.start_loop_2d(id, -60.0)
		if p == null:
			return
		_beds[id] = p
	var cur := p.volume_db
	var step := FADE_DB_PER_S * delta
	p.volume_db = minf(cur + step, target_db) if cur < target_db else maxf(cur - step, target_db)
	if target_db <= -79.0 and p.volume_db <= -59.0:
		p.queue_free()
		_beds.erase(id)


func _around(c: Vector3, r0: float, r1: float) -> Vector3:
	var a := randf() * TAU
	var r := randf_range(r0, r1)
	return c + Vector3(cos(a) * r, randf_range(6.0, 20.0), sin(a) * r)


func is_day() -> bool:
	var r := hooks.get_node_or_null("/root/Render")
	if r == null or r.get("preset") == null:
		return true
	return float(r.preset.sun_energy) > 0.5 and float(r.preset.sun_elevation_deg) > 3.0


func rain_level() -> float:
	var im = hooks.main.get("immersion")
	if im == null or not is_instance_valid(im) or im.get("weather") == null:
		return 0.0
	return float(im.weather.get("rain", 0.0))


func in_garage(p: Vector3) -> bool:
	var g = hooks.main.get("garage")
	if g == null or not (g is Dictionary) or not g.has("centre"):
		return false
	var d: Vector3 = p - g["centre"]
	return absf(d.dot(g["side"])) < GARAGE_HALF.x and d.y > -1.0 and d.y < GARAGE_HALF.y * 2.0 \
		and absf(d.dot(g["out"])) < GARAGE_HALF.z


## Sounds made inside the bay get the hangar reverb (Area3D reverb bus; players' area_mask is 1).
func _garage_area() -> void:
	var g = hooks.main.get("garage")
	if g == null or not (g is Dictionary) or not g.has("centre"):
		return
	_area = Area3D.new()
	_area.name = "GarageReverb"
	_area.monitoring = false
	_area.monitorable = true                      # audio area queries may skip unmonitorable areas
	_area.collision_layer = 1
	_area.collision_mask = 0
	_area.reverb_bus_enabled = true
	_area.reverb_bus_name = &"GarageVerb"
	_area.reverb_bus_amount = 0.55
	_area.reverb_bus_uniformity = 0.4
	var cs := CollisionShape3D.new()
	var box := BoxShape3D.new()
	box.size = GARAGE_HALF * 2.0
	cs.shape = box
	_area.add_child(cs)
	hooks.add_child(_area)
	var side: Vector3 = g["side"]
	var outv: Vector3 = g["out"]
	_area.global_transform = Transform3D(Basis(side, Vector3.UP, outv), g["centre"] + Vector3.UP * GARAGE_HALF.y)
