extends Node
## Combat sounds for SfxHooks (slice_sfx.gd): every gun the player's machine fires, every AI round,
## HE detonations, and hits voiced by what they strike. Duck-typed reads only; it changes nothing
## in the modules it listens to (the two PvE cfg callables it wraps still call the originals first).
##
## - Player mechs: Mech.fired (this tick's shots, read after active.tick): arm -> autocannon_shot,
##   hip -> hmg_shot, missile pod -> rocket_launch, and the strike voiced at the end of the ray
##   (missiles after their flight time).
## - AI: each PveUnit's counters.shots, by its last weapon's family (FAMILY_SOUND).
## - HE: PveWorld.cfg["splash"] -> explosion_medium / explosion_large by kJ.
## - The player's machine hit: PveWorld.cfg["player_hit"] -> armour ricochet / heavy / penetrating.

## Weapon family (pve/data/ammo.json) -> [sound id, pitch, volume dB]. Missing = silent.
const FAMILY_SOUND := {
	"hmg": ["hmg_shot", 1.0, 0.0], "rotary": ["hmg_shot", 1.15, 0.0], "long_rifle": ["rifle_shot", 0.8, 2.0],
	"rivet_driver": ["hmg_shot", 1.3, -3.0], "autocannon": ["autocannon_shot", 1.0, 0.0],
	"canister": ["autocannon_shot", 0.9, 0.0], "agl": ["autocannon_shot", 1.35, -3.0],
	"mortar": ["autocannon_shot", 0.7, 0.0], "howitzer": ["autocannon_shot", 0.55, 3.0],
	"recoilless": ["rocket_launch", 0.8, 0.0], "demo_spigot": ["autocannon_shot", 0.65, 0.0],
	"rifle": ["rifle_shot", 1.0, 0.0], "missile": ["rocket_launch", 1.0, 0.0],
}
const MISSILE_SPEED := 320.0          # m/s, for the delay between launch and the hit sound
const MAX_AI_SHOTS_PER_TICK := 2      # a burst of 6 in one tick is still two reports

var hooks: Node
var bank: SfxBank
var stats := {"player_shots": 0, "ai_shots": 0, "booms": 0, "hits": 0}
var last_combat_t := -1e9             # seconds (Time), for ambience (birds hush while it's loud)
var _units_seen := {}                 # PveUnit -> shots seen
var _shots_seen := {}                 # player machine -> its shots counter last tick
var _wrapped := false
var _pending: Array = []              # [t_left, id, pos, vol]


func setup(h: Node) -> void:
	hooks = h
	bank = h.bank


func tick(delta: float) -> void:
	_player_guns()
	_pve()
	for p in _pending.duplicate():
		p[0] -= delta
		if p[0] <= 0.0:
			_pending.erase(p)
			hooks._play(p[1], p[2], p[3])


func now() -> float:
	return Time.get_ticks_msec() / 1000.0


# ---- the player's machines ------------------------------------------------------------------------
func _player_guns() -> void:
	var main: Node = hooks.main
	var seen := {}
	var ms: Array = main.get("machines") if main.get("machines") != null else []
	for m in ms:
		if not is_instance_valid(m) or not ("fired" in m) or m.fired.is_empty():
			continue
		var n: int = m.get("shots") if m.get("shots") != null else 0
		if n == int(_shots_seen.get(m, -1)):    # fired is only fresh on a tick that shot
			continue
		_shots_seen[m] = n
		for f in m.fired:
			var key := "%s%s%s" % [m.get_instance_id(), f["side"], f["kind"]]
			var first := not seen.has(key)
			seen[key] = true
			var from: Vector3 = f["from"]
			var to: Vector3 = f["to"]
			if first:
				stats["player_shots"] += 1
				last_combat_t = now()
				match f["kind"]:
					"missiles":
						hooks._play("rocket_launch", from, 1.0)
					"hip":
						hooks._play("hmg_shot", from)
					_:
						hooks._play("autocannon_shot", from)
			var r := ray(from, (to - from).normalized(), m)
			if r.is_empty():
				continue
			if f["kind"] == "missiles":       # every rocket of the salvo lands
				_pending.append([from.distance_to(r["position"]) / MISSILE_SPEED + randf() * 0.15,
					"explosion_medium", r["position"], -3.0])
			elif first:
				voice_hit(r, f["kind"] == "arm")


# ---- PvE: AI fire, splash, hits on the player -----------------------------------------------------
func _pve() -> void:
	var b = hooks.main.get("pve")
	if b == null or not is_instance_valid(b) or b.get("world") == null:
		return
	var w = b.world
	if not _wrapped:
		_wrap(w)
	var budget := 24                    # AI reports per tick, nearest first is not worth the sort
	for u in w.units:
		if not is_instance_valid(u) or u.dead:
			continue
		var n: int = u.counters.get("shots", 0)
		var was: int = _units_seen.get(u, n)
		_units_seen[u] = n
		if n <= was or budget <= 0:
			continue
		var spec: Dictionary = {}
		if u._last_weapon >= 0 and u._last_weapon < u.weapons.size():
			spec = u.weapons[u._last_weapon].get("spec", {})
		var fam := family_of(spec, u)
		var snd: Array = FAMILY_SOUND.get(fam, [])
		if snd.is_empty():
			continue
		var mz: Vector3 = u.global_position + Vector3(0, float(u.height) * 0.7, 0)
		for k in mini(n - was, MAX_AI_SHOTS_PER_TICK):
			budget -= 1
			stats["ai_shots"] += 1
			last_combat_t = now()
			if k == 0:
				hooks._play(snd[0], mz, snd[2], snd[1] * randf_range(0.97, 1.03))
			else:
				_pending.append([randf_range(0.05, 0.12), snd[0], mz, snd[2] - 2.0])
	for u in _units_seen.keys():
		if not is_instance_valid(u):
			_units_seen.erase(u)


func family_of(spec: Dictionary, u: Node) -> String:
	var fam := str(spec.get("family", ""))
	if fam == "" and (spec.has("seeker") or str(spec.get("id", "")).contains("missile") or str(spec.get("type", "")) == "missile"):
		fam = "missile"
	if fam == "" and str(u.get("kind")) in ["infantry", "pa"]:
		fam = "rifle"
	return fam


func _wrap(w: Node) -> void:
	_wrapped = true
	var cfg: Dictionary = w.cfg
	if cfg.has("splash"):
		var orig: Callable = cfg["splash"]
		cfg["splash"] = func(spec: Dictionary, at: Vector3, kj: float, shooter: Node) -> void:
			orig.call(spec, at, kj, shooter)
			_boom(at, kj)
	else:
		cfg["splash"] = func(_spec: Dictionary, at: Vector3, kj: float, _shooter: Node) -> void:
			_boom(at, kj)
	if cfg.has("player_hit"):
		var orig_hit: Callable = cfg["player_hit"]
		cfg["player_hit"] = func(spec: Dictionary, kj: float, at: Vector3, shooter: Node) -> void:
			orig_hit.call(spec, kj, at, shooter)
			_player_hit(spec, kj, at)


func _boom(at: Vector3, kj: float) -> void:
	stats["booms"] += 1
	last_combat_t = now()
	if kj < 600.0:                     # 30-40 mm HE: a sharp small burst, not a shell
		hooks._play("explosion_medium", at, -9.0, 1.5)
	else:
		hooks._play("explosion_large" if kj >= 3000.0 else "explosion_medium", at,
			clampf(linear_to_db(kj / 1500.0), -8.0, 3.0))


func _player_hit(spec: Dictionary, kj: float, at: Vector3) -> void:
	stats["hits"] += 1
	last_combat_t = now()
	var pen := float(spec.get("pen_mm", 0.0))
	var id := "armor_hit_ricochet" if kj < 40.0 else ("armor_hit_pen" if pen >= 60.0 or kj >= 900.0 else "armor_hit_heavy")
	hooks._play(id, at)


# ---- what a round hit -----------------------------------------------------------------------------
func ray(from: Vector3, dir: Vector3, shooter: Node, reach := 1500.0) -> Dictionary:
	var q := PhysicsRayQueryParameters3D.create(from + dir * 0.5, from + dir * reach)
	if shooter is CollisionObject3D:
		q.exclude = shooter.rids() if shooter.has_method("rids") else [(shooter as CollisionObject3D).get_rid()]
	return hooks.get_viewport().get_world_3d().direct_space_state.intersect_ray(q)


## "armour" | "metal" | "concrete" | "wood" | "flesh" | "dirt" for a ray result.
static func material_of(r: Dictionary) -> String:
	var body: Object = r["collider"]
	if body == null:
		return "dirt"
	if body.has_meta("mech"):
		return "armour"
	if body.has_meta("tree"):
		return "wood"
	var u: Object = body.get_meta("pve_unit") if body.has_meta("pve_unit") else (body if body.has_method("take_hit") and "kind" in body else null)
	if u != null:
		return "flesh" if str(u.get("kind")) == "infantry" else "armour"
	if body.has_meta("building"):
		var b: Object = body.get_meta("building")
		var i: int = b.piece_of_shape(body, int(r.get("shape", 0))) if b.has_method("piece_of_shape") else -1
		var m: String = b.mat_of[i] if i >= 0 and i < b.mat_of.size() else "concrete"
		if m in ["steel", "cladding", "roof_sheet", "metal_paint"]:
			return "metal"
		if m in ["timber", "planks"]:
			return "wood"
		return "concrete"
	if body.has_meta("surface"):
		return str(body.get_meta("surface"))
	return "dirt"


## Voice a strike. heavy = autocannon-class round, else small arms / HMG.
func voice_hit(r: Dictionary, heavy: bool) -> void:
	var mat := material_of(r)
	var at: Vector3 = r["position"]
	var id: String
	if heavy:
		id = {"armour": "armor_hit_heavy", "metal": "metal_impact_light", "concrete": "round_hit_concrete",
			"wood": "small_hit_wood", "flesh": "small_hit_flesh"}.get(mat, "round_hit_dirt")
	else:
		id = {"armour": "armor_hit_ricochet", "metal": "small_hit_metal", "concrete": "small_hit_concrete",
			"wood": "small_hit_wood", "flesh": "small_hit_flesh"}.get(mat, "small_hit_dirt")
	hooks._play(id, at, 3.0 if heavy and mat == "wood" else 0.0, 0.8 if heavy and mat == "wood" else 1.0)
