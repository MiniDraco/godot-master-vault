class_name ShipSentryTurret
extends Node3D

# Security [SEC] Deployable Automated Sentry Turret (Aliens UA 571-C inspired!)
# Scans for nearby ShipIntruder nodes and auto-fires pulse bursts with ammo tracking.

@export var range_m: float = 18.0
@export var damage_per_burst: float = 20.0
@export var ammo: int = 40

var _fire_cd: float = 0.0
var _head: Node3D = null
var _status_lbl: Label3D = null

func _ready() -> void:
	add_to_group("turrets")
	# Tripod + gun head
	ShipRoomFurnisher._make_box(self, Vector3(0.0, 0.35, 0.0), Vector3(0.45, 0.70, 0.45), Color(0.24, 0.28, 0.32), false, 0.0, Vector3.ZERO, "dos_bulkhead_steel.png")
	_head = Node3D.new()
	_head.position = Vector3(0.0, 0.85, 0.0)
	add_child(_head)
	ShipRoomFurnisher._make_box(_head, Vector3(0.0, 0.0, 0.0), Vector3(0.32, 0.26, 0.65), Color(0.20, 0.24, 0.28), false, 0.0, Vector3.ZERO, "dos_hazard_yellow.png")
	ShipRoomFurnisher._make_box(_head, Vector3(0.0, 0.04, -0.45), Vector3(0.08, 0.08, 0.45), Color(0.95, 0.26, 0.20), true, 3.2, Vector3.ZERO, "")
	_status_lbl = Label3D.new()
	_status_lbl.position = Vector3(0.0, 1.35, 0.0)
	_status_lbl.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	_status_lbl.pixel_size = 0.0032
	_status_lbl.modulate = Color(0.35, 1.0, 0.60)
	_status_lbl.text = "SENTRY TURRET [%d]" % ammo
	add_child(_status_lbl)

func _physics_process(delta: float) -> void:
	if ammo <= 0:
		return
	_fire_cd = maxf(0.0, _fire_cd - delta)
	if _fire_cd > 0.0:
		return
	var target: ShipIntruder = _find_nearest_intruder()
	if target != null:
		fire_at_intruder(target)

func fire_at_intruder(target: ShipIntruder) -> bool:
	if target == null or not target.is_alive or ammo <= 0:
		return false
	ammo -= 1
	_fire_cd = 0.45
	if _head != null:
		_head.look_at(target.global_position + Vector3(0.0, 1.0, 0.0), Vector3.UP)
	if has_node("/root/ShipAudioFX"):
		get_node("/root/ShipAudioFX").play_sfx("turret_fire")
	ShipFXParticles.spawn_burst(self, global_position + Vector3(0.0, 0.85, 0.0), "sparks", 0.25)
	target.take_damage(damage_per_burst)
	if _status_lbl != null:
		_status_lbl.text = "SENTRY TURRET [%d]" % ammo
	return true

func _find_nearest_intruder() -> ShipIntruder:
	var best: ShipIntruder = null
	var best_d: float = range_m
	for n: Node in get_tree().get_nodes_in_group("intruders"):
		if n is ShipIntruder and (n as ShipIntruder).is_alive:
			var d: float = global_position.distance_to((n as Node3D).global_position)
			if d < best_d:
				best_d = d
				best = n as ShipIntruder
	return best
