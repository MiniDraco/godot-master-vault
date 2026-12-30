# turret.gd — automated point defence.
#
# A capital ship's answer to fighters is not manoeuvre, it is volume denial. Each
# turret slews at a finite rate, only covers an arc, and fires a weak bolt — so
# a single mount is survivable and a broadside of them is not. Staying inside a
# capital's envelope has to be a decision the player makes, not a surprise.
#
# The mount aims with look_at, which points -Z at the target (measured,
# CONVENTIONS.md §3), and the barrels are modelled along -Z to match.
class_name Turret
extends Node3D

var team := 0
var host: Ship = null            # may be null for set-piece hulls
var targets: Array = []          # shared ships array
var bolt_parent: Node3D = null
var cooldown := 0.0
var rest_basis := Basis.IDENTITY
var mount: Node3D = null
var barrel_length := 3.0
var engaged := false


func setup(team_: int, targets_: Array, bolt_parent_: Node3D) -> void:
	team = team_
	targets = targets_
	bolt_parent = bolt_parent_
	rest_basis = transform.basis
	mount = get_node_or_null("Mount")


func _physics_process(delta: float) -> void:
	cooldown = maxf(0.0, cooldown - delta)
	if mount == null:
		return

	var tgt := _pick_target()
	engaged = tgt != null
	if tgt == null:
		# Return to rest heading rather than freezing mid-slew — a parked turret
		# that stays aimed at nothing looks broken.
		mount.transform.basis = mount.transform.basis.slerp(Basis.IDENTITY,
				clampf(delta * 1.5, 0.0, 1.0)).orthonormalized()
		return

	var aim := Targeting.firing_solution(mount.global_position, Vector3.ZERO,
			tgt.global_position, tgt.velocity, Sim.BOLT_SPEED)
	var to_aim := aim - mount.global_position
	if to_aim.length_squared() < 0.001:
		return

	# Slew at a finite rate. The traverse limit is what makes a fast, close pass
	# a genuine counter to point defence.
	var want := Basis.looking_at(to_aim.normalized(), global_transform.basis.y)
	var want_local := global_transform.basis.inverse() * want
	var step: float = clampf(deg_to_rad(Sim.PD_TRAVERSE) * delta, 0.0, 1.0)
	mount.transform.basis = mount.transform.basis.slerp(
			want_local, minf(step * 4.0, 1.0)).orthonormalized()

	# Only shoot when actually pointing at it.
	var muzzle_dir := -mount.global_transform.basis.z
	if muzzle_dir.angle_to(to_aim.normalized()) > deg_to_rad(6.0):
		return
	if cooldown > 0.0:
		return

	var muzzle := mount.global_position + muzzle_dir * barrel_length
	var scatter := Vector3(
		randf_range(-1, 1), randf_range(-1, 1), randf_range(-1, 1)) * Sim.PD_LEAD_ERROR
	var dir := ((aim + scatter) - muzzle).normalized()
	var b := Bolt.spawn(bolt_parent, muzzle, dir, Vector3.ZERO, team, targets, host)
	b.damage = Sim.PD_DAMAGE
	cooldown = Sim.PD_INTERVAL


func _pick_target() -> Ship:
	var best: Ship = null
	var best_d := Sim.PD_RANGE
	for t in targets:
		var s := t as Ship
		if s == null or not s.alive or s.team == team:
			continue
		var d := mount.global_position.distance_to(s.global_position)
		if d > best_d:
			continue
		# Arc limit: a hull-mounted turret cannot shoot through its own ship.
		# The Turret node itself never rotates — only its Mount does — so the
		# node's own basis IS the rest heading.
		var to := (s.global_position - mount.global_position).normalized()
		var rest_dir := -global_transform.basis.z
		if rest_dir.angle_to(to) > deg_to_rad(Sim.PD_ARC):
			continue
		best_d = d
		best = s
	return best
