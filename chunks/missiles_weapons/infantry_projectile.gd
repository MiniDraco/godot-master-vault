class_name InfantryProjectile
extends Node3D
## A rocket or a thrown grenade in flight. Swept ray per tick (no physics body: cheap, no tunnelling).
## - rocket: flies straight at its launch speed (the booster burns out at the tube; we ignore its
##   small drop), explodes on contact through PilotArms.resolve() — the hit object takes it direct,
##   splash goes through PveWorld (units) and DestructionWorld (buildings);
## - grenade: ballistic, bounces (restitution 0.3, friction), explodes when its fuse runs out.
## A blast near the pilot hurts the pilot through PilotArms.hurt() (gear first).

const GRAVITY := 9.81
const MASK := 1 | 2 | 4 | 8 | 32

var arms: PilotArms
var spec: Dictionary
var vel := Vector3.ZERO
var kind := "rocket"
var fuse := 4.0
var age := 0.0
var done := false
var _mesh: Node3D
var _trail: GPUParticles3D


func setup(a: PilotArms, s: Dictionary, at: Vector3, v: Vector3, k: String) -> void:
	arms = a
	spec = s
	vel = v
	kind = k
	top_level = true
	position = at
	name = "infantry_" + k


func _ready() -> void:
	global_position = position
	var w := InfantryDB.weapon(str(spec.get("id", "")))
	_mesh = Node3D.new()
	add_child(_mesh)
	if kind == "grenade" and not w.is_empty():
		_mesh.add_child(InfantryModel.build(w, 1))
	else:
		var mi := MeshInstance3D.new()
		var cm := CylinderMesh.new()
		cm.top_radius = 0.02
		cm.bottom_radius = 0.044
		cm.height = 0.6
		mi.mesh = cm
		mi.rotation.x = -PI / 2
		mi.material_override = InfantryModel.mat("tan")
		_mesh.add_child(mi)
		var glow := MeshInstance3D.new()
		var sm := SphereMesh.new()
		sm.radius = 0.09
		sm.height = 0.18
		glow.mesh = sm
		var gm := StandardMaterial3D.new()
		gm.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
		gm.albedo_color = Color(1.0, 0.75, 0.35)
		glow.material_override = gm
		glow.position = Vector3(0, 0, 0.35)
		_mesh.add_child(glow)
	_face()


func _face() -> void:
	if vel.length() > 0.1 and kind == "rocket":
		look_at(global_position + vel, Vector3.UP if absf(vel.normalized().y) < 0.99 else Vector3.RIGHT)


func _physics_process(delta: float) -> void:
	if done:
		return
	age += delta
	var p0 := global_position
	if kind == "grenade":
		vel.y -= GRAVITY * delta
	var p1 := p0 + vel * delta
	var q := PhysicsRayQueryParameters3D.create(p0, p1, MASK)
	if arms and is_instance_valid(arms.pilot):
		q.exclude = [arms.pilot.get_rid()]
	var r := get_world_3d().direct_space_state.intersect_ray(q)
	if kind == "rocket":
		if not r.is_empty() or age > float(spec["range_m"]) * 1.5 / maxf(vel.length(), 1.0):
			_explode(p0, vel.normalized(), r)
			return
		global_position = p1
		_face()
		return
	# grenade
	if not r.is_empty():
		var n: Vector3 = r["normal"]
		vel = vel.bounce(n) * 0.3
		vel -= n * vel.dot(n) * 0.0
		vel = vel - (vel - n * vel.dot(n)) * 0.35          # friction on the surface
		global_position = r["position"] + n * 0.04
	else:
		global_position = p1
	rotate_x(delta * 6.0)
	if age >= fuse:
		_explode(global_position + Vector3(0, 0.3, 0), Vector3.DOWN, {})


func _explode(from: Vector3, dir: Vector3, r: Dictionary) -> void:
	done = true
	var at: Vector3 = from if r.is_empty() else r["position"]
	if arms and is_instance_valid(arms):
		# direct hit + splash (units) through the same round path as the guns
		if kind == "rocket":
			arms.resolve(spec, from - dir * 0.2, dir)
		else:
			arms.resolve(spec, at + Vector3(0, 0.3, 0), Vector3.DOWN)
		arms.events.append({"t": snappedf(arms.t, 0.01), "what": "blast", "kind": kind, "at": at.snapped(Vector3.ONE * 0.1)})
		arms._sound("explosion_medium", at)                      # _far picked by the bank by distance
		# the pilot inside the splash: the blast reaches them through their gear
		var pilot := arms.pilot
		if pilot and pilot.visible:
			var d := (pilot.global_position + Vector3(0, 0.9, 0)).distance_to(at)
			var rad := float(spec["splash_m"])
			if d < rad:
				var h := arms._health()
				if h and h.has_method("blast"):
					# PilotHealth's own blast rule (distance, cover, knock-back), the gear inside it
					h.blast(at, float(spec["damage_kJ"]), rad, float(spec["pen_mm"]), pilot)
					arms.events.append({"t": snappedf(arms.t, 0.01), "what": "hurt_blast", "d": snappedf(d, 0.1)})
				else:
					var share := lerpf(1.0, 0.25, d / rad)
					arms.hurt({"kj": float(spec["damage_kJ"]) * share, "pen_mm": float(spec["pen_mm"]), "type": "HE", "direct": false, "at": at})
		var dw = arms.main.get("destruction")
		if dw and dw.has_method("_flash"):
			dw._flash(at, 1.2 if kind == "rocket" else 0.8)
	queue_free()
