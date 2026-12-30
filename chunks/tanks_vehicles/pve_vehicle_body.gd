class_name PveVehicleBody
extends RigidBody3D
## The physical body of a PvE vehicle (2026-11-04, "enemy tanks are not respecting physics").
##
## Before this a vehicle was a kinematic CharacterBody3D: it stayed level on any slope, climbed
## whatever its 42 deg floor angle allowed at full speed, never slid, and nothing it hit could move
## it or be moved by its mass. Now it is a RigidBody3D with its library mass, a box hull, and
## ray-cast running gear:
##   - suspension: one spring-damper per road wheel (tracked: 5 per side; wheeled: 2 or 3 axles),
##     sagging SAG m under the vehicle's weight, so the hull pitches and rolls over the ground;
##   - traction: each contact pushes along the ground with at most MU x its load (a grip circle
##     shared with cornering), MU = tan(the spec's slope_deg), so a vehicle can't climb a slope
##     steeper than its spec, and slides back or sideways on one;
##   - engine: drive force capped at the spec's power / speed, so it slows on a climb;
##   - steering: tracked vehicles skid-steer (left and right tracks driven apart, the tracks scrub
##     sideways), wheeled ones steer their front axle to the spec's turn radius;
##   - static friction: while it stands, the contacts hold its weight on the slope (up to MU).
##   - collisions are Jolt's: other vehicles, wrecks, the player's truck and trees push back by mass.
## The PveUnit brain still decides where to go: it calls command(signed speed, heading) each tick,
## and copies this body's transform and velocity back (it keeps no collision of its own). Body
## contacts with trees go through forest.push_body (the trunk break rule), as the player's truck's do.

const RAY_MASK := 1 | 8 | 16             # ground and buildings, rubble/wrecks, felled logs
const SAG := 0.12                        # static spring compression (m)
const TRAVEL := 0.35                     # extra droop before a wheel leaves the ground (m)
const ZETA := 0.55                       # suspension damping ratio
const K_SPEED := 1.6                     # speed controller gain (1/s)
const ACC := {"wheeled": 2.5, "tracked": 1.8}         # m/s^2 at most, from the engine
const BRAKE := 5.0                       # m/s^2
const K_LAT := 6.0                       # how fast lateral slip is killed while gripping (1/s)
const K_HOLD := 4.0                      # standing still: longitudinal hold (1/s)
const ROLL := {"wheeled": 0.015, "tracked": 0.04}     # rolling resistance x load
const YAW_MAX := 0.7                     # tracked pivot rate (rad/s), ~40 deg/s
const K_YAW := 3.0
const TRACK_SCRUB := 0.6                 # tracks sliding sideways grip less than they drive

var unit: Node3D
var tracked := false
var pts: Array[Vector3] = []             # contact points, local, at ground level
var top := 1.0                           # ray start above the contact plane
var k_spring := 1.0
var c_damp := 1.0
var mu := 0.7
var power_w := 1.0e5
var gauge := 2.0
var wheelbase := 4.0
var max_steer := 0.5
var izz := 1.0
var cmd_v := 0.0
var cmd_yaw := 0.0
var cmd_on := false
var contacts := 0                        # wheels on the ground last tick
var slope_deg := 0.0                     # ground slope under it (deg)
## Read-only outputs for the visuals (game/modules/motion): each contact point's spring compression
## last tick (m; -TRAVEL when its ray found no ground) and the front axle's steer angle (rad, + = left).
var wheel_comp := PackedFloat32Array()
var steer_now := 0.0
var stats := {"max_slope_deg": 0.0, "airborne_s": 0.0, "slip_back_s": 0.0, "power_limited_s": 0.0, "grip_limited_s": 0.0}
var _q: PhysicsRayQueryParameters3D
var _synced := Transform3D()
var _placed := false                     # the first sync always sets it down on a clear spot


func setup(u: Node3D, st: Dictionary) -> void:
	unit = u
	name = "Body"
	top_level = true
	set_meta("pve_unit", u)
	var m_t := float(st.get("mass_t", 5.0))
	mass = m_t * 1000.0
	tracked = float(st.get("turn_radius_m", 0.0)) <= 0.01
	var length := float(st.get("length_m", 5.0))
	var width := float(st.get("width_m", 2.4))
	var h := float(st.get("height_m", 2.5))
	var clear := clampf(h * 0.16, 0.25, 0.55)
	var hull_h := clampf(minf(h, 2.8) * 0.72, 0.6, 2.4)
	# the hull: a box with its four vertical corners cut off (bumpers and hull corners are rounded
	# or angled; a square corner snags every trunk the hull turns past)
	var cs := CollisionShape3D.new()
	var hx := width * 0.5
	var hz := length * 0.5
	var ch := minf(0.45, minf(width, length) * 0.18)
	var foot := [Vector2(hx - ch, hz), Vector2(hx, hz - ch), Vector2(hx, -hz + ch), Vector2(hx - ch, -hz),
		Vector2(-hx + ch, -hz), Vector2(-hx, -hz + ch), Vector2(-hx, hz - ch), Vector2(-hx + ch, hz)]
	var pts3 := PackedVector3Array()
	for f in foot:
		pts3.append(Vector3(f.x, -hull_h * 0.5, f.y))
		pts3.append(Vector3(f.x, hull_h * 0.5, f.y))
	var hull_shape := ConvexPolygonShape3D.new()
	hull_shape.points = pts3
	cs.shape = hull_shape
	cs.position.y = clear + hull_h * 0.5
	add_child(cs)
	center_of_mass_mode = RigidBody3D.CENTER_OF_MASS_MODE_CUSTOM
	center_of_mass = Vector3(0, clear + hull_h * 0.35, 0)
	var pm := PhysicsMaterial.new()
	pm.friction = 0.15                     # hull scraping a trunk or a wall slides along it (wheels do the gripping)
	pm.rough = true
	physics_material_override = pm
	collision_layer = 32                     # PveUnit.LAYER: rounds and squad-mates see it as the unit
	collision_mask = 1 | 8 | 16 | 32
	contact_monitor = true
	max_contacts_reported = 6
	can_sleep = false
	angular_damp = 0.4
	mu = tan(deg_to_rad(clampf(float(st.get("slope_deg", 30.0)), 10.0, 45.0)))
	power_w = float(st.get("power_kw", m_t * 15.0)) * 1000.0 * 0.85
	gauge = maxf(width - 0.6, 1.0)
	wheelbase = length * 0.62
	max_steer = atan(wheelbase / maxf(float(st.get("turn_radius_m", 6.0)), 2.0)) if not tracked else 0.0
	izz = mass * (length * length + width * width) / 12.0
	var x := width * 0.5 - 0.3
	if tracked:
		for i in 5:
			var z := lerpf(-length * 0.4, length * 0.4, i / 4.0)
			pts.append(Vector3(x, 0, z))
			pts.append(Vector3(-x, 0, z))
	else:
		var axles: Array = [-length * 0.33, length * 0.33] if length < 6.5 else [-length * 0.36, length * 0.12, length * 0.36]
		for z in axles:
			pts.append(Vector3(x, 0, z))
			pts.append(Vector3(-x, 0, z))
	top = clear + 0.3
	wheel_comp.resize(pts.size())
	wheel_comp.fill(-TRAVEL)
	k_spring = mass * 9.81 / (pts.size() * SAG)
	c_damp = 2.0 * ZETA * sqrt(k_spring * mass / pts.size())
	_q = PhysicsRayQueryParameters3D.new()
	_q.collision_mask = RAY_MASK


func _ready() -> void:
	_q.exclude = [get_rid()]


## Where the brain wants to go: signed speed along the hull (m/s, - = reverse) and a heading (the
## PveUnit convention: forward = (-sin h, 0, -cos h)). on = false: brakes on, no drive.
func command(v: float, yaw: float, on := true) -> void:
	cmd_v = v
	cmd_yaw = yaw
	cmd_on = on


func heading() -> float:
	var f := -global_basis.z
	return atan2(-f.x, -f.z)


func forward_speed() -> float:
	return linear_velocity.dot(-global_basis.z)


## Put the body somewhere (spawn, a steering nudge, a test harness move), upright on that heading,
## on the nearest spot where its hull overlaps nothing: a hull set down through a trunk, a wall or
## another vehicle is thrown out of it by the solver at tens of m/s (the steering test's vehicles
## were launched 70 m/s at spawn before this).
func place(at: Vector3, yaw: float) -> void:
	var b := Basis(Vector3.UP, yaw)
	if is_inside_tree():
		at = _clear_spot(at, b)
	global_transform = Transform3D(b, at)
	linear_velocity = Vector3.ZERO
	angular_velocity = Vector3.ZERO
	_synced = global_transform


func _clear_spot(at: Vector3, b: Basis) -> Vector3:
	var cs := get_child(0) as CollisionShape3D
	if cs == null or cs.shape == null:
		return at
	var q := PhysicsShapeQueryParameters3D.new()
	q.shape = cs.shape
	q.collision_mask = 1 | 8 | 32
	q.exclude = [get_rid()]
	var space := get_world_3d().direct_space_state
	for ring in 6:
		var r := ring * 2.0
		for k in (1 if ring == 0 else 8):
			var a := TAU * k / 8.0
			# lifted 0.6 m: the ground under a long hull on a slope isn't an overlap that matters
			var p := at + Vector3(cos(a) * r, 0.6, sin(a) * r)
			q.transform = Transform3D(b, p + b * cs.position)
			if space.intersect_shape(q, 1).is_empty():
				stats["placed_off_m"] = r
				return p
	return at + Vector3(0, 0.6, 0)


func _physics_process(delta: float) -> void:
	_sync()
	if unit and unit.get("gone") == true and not freeze:
		freeze = true                                      # driven off and written back
		collision_layer = 0
		collision_mask = 0
	if freeze:
		return
	# sanity cap: nothing a vehicle meets should throw it faster than this (a solver kick out of an
	# overlap); falls keep their speed
	var vcap := maxf(float(unit.get("top_speed")) * 2.5 if unit else 30.0, 25.0)
	var hv := Vector3(linear_velocity.x, 0.0, linear_velocity.z)
	if hv.length() > vcap or linear_velocity.y > 12.0:
		linear_velocity = hv.limit_length(vcap) + Vector3(0, minf(linear_velocity.y, 12.0), 0)
		angular_velocity = angular_velocity.limit_length(2.0)
		stats["kicks_capped"] = stats.get("kicks_capped", 0) + 1
	var space := get_world_3d().direct_space_state
	var xf := global_transform
	var up := xf.basis.y
	var com := xf * center_of_mass
	var hits: Array = []
	var n_tot := 0.0
	var n_avg := Vector3.ZERO
	for i in pts.size():
		var p0 := xf * (pts[i] + Vector3(0, top, 0))
		_q.from = p0
		_q.to = p0 - up * (top + SAG + TRAVEL)
		var r := space.intersect_ray(_q)
		wheel_comp[i] = -TRAVEL
		if r.is_empty():
			continue
		var dist := p0.distance_to(r["position"])
		var comp := (top + SAG) - dist
		wheel_comp[i] = comp
		if comp <= 0.0:
			continue
		var at: Vector3 = r["position"]
		var rel_v := linear_velocity + angular_velocity.cross(at - com)
		var f := maxf(k_spring * comp - c_damp * rel_v.dot(up), 0.0)
		apply_force(up * f, at - xf.origin)
		hits.append({"i": i, "at": at, "n": r["normal"], "N": f, "side": signf(pts[i].x)})
		n_tot += f
		n_avg += (r["normal"] as Vector3)
	contacts = hits.size()
	if hits.is_empty():
		stats["airborne_s"] += delta
		return
	n_avg = n_avg.normalized()
	slope_deg = rad_to_deg(acos(clampf(n_avg.y, -1.0, 1.0)))
	stats["max_slope_deg"] = maxf(stats["max_slope_deg"], slope_deg)
	var fwd := -xf.basis.z
	var v_fwd := linear_velocity.dot(fwd)
	var g_vec := Vector3(0, -9.81 * mass, 0)
	# ---- what the drive asks for (whole vehicle), before grip
	var f_long := 0.0
	var holding := not cmd_on or (absf(cmd_v) < 0.05 and absf(v_fwd) < 0.6)
	if not holding:
		var kind := "tracked" if tracked else "wheeled"
		var a := clampf((cmd_v - v_fwd) * K_SPEED, -BRAKE, ACC[kind])
		f_long = a * mass - g_vec.dot(fwd)                 # plus what the slope takes
		var propulsive := signf(f_long) == signf(v_fwd) or absf(v_fwd) < 1.0
		if propulsive:
			var cap := power_w / maxf(absf(v_fwd), 1.0)
			if absf(f_long) > cap:
				f_long = signf(f_long) * cap
				stats["power_limited_s"] += delta
	# tracked: skid steering (tracks driven apart); wheeled: the front axle steers
	var f_diff := 0.0
	var steer := 0.0
	var yaw_err := wrapf(cmd_yaw - heading(), -PI, PI) if cmd_on else 0.0
	var reversing := cmd_v < -0.1 or (v_fwd < -0.5 and cmd_v <= 0.1)
	if tracked:
		var w_cmd := clampf(yaw_err * 1.8, -YAW_MAX, YAW_MAX) if cmd_on else 0.0
		var torque := izz * (w_cmd - angular_velocity.dot(up)) * K_YAW
		f_diff = 2.0 * torque / gauge
	else:
		steer = clampf(yaw_err * 2.0, -1.0, 1.0) * max_steer * (-1.0 if reversing else 1.0)
	steer_now = steer
	var grip_limited := false
	for h in hits:
		var share: float = h["N"] / maxf(n_tot, 1.0)
		var n: Vector3 = h["n"]
		var at: Vector3 = h["at"]
		var fw := (fwd - n * fwd.dot(n)).normalized()
		if steer != 0.0 and pts[h["i"]].z < 0.0:           # front axle (forward is -Z)
			fw = fw.rotated(n, steer)
		var rt := fw.cross(n)
		var rel_v := linear_velocity + angular_velocity.cross(at - com)
		var v_l := rel_v.dot(fw)
		var v_s := rel_v.dot(rt)
		var m_i := mass * share
		var fl := 0.0
		if holding:
			fl = -v_l * m_i * K_HOLD - share * g_vec.dot(fw)   # brakes: hold it on the slope
		else:
			fl = f_long * share
			if tracked:
				var side_n := 0.0
				for o in hits:
					if o["side"] == h["side"]:
						side_n += o["N"]
				fl += float(h["side"]) * 0.5 * f_diff * float(h["N"]) / maxf(side_n, 1.0)   # right track forward = turn left
			fl -= signf(v_l) * ROLL["tracked" if tracked else "wheeled"] * float(h["N"]) * clampf(absf(v_l), 0.0, 1.0)
		var fs := -v_s * m_i * K_LAT - share * g_vec.dot(rt)   # grip sideways, and hold against the side slope
		var lim: float = mu * float(h["N"])
		var lat_lim := lim * (TRACK_SCRUB if tracked else 1.0)
		# grip ellipse: drive along, grip across
		var e := sqrt(pow(fl / maxf(lim, 1.0), 2.0) + pow(fs / maxf(lat_lim, 1.0), 2.0))
		if e > 1.0:
			fl /= e
			fs /= e
			grip_limited = true
		apply_force(fw * fl + rt * fs, at - xf.origin)
	if grip_limited:
		stats["grip_limited_s"] += delta
	if cmd_on and cmd_v > 0.3 and v_fwd < -0.2:
		stats["slip_back_s"] += delta


## Sync the brain's node to the body (the last physics step's result), or move the body if
## something (the steering's nudge, a test harness) moved the node itself since the last sync.
## Runs at the top of this body's tick, after the unit's own (a parent processes first), so the
## brain always reads the body as of the last step.
func _sync() -> void:
	if unit == null or not unit.is_inside_tree():
		return
	var ut := unit.global_transform
	if not _placed or ut.origin.distance_to(_synced.origin) > 1.5:
		_placed = true
		var f := -ut.basis.z
		place(ut.origin, atan2(-f.x, -f.z))
		return
	_synced = global_transform
	unit.global_transform = _synced
	if unit is CharacterBody3D:
		(unit as CharacterBody3D).velocity = linear_velocity
