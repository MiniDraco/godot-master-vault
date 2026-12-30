class_name DestructionWorld
extends Node3D
## Host for destruction/'s buildings and wreck mechs on the real map: the `world` contract
## Building and Mech call back into (spawn_debris, track_body, event, stage, rubble), lifted
## from destruction/godot/main.gd with the scripted demo, ledger round-trip and nav test left
## out. Adds two bridges to the controls machines (neither source knows the other):
## - contact(): a walker pushing into a building damages the pieces it touches, with
##   destruction's own rule (machine t x speed x CONTACT_KJ_PER_T_MS kJ/s, shared);
## - shots(): a controls mech's round is re-cast as a destruction round (weapons.json stats).

var stage: Node3D
var rubble: Rubble
var buildings := {}
var mechs := {}
var town: DestructionTown         # every standing map building (destruction/ town.gd); set by the slice
var tracked: Array = []           # {body, kind, key, life, still, v, b, i, hit_at}
var debris_active := 0
var impacts: Array = []
var events: Array = []
var t := 0.0
var headless := false
var rng := RandomNumberGenerator.new()
var counters := {"debris_spawned": 0, "dust": 0, "dust_t": 0.0, "evicted": 0, "settled": 0, "lost": 0,
		"rounds": 0, "impacts": 0, "peak_debris": 0, "contact_pieces": 0, "contact_kj": 0.0}
var _flash_mat: StandardMaterial3D
var _dust_mat: StandardMaterial3D
var _shots_seen := {}             # machine -> shots count already handled


func _ready() -> void:
	headless = DisplayServer.get_name() == "headless"
	rng.seed = 2026
	stage = Node3D.new()
	stage.name = "Stage"
	add_child(stage)
	rubble = Rubble.new()
	rubble.name = "Rubble"
	stage.add_child(rubble)
	_flash_mat = StandardMaterial3D.new()
	_flash_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	_flash_mat.albedo_color = Color("ffd27a")
	_dust_mat = StandardMaterial3D.new()
	_dust_mat.albedo_color = Color(0.72, 0.66, 0.55, 0.45)
	_dust_mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	_dust_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	if not headless:
		_warm_dust.call_deferred()


## Place a pre-fractured building at a map spot (the footprint's centre, ground height, yaw).
func add_building(file: String, pos: Vector3, yaw: float) -> Building:
	var b := Building.new()
	stage.add_child(b)
	b.setup(file, self, pos)
	b.rotation.y = yaw
	buildings[b.id] = b
	return b


func add_mech(key: String, glb_path: String, data_path: String, seed: int, tint: Color) -> Mech:
	var m := Mech.new()
	stage.add_child(m)
	m.setup(key, glb_path, data_path, self, seed, tint)
	mechs[key] = m
	return m


# --------------------------------------------------------------------------- Building/Mech callbacks
## Called by Building.remove_piece. Big pieces become rigid bodies; small ones turn to dust.
func spawn_debris(b: Building, i: int, vel: Vector3, dust: bool) -> void:
	var at := b.world_centre(i)
	if dust:
		counters["dust"] += 1
		counters["dust_t"] += b.mass[i]
		_puff(at, 0.6 + b.vol[i] * 4.0)
		return
	for sd in b.debris_shards(i):                         # long pieces fall as a few irregular shards
		if debris_active >= DRules.DEBRIS_MAX_ACTIVE:
			for rec in tracked:                           # budget: the oldest settles where it is
				if rec["kind"] == "debris":
					counters["evicted"] += 1
					_settle(rec)
					break
		var rb := RigidBody3D.new()
		var c: Vector3 = sd["c"]
		var q := PackedVector3Array()
		for p in sd["pts"]:                               # hull shrunk 15 %: a piece cut out of a wall
			q.append((p - c) * 0.85)                      # must not start wedged between its neighbours
		var cs := CollisionShape3D.new()
		var sh := ConvexPolygonShape3D.new()
		sh.points = q
		cs.shape = sh
		rb.add_child(cs)
		var mi := MeshInstance3D.new()
		mi.mesh = b.shard_mesh(sd)                        # its own art: map mesh share + broken faces
		rb.add_child(mi)
		var m_t: float = b.mass[i] * float(sd["frac"])
		rb.mass = clampf(m_t * 1000.0, 20.0, 20000.0)
		rb.collision_layer = DRules.L_DEBRIS
		rb.collision_mask = DRules.L_WORLD | DRules.L_DEBRIS | DRules.L_RUBBLE | DRules.L_MECH
		stage.add_child(rb)
		rb.global_transform = Transform3D(b.global_basis, b.global_transform * c)
		var spread := (b.global_transform * c - at) * 1.5      # shards part a little as they go
		rb.linear_velocity = vel + spread + Vector3(rng.randf_range(-0.4, 0.4), 0, rng.randf_range(-0.4, 0.4))
		rb.angular_velocity = Vector3(rng.randf_range(-1, 1), rng.randf_range(-1, 1), rng.randf_range(-1, 1)) * (0.5 + vel.length() * 0.2)
		var rec := {"body": rb, "kind": "debris", "key": "%s:%d:%d" % [b.id, i, int(sd["s"])], "life": 0.0, "still": 0.0,
				"v": vel.length(), "b": b, "i": i, "s": int(sd["s"]), "c": c, "m": m_t, "hit_at": -1.0}
		if m_t > 1.0:
			rb.contact_monitor = true
			rb.max_contacts_reported = 2
			rb.body_shape_entered.connect(func(_rid, body, shape_idx, _local): impacts.append([rec, body, shape_idx]))
		tracked.append(rec)
		debris_active += 1
		counters["debris_spawned"] += 1
		counters["peak_debris"] = maxi(counters["peak_debris"], debris_active)


## Building.collapse(): a piece goes straight onto the heap (no body), at `xf` (building-local -> world).
func rubble_piece(b: Building, i: int, xf: Transform3D) -> void:
	counters["heaped"] = int(counters.get("heaped", 0)) + 1
	rubble.add(b, i, xf)


## A building coming down: dust over its whole footprint.
func collapse_burst(b: Building) -> void:
	counters["collapses"] = int(counters.get("collapses", 0)) + 1
	if headless:
		return
	var lo := Vector3(INF, INF, INF)
	var hi := -lo
	for i in b.n:
		lo = lo.min(b.centre[i]); hi = hi.max(b.centre[i])
	var g := RandomNumberGenerator.new()
	g.seed = hash(b.id)
	for k in clampi(int((hi.x - lo.x) * (hi.z - lo.z) / 20.0), 3, 10):
		var at := b.global_transform * Vector3(g.randf_range(lo.x, hi.x), g.randf_range(0.5, 2.5), g.randf_range(lo.z, hi.z))
		var p := GPUParticles3D.new()
		p.amount = 30
		p.one_shot = true
		p.explosiveness = 0.7
		p.lifetime = 4.0
		p.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		p.visibility_aabb = AABB(Vector3(-12, -4, -12), Vector3(24, 18, 24))
		p.process_material = _dust_pm(Vector3(g.randf_range(-1, 1), 0.2, g.randf_range(-1, 1)).normalized())
		p.draw_pass_1 = _dust_quad(b.material)
		p.scale = Vector3.ONE * 1.8
		stage.add_child(p)
		p.global_position = at
		p.emitting = true
		get_tree().create_timer(p.lifetime + 0.5).timeout.connect(p.queue_free)


## A repaired building: its debris still flying and its rubble go (town.repair resets it).
func forget(b: Building) -> void:
	for rec in tracked.duplicate():
		if rec.get("b") == b:
			tracked.erase(rec)
			if rec["kind"] == "debris":
				debris_active -= 1
			(rec["body"] as Node).queue_free()
	impacts = impacts.filter(func(im): return (im[0] as Dictionary).get("b") != b)
	rubble.remove_building(b.id)
	buildings.erase(b.id)


func track_body(rb: RigidBody3D, kind: String, key: String) -> void:
	tracked.append({"body": rb, "kind": kind, "key": key, "life": 0.0, "still": 0.0, "v": 0.0, "hit_at": -1.0})


func event(kind: String, d: Dictionary) -> void:
	d["t"] = snappedf(t, 0.01)
	d["type"] = kind
	if kind == "hit":
		var res: Dictionary = d["res"]
		if res["detach"] == "" and res["crit"] == "" and res["kj"] < 300.0:
			return
		d.erase("res")
	events.append(d)


# --------------------------------------------------------------------------- per tick
func _physics_process(delta: float) -> void:
	t += delta
	_do_impacts()
	_update_tracked(delta)


func _settle(rec: Dictionary) -> void:
	tracked.erase(rec)
	var rb: RigidBody3D = rec["body"]
	counters["settled"] += 1
	if rec["kind"] == "debris":
		debris_active -= 1
		var b: Building = rec["b"]
		rubble.add(b, rec["i"], rb.global_transform * Transform3D(Basis(), -rec.get("c", b.centre[rec["i"]])), rec.get("s", -1))
		rb.queue_free()
	else:
		rb.freeze_mode = RigidBody3D.FREEZE_MODE_STATIC
		rb.freeze = true
		rb.collision_layer = DRules.L_RUBBLE


func _update_tracked(delta: float) -> void:
	for rec in tracked.duplicate():
		var rb: RigidBody3D = rec["body"]
		rec["life"] += delta
		var sp := rb.linear_velocity.length()
		rec["v"] = sp
		if rb.global_position.y < -300.0:
			tracked.erase(rec)
			if rec["kind"] == "debris":
				debris_active -= 1
			counters["lost"] += 1
			rb.queue_free()
			continue
		if sp < DRules.DEBRIS_SETTLE_SPEED and rb.angular_velocity.length() < 0.35:
			rec["still"] += delta
		else:
			rec["still"] = 0.0
		var max_life := DRules.DEBRIS_MAX_LIFE if rec["kind"] == "debris" else 25.0
		if (rec["still"] >= DRules.DEBRIS_SETTLE_TIME and rec["life"] > 0.6) or rec["life"] > max_life:
			_settle(rec)


func _do_impacts() -> void:
	for im in impacts:
		var rec: Dictionary = im[0]
		var body = im[1]
		if not is_instance_valid(body) or not tracked.has(rec):
			continue
		var v: float = rec["v"]
		if v < DRules.DEBRIS_MIN_SPEED or t - rec["hit_at"] < 0.3:
			continue
		rec["hit_at"] = t
		var b: Building = rec["b"]
		var kj := 0.5 * float(rec.get("m", b.mass[rec["i"]])) * v * v * DRules.DEBRIS_IMPACT_K
		if body.has_meta("building"):
			var ob: Building = body.get_meta("building")
			if int(im[2]) < PhysicsServer3D.body_get_shape_count(body.get_rid()):
				counters["impacts"] += 1
				ob.damage(ob.piece_of_shape(body, im[2]), kj, "impact", Vector3.DOWN)
		elif body.has_meta("mech"):
			counters["impacts"] += 1
			(body.get_meta("mech") as Mech).on_impact(body.get_meta("part"), kj, (rec["body"] as RigidBody3D).linear_velocity.normalized())
	impacts.clear()


# --------------------------------------------------------------------------- bridges to controls/
## After a walker's move_and_slide: every building piece it ran into takes
## machine t x speed x CONTACT_KJ_PER_T_MS x delta kJ, shared (destruction DESIGN §3.2).
## Returns pieces broken this tick.
func contact(body: CharacterBody3D, mass_t: float, speed: float, delta: float) -> int:
	if absf(speed) < 0.3:
		return 0
	var touched := {}
	for k in body.get_slide_collision_count():
		var col := body.get_slide_collision(k)
		var other := col.get_collider()
		if other and other.has_meta("town_proxy") and town:   # still the map's mesh: wake it
			town.touch(other.get_meta("proxy_id"))
		if other == null or not other.has_meta("building"):
			continue
		var b: Building = other.get_meta("building")
		var i := b.piece_of_shape(other, col.get_collider_shape_index())
		if i >= 0 and b.alive[i]:
			touched[[b, i]] = true
	if touched.is_empty():
		return 0
	var kj := mass_t * absf(speed) * DRules.CONTACT_KJ_PER_T_MS * delta / touched.size()
	var fwd := -body.global_basis.z * signf(speed)
	var broken := 0
	for k in touched:
		counters["contact_kj"] += kj
		if (k[0] as Building).damage(k[1], kj, "contact", fwd * absf(speed) * 2.5 + Vector3(0, 1.0, 0)):
			broken += 1
	counters["contact_pieces"] += broken
	return broken


## Destruction rounds for a controls mech weapon kind, at the class of `weapon_key` (its arm gun):
## hip and shoulder guns fire lighter and faster, missile pods a dumbfire salvo.
const KIND_ROUND := {"hip": "hmg_%s", "missiles": "msl_hail_%s"}


## A controls mech fired this tick: re-cast every shot as a destruction round (weapons.json stats).
## Controls lists them in `mech.fired` ([{side, weapon, kind, from, to}], cleared each tick); a copy
## without it falls back to the older hook, arm guns only (`shots` counter + `_cool` reset).
func shots(mech: Node, weapon_key: String) -> void:
	if "fired" in mech:
		var cls := weapon_key.get_slice("_", weapon_key.get_slice_count("_") - 1)
		for f in mech.fired:
			var key: String = weapon_key
			if KIND_ROUND.has(f["kind"]):
				key = KIND_ROUND[f["kind"]] % cls
			var from: Vector3 = f["from"]
			var dir: Vector3 = (f["to"] - from).normalized()
			var w := DRules.weapon(key)
			_shoot(w, from + dir * 0.5, dir, float(w["damage_kJ"]), 0, mech)
			counters["rounds"] += 1
			counters["rounds_" + str(f["kind"])] = int(counters.get("rounds_" + str(f["kind"]), 0)) + 1
		return
	var n: int = mech.get("shots")
	var seen: int = _shots_seen.get(mech, n)
	_shots_seen[mech] = n
	if n <= seen:
		return
	var rof: float = mech.P["rof"]
	for side in ["L", "R"]:
		if absf(float(mech._cool[side]) - 1.0 / rof) > 1e-4 or not mech.arm_points.has(side):
			continue
		var m: Node3D = mech.muzzles.get(side, mech.rig.nodes.get("hand_" + side))
		var from: Vector3 = m.global_position
		var dir: Vector3 = (mech.arm_points[side] - from).normalized()
		_shoot(DRules.weapon(weapon_key), from + dir * 0.5, dir, float(DRules.weapon(weapon_key)["damage_kJ"]), 0, mech)
		counters["rounds"] += 1


func _shoot(w: Dictionary, from: Vector3, dir: Vector3, kj: float, depth: int, shooter: Node = null) -> void:
	var space := get_world_3d().direct_space_state
	var q := PhysicsRayQueryParameters3D.create(from, from + dir * 400.0, DRules.L_WORLD | DRules.L_MECH | DRules.L_RUBBLE)
	if shooter is CollisionObject3D:
		q.exclude = [shooter.get_rid()]
	var r := space.intersect_ray(q)
	if r.is_empty():
		return
	var p: Vector3 = r["position"]
	_flash(p, 0.5 + (float(w["splash_m"]) * DRules.STRUCT_SPLASH if DRules.is_blast(w) else 0.0))
	var body: Object = r["collider"]
	if body.has_meta("town_proxy") and town:                  # replayed onto real pieces once live
		town.replay_when_live(body.get_meta("proxy_id"), func(): _shoot(w, from, dir, kj, depth, shooter))
		return
	var wk := w.duplicate()
	wk["damage_kJ"] = kj
	if body.has_meta("building"):
		var b: Building = body.get_meta("building")
		var i := b.piece_of_shape(body, r["shape"])
		b.hit(i, p, dir, wk)
		if depth < 3 and i >= 0 and DRules.penetrates(w, b.rating[i]) and not DRules.is_blast(w):
			var keep := DRules.OVERPEN_KEEP * (1.0 - b.rating[i] / maxf(float(w["pen_mm"]), 1.0))
			if keep > 0.05:
				_shoot(w, p + dir * 0.6, dir, kj * keep, depth + 1)
	elif body.has_meta("mech"):
		(body.get_meta("mech") as Mech).on_hit(body.get_meta("part"), wk, p, dir)


func summary() -> Dictionary:
	var out := {"counters": counters.duplicate(), "buildings": {}, "town": town.summary() if town else {}}
	for id in buildings:
		var b: Building = buildings[id]
		out["buildings"][id] = {"alive": b.alive_count(), "n": b.n, "stats": b.stats.duplicate()}
	return out


# --------------------------------------------------------------------------- effects
func _flash(p: Vector3, size: float) -> void:
	if headless:
		return
	var mi := MeshInstance3D.new()
	var sm := SphereMesh.new()
	sm.radius = 0.5
	sm.height = 1.0
	mi.mesh = sm
	mi.material_override = _flash_mat
	stage.add_child(mi)
	mi.global_position = p
	mi.scale = Vector3.ONE * size
	var tw := create_tween()
	tw.tween_property(mi, "scale", Vector3.ONE * size * 2.2, 0.18)
	tw.tween_callback(mi.queue_free)


## The frame a pristine town building hands over from the map mesh to its pieces (its first piece
## goes): a burst of masonry dust where it broke, lit by the scene (so the colour grade lands on it
## like on the walls), covering whatever the hand-over still shows.
func swap_burst(b: Building, i: int) -> void:
	counters["swap_bursts"] = int(counters.get("swap_bursts", 0)) + 1
	if headless:
		return
	var at := b.world_centre(i)
	var out := at - b.global_position
	out.y = 0.0
	out = out.normalized() if out.length() > 0.01 else Vector3.UP
	var p := GPUParticles3D.new()
	p.amount = 26
	p.one_shot = true
	p.explosiveness = 0.8
	p.lifetime = 2.8
	p.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	p.visibility_aabb = AABB(Vector3(-8, -3, -8), Vector3(16, 14, 16))
	p.process_material = _dust_pm(out)
	p.draw_pass_1 = _dust_quad(b.mat_of[i])
	stage.add_child(p)
	p.global_position = at + out * 0.3
	p.emitting = true
	get_tree().create_timer(p.lifetime + 0.5).timeout.connect(p.queue_free)
	_grit(at + out * 0.2, out, b.mat_of[i])


var _dust_cache := {}


## The first particle material costs ~0.2 s to compile; pay it at load, out of sight, not on the
## first wall that breaks.
func _warm_dust() -> void:
	var p := GPUParticles3D.new()
	p.amount = 1
	p.one_shot = true
	p.lifetime = 0.2
	p.process_material = _dust_pm(Vector3.RIGHT)
	p.draw_pass_1 = _dust_quad("brick")
	stage.add_child(p)
	p.global_position = Vector3(0, -400, 0)
	p.emitting = true
	_grit(Vector3(0, -400, 0), Vector3.RIGHT, "brick")
	get_tree().create_timer(1.0).timeout.connect(p.queue_free)


func _dust_pm(out: Vector3) -> ParticleProcessMaterial:
	var key := "pm%s" % out.snappedf(0.25)
	if _dust_cache.has(key):
		return _dust_cache[key]
	var pm := ParticleProcessMaterial.new()
	pm.direction = (out + Vector3(0, 0.35, 0)).normalized()
	pm.spread = 55.0
	pm.initial_velocity_min = 0.6
	pm.initial_velocity_max = 2.6
	pm.gravity = Vector3(0.15, -0.25, 0.0)                 # heavy dust: drifts, then settles
	pm.damping_min = 1.2
	pm.damping_max = 2.2
	pm.emission_shape = ParticleProcessMaterial.EMISSION_SHAPE_SPHERE
	pm.emission_sphere_radius = 0.5
	pm.angle_min = -180.0
	pm.angle_max = 180.0
	pm.scale_min = 0.45
	pm.scale_max = 1.25
	var grow := Curve.new()
	grow.add_point(Vector2(0, 0.35))
	grow.add_point(Vector2(1, 1.8))
	var ct := CurveTexture.new()
	ct.curve = grow
	pm.scale_curve = ct
	var fade := Gradient.new()
	fade.set_color(0, Color(1, 1, 1, 0.7))
	fade.set_color(1, Color(1, 1, 1, 0.0))
	var gt := GradientTexture1D.new()
	gt.gradient = fade
	pm.color_ramp = gt
	_dust_cache[key] = pm
	return pm


func _dust_quad(mat: String) -> QuadMesh:
	var col := Color(0.62, 0.58, 0.52)                      # masonry / concrete dust
	if mat in ["timber"]:
		col = Color(0.55, 0.48, 0.38)
	elif mat in ["brick"]:
		col = Color(0.62, 0.5, 0.42)
	elif mat in ["cladding", "steel", "roof_sheet"]:
		col = Color(0.5, 0.5, 0.5)
	var key := "q%s" % col
	if _dust_cache.has(key):
		return _dust_cache[key]
	var tex := _dust_tex()
	var m := StandardMaterial3D.new()
	m.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	m.billboard_mode = BaseMaterial3D.BILLBOARD_PARTICLES
	m.vertex_color_use_as_albedo = true
	m.albedo_color = col
	m.albedo_texture = tex
	m.shading_mode = BaseMaterial3D.SHADING_MODE_PER_VERTEX
	m.roughness = 1.0
	m.proximity_fade_enabled = true
	m.proximity_fade_distance = 0.8
	var q := QuadMesh.new()
	q.size = Vector2(1.3, 1.3)
	q.material = m
	_dust_cache[key] = q
	return q


## A clumpy puff: a soft disc broken up by two octaves of noise, so overlapping particles read as
## billowing dust, not one smooth blob.
func _dust_tex() -> Texture2D:
	if _dust_cache.has("tex"):
		return _dust_cache["tex"]
	var n := FastNoiseLite.new()
	n.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	n.frequency = 0.045
	n.fractal_octaves = 3
	n.seed = 11
	var N := 128
	var img := Image.create(N, N, false, Image.FORMAT_RGBA8)
	for y in N:
		for x in N:
			var dx := (x - N * 0.5) / (N * 0.5)
			var dy := (y - N * 0.5) / (N * 0.5)
			var r := sqrt(dx * dx + dy * dy)
			var a := pow(clampf(1.0 - r, 0.0, 1.0), 1.2)
			var k := clampf(0.5 + 0.9 * n.get_noise_2d(x, y), 0.0, 1.0)
			a *= k * k
			var shade := 0.82 + 0.18 * clampf(0.5 + n.get_noise_2d(x + 300, y), 0.0, 1.0)
			img.set_pixel(x, y, Color(shade, shade, shade, clampf(a * 1.4, 0.0, 1.0)))
	img.generate_mipmaps()
	var t := ImageTexture.create_from_image(img)
	_dust_cache["tex"] = t
	return t


## Grit: small chips thrown out and falling, under the dust.
func _grit(at: Vector3, out: Vector3, mat: String) -> void:
	if not _dust_cache.has("grit_pm"):
		var pm := ParticleProcessMaterial.new()
		pm.direction = Vector3(0, 0.4, 0)
		pm.spread = 70.0
		pm.initial_velocity_min = 1.5
		pm.initial_velocity_max = 4.5
		pm.gravity = Vector3(0, -9.8, 0)
		pm.emission_shape = ParticleProcessMaterial.EMISSION_SHAPE_SPHERE
		pm.emission_sphere_radius = 0.4
		pm.angle_min = -180.0
		pm.angle_max = 180.0
		pm.scale_min = 0.5
		pm.scale_max = 1.4
		_dust_cache["grit_pm"] = pm
		var m := StandardMaterial3D.new()
		m.billboard_mode = BaseMaterial3D.BILLBOARD_PARTICLES
		m.albedo_color = Color(0.36, 0.33, 0.3)
		m.shading_mode = BaseMaterial3D.SHADING_MODE_PER_VERTEX
		m.roughness = 1.0
		var q := QuadMesh.new()
		q.size = Vector2(0.07, 0.07)
		q.material = m
		_dust_cache["grit_q"] = q
	var p := GPUParticles3D.new()
	p.amount = 28
	p.one_shot = true
	p.explosiveness = 0.95
	p.lifetime = 1.4
	p.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	p.visibility_aabb = AABB(Vector3(-8, -8, -8), Vector3(16, 12, 16))
	p.process_material = _dust_cache["grit_pm"]
	p.draw_pass_1 = _dust_cache["grit_q"]
	stage.add_child(p)
	p.global_position = at
	p.global_basis = Basis.looking_at(-out, Vector3.UP) if absf(out.y) < 0.9 else Basis()
	p.emitting = true
	get_tree().create_timer(p.lifetime + 0.5).timeout.connect(p.queue_free)


func _puff(p: Vector3, size: float) -> void:
	if headless:
		return
	var mi := MeshInstance3D.new()
	var sm := SphereMesh.new()
	sm.radius = 0.5
	sm.height = 1.0
	mi.mesh = sm
	mi.material_override = _dust_mat
	stage.add_child(mi)
	mi.global_position = p
	mi.scale = Vector3.ONE * size
	var tw := create_tween()
	tw.tween_property(mi, "scale", Vector3.ONE * size * 3.0, 1.2)
	tw.parallel().tween_property(mi, "position:y", p.y + 1.5, 1.2)
	tw.tween_callback(mi.queue_free)
