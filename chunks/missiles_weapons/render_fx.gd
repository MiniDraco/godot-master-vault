class_name RenderFX
extends Node3D
## Light effects: muzzle flashes, impact sparks + dust, smoke, and flares (launched parachute
## flares and ground hand flares). Every effect is a short-lived node under this one; the lights
## are unshadowed OmniLight3Ds (Forward+ clusters them, so dozens cost little), capped at
## `max_lights` so a long burst can't flood the cluster.
##
## Colours are palette colours: CRT Amber muzzle light, Hazard Yellow sparks, Regime Red /
## CRT Amber / Plate White flares, Panel Grey / Plate White smoke.

const AMBER := Color("f2a33a")
const SPARK := Color("d9a21b")
const RED := Color("b3261e")
const WHITE := Color("d9d6cc")
const SMOKE := Color("7d8389")
const SPRITE := preload("res://modules/render/shaders/fx_sprite.gdshader")

@export var max_lights := 24
var lights := 0
var _tex := {}
var _cache := {}                           # materials / meshes / process materials, made once per look


# ---- muzzle flash --------------------------------------------------------------------------
## pos: muzzle; dir: firing direction; size: 1 = small autocannon.
func muzzle_flash(pos: Vector3, dir: Vector3, size := 1.0) -> void:
	var root := _fx_root(pos, 0.12)
	_light(root, AMBER, 9.0 * size, 9.0 * size, 0.07)
	var flash := _sprite(root, "star", AMBER, 7.0, 0.9 * size)
	flash.position = dir * 0.35 * size
	var core := _sprite(root, "radial", Color(1.0, 0.85, 0.6), 10.0, 0.45 * size)
	core.position = dir * 0.15 * size
	var tw := create_tween()
	tw.tween_property(flash, "scale", Vector3.ONE * 0.2, 0.06)
	tw.parallel().tween_property(core, "scale", Vector3.ONE * 0.3, 0.05)
	_burst(root, "sparks", 10, dir, 18.0, 0.18, SPARK, 0.035 * size)
	_smoke(root, dir, 4, 0.9 * size, 1.2, 0.3)


## Round hitting a surface: sparks off the normal, a flash of light, a dust/smoke puff.
func impact(pos: Vector3, normal: Vector3, size := 1.0) -> void:
	var root := _fx_root(pos + normal * 0.1, 1.6)
	_light(root, SPARK, 4.0 * size, 5.0 * size, 0.06)
	_sprite(root, "radial", Color(1.0, 0.8, 0.5), 6.0, 0.5 * size)
	_burst(root, "sparks", 24, normal, 14.0, 0.5, SPARK, 0.03 * size)
	_smoke(root, normal, 6, 1.4 * size, 1.5, 0.6)


# ---- flares ---------------------------------------------------------------------------------
## Parachute flare: fired up from `pos`, burns `burn_s` while it drifts down, lighting a wide area.
func launch_flare(pos: Vector3, color := WHITE, burn_s := 40.0, apex_m := 160.0) -> Node3D:
	var f := Flare.new()
	f.fx = self
	f.color = color
	f.burn_s = burn_s
	f.velocity = Vector3(randf_range(-4, 4), sqrt(2.0 * 9.81 * apex_m), randf_range(-4, 4))
	f.range_m = 260.0
	f.energy = 10.0
	f.parachute = true
	add_child(f)
	f.global_position = pos
	return f


## Hand flare dropped on the ground: a sputtering red light and a smoke plume.
func ground_flare(pos: Vector3, color := RED, burn_s := 90.0) -> Node3D:
	var f := Flare.new()
	f.fx = self
	f.color = color
	f.burn_s = burn_s
	f.range_m = 22.0
	f.energy = 4.0
	add_child(f)
	f.global_position = pos + Vector3(0, 0.08, 0)
	return f


class Flare extends Node3D:
	var fx: RenderFX
	var color := Color.WHITE
	var burn_s := 40.0
	var velocity := Vector3.ZERO
	var parachute := false
	var range_m := 20.0
	var energy := 4.0
	var light: OmniLight3D
	var t := 0.0
	var _noise := FastNoiseLite.new()

	func _ready() -> void:
		light = OmniLight3D.new()
		light.light_color = color
		light.omni_range = range_m
		light.omni_attenuation = 0.9
		light.light_energy = energy
		light.light_specular = 0.3
		add_child(light)
		fx.lights += 1
		fx._sprite(self, "radial", color.lerp(Color.WHITE, 0.5), 12.0, 0.9 if parachute else 0.5)
		fx._sprite(self, "star", color, 3.0, 2.6 if parachute else 1.4)
		var trail := fx._smoke(self, Vector3.UP, 0, 1.6, 3.0 if parachute else 6.0, 0.0)
		trail.amount = 24
		trail.one_shot = false
		trail.lifetime = 4.0 if parachute else 7.0
		trail.local_coords = false
		trail.emitting = true
		_noise.frequency = 6.0

	func _process(delta: float) -> void:
		t += delta
		if parachute:
			if velocity.y > -3.0:
				velocity.y -= 9.81 * delta
			else:
				velocity.y = -3.0
				velocity.x = 1.5 * sin(t * 0.7)
				velocity.z = 1.0 * cos(t * 0.5)
			global_position += velocity * delta
		var life := clampf((burn_s - t) / 3.0, 0.0, 1.0)              # gutters out over the last 3 s
		light.light_energy = energy * life * (0.82 + 0.18 * _noise.get_noise_1d(t * 10.0))
		if t >= burn_s:
			fx.lights -= 1
			queue_free()


# ---- building blocks --------------------------------------------------------------------------
func _fx_root(pos: Vector3, life: float) -> Node3D:
	var n := Node3D.new()
	add_child(n)
	n.global_position = pos
	get_tree().create_timer(life + 2.5).timeout.connect(n.queue_free)
	return n


func _light(parent: Node3D, color: Color, energy: float, range_m: float, life: float) -> void:
	if lights >= max_lights:
		return
	var l := OmniLight3D.new()
	l.light_color = color
	l.light_energy = energy
	l.omni_range = range_m
	l.omni_attenuation = 1.2
	parent.add_child(l)
	lights += 1
	var tw := create_tween()
	tw.tween_property(l, "light_energy", 0.0, life).set_ease(Tween.EASE_OUT)
	tw.tween_callback(func(): lights -= 1; l.queue_free())


func _sprite(parent: Node3D, tex: String, color: Color, energy: float, size: float) -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	mi.mesh = _cached("quad|%.2f" % size, func():
		var q := QuadMesh.new()
		q.size = Vector2(size, size)
		return q)
	mi.material_override = _cached("sprite|%s|%s|%.1f" % [tex, color.to_html(), energy], func():
		var m := ShaderMaterial.new()
		m.shader = SPRITE
		m.set_shader_parameter("tex", _texture(tex))
		m.set_shader_parameter("color", color)
		m.set_shader_parameter("energy", energy)
		m.set_shader_parameter("billboard", true)
		return m)
	mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	parent.add_child(mi)
	return mi


## Velocity-stretched additive streaks.
func _burst(parent: Node3D, tex: String, n: int, dir: Vector3, speed: float, life: float, color: Color, width: float) -> GPUParticles3D:
	var p := GPUParticles3D.new()
	p.amount = n
	p.one_shot = true
	p.explosiveness = 0.95
	p.lifetime = life
	p.transform_align = GPUParticles3D.TRANSFORM_ALIGN_Z_BILLBOARD_Y_TO_VELOCITY
	p.process_material = _cached("burst_pm|%.1f" % speed, func(): return _burst_pm(speed))
	p.draw_pass_1 = _cached("burst_mesh|%s|%s|%.3f" % [tex, color.to_html(), width], func(): return _burst_mesh(tex, color, width))
	p.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	p.visibility_aabb = AABB(Vector3(-8, -8, -8), Vector3(16, 16, 16))
	parent.add_child(p)
	if dir.length() > 0.01:
		p.global_basis = Basis.looking_at(dir, Vector3.UP if absf(dir.normalized().y) < 0.99 else Vector3.RIGHT)
	p.emitting = true
	return p


func _burst_pm(speed: float) -> ParticleProcessMaterial:
	var pm := ParticleProcessMaterial.new()
	pm.direction = Vector3(0, 0, -1)
	pm.spread = 35.0
	pm.initial_velocity_min = speed * 0.5
	pm.initial_velocity_max = speed
	pm.gravity = Vector3(0, -9.8, 0)
	pm.damping_min = 2.0
	pm.damping_max = 6.0
	pm.scale_min = 0.6
	pm.scale_max = 1.2
	var fade := Gradient.new()
	fade.set_color(0, Color(1, 1, 1, 1))
	fade.set_color(1, Color(1, 0.4, 0.1, 0))
	var gt := GradientTexture1D.new()
	gt.gradient = fade
	pm.color_ramp = gt
	return pm


func _burst_mesh(tex: String, color: Color, width: float) -> QuadMesh:
	var q := QuadMesh.new()
	q.size = Vector2(width, width * 14.0)
	var m := ShaderMaterial.new()
	m.shader = SPRITE
	m.set_shader_parameter("tex", _texture(tex))
	m.set_shader_parameter("color", color)
	m.set_shader_parameter("energy", 6.0)
	m.set_shader_parameter("billboard", false)
	q.material = m
	return q


## Lit, alpha-blended billboard smoke (soft against the ground).
func _smoke(parent: Node3D, dir: Vector3, n: int, size: float, life: float, speed: float) -> GPUParticles3D:
	var p := GPUParticles3D.new()
	p.amount = maxi(n, 1)
	p.one_shot = n > 0
	p.explosiveness = 0.8 if n > 0 else 0.0
	p.lifetime = life
	var d := dir.normalized() if dir.length() > 0.01 else Vector3.UP
	p.process_material = _cached("smoke_pm|%s|%.2f" % [d.snappedf(0.25), speed], func(): return _smoke_pm(d, speed))
	p.draw_pass_1 = _cached("smoke_mesh|%.2f" % size, func(): return _smoke_mesh(size))
	p.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	p.visibility_aabb = AABB(Vector3(-10, -2, -10), Vector3(20, 30, 20))
	parent.add_child(p)
	p.emitting = true
	return p


func _smoke_pm(dir: Vector3, speed: float) -> ParticleProcessMaterial:
	var pm := ParticleProcessMaterial.new()
	pm.direction = dir
	pm.spread = 25.0
	pm.initial_velocity_min = speed * 0.5
	pm.initial_velocity_max = speed + 0.3
	pm.gravity = Vector3(0.3, 0.6, 0.0)                     # warm smoke rises, a light breeze
	pm.damping_min = 0.5
	pm.damping_max = 1.0
	pm.angle_min = -180.0
	pm.angle_max = 180.0
	pm.scale_min = 0.6
	pm.scale_max = 1.0
	var grow := Curve.new()
	grow.add_point(Vector2(0, 0.3))
	grow.add_point(Vector2(1, 1.6))
	var ct := CurveTexture.new()
	ct.curve = grow
	pm.scale_curve = ct
	var fade := Gradient.new()
	fade.set_color(0, Color(1, 1, 1, 0.55))
	fade.set_color(1, Color(1, 1, 1, 0.0))
	var gt := GradientTexture1D.new()
	gt.gradient = fade
	pm.color_ramp = gt
	return pm


func _smoke_mesh(size: float) -> QuadMesh:
	var q := QuadMesh.new()
	q.size = Vector2(size, size)
	var m := StandardMaterial3D.new()
	m.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	m.billboard_mode = BaseMaterial3D.BILLBOARD_PARTICLES
	m.vertex_color_use_as_albedo = true
	m.albedo_color = SMOKE.lerp(WHITE, 0.4)
	m.albedo_texture = _texture("puff")
	m.proximity_fade_enabled = true
	m.proximity_fade_distance = 0.6
	m.roughness = 1.0
	m.shading_mode = BaseMaterial3D.SHADING_MODE_PER_VERTEX
	q.material = m
	return q


func _cached(key: String, make: Callable) -> Resource:
	if not _cache.has(key):
		_cache[key] = make.call()
	return _cache[key]


## Procedural sprite textures, made once.
func _texture(kind: String) -> Texture2D:
	if _tex.has(kind):
		return _tex[kind]
	var s := 64
	var img := Image.create(s, s, false, Image.FORMAT_RGBA8)
	var noise := FastNoiseLite.new()
	noise.frequency = 0.09
	noise.seed = 7
	for y in s:
		for x in s:
			var u := (x + 0.5) / s * 2.0 - 1.0
			var v := (y + 0.5) / s * 2.0 - 1.0
			var r := sqrt(u * u + v * v)
			var a := 0.0
			match kind:
				"radial":
					a = pow(clampf(1.0 - r, 0.0, 1.0), 2.2)
				"star":
					var ang := atan2(v, u)
					var rays := pow(absf(cos(ang * 3.0)), 18.0) * clampf(1.0 - r, 0.0, 1.0)
					a = clampf(pow(clampf(1.0 - r * 1.6, 0.0, 1.0), 2.0) + rays * 0.9, 0.0, 1.0)
				"streak":
					a = pow(clampf(1.0 - absf(u), 0.0, 1.0), 2.0) * clampf(1.0 - absf(v), 0.0, 1.0)
				"puff":
					a = clampf(1.0 - r, 0.0, 1.0)
					a = pow(a, 1.5) * clampf(0.55 + 0.6 * noise.get_noise_2d(x, y), 0.0, 1.0)
			img.set_pixel(x, y, Color(1, 1, 1, a))
	img.generate_mipmaps()
	_tex[kind] = ImageTexture.create_from_image(img)
	return _tex[kind]
