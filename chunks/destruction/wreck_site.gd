class_name WreckSite
extends Node3D
## A downed mech you can strip in the field: destruction/'s Mech (the GLB with one hit box per
## part and MachineDamage) for the body, and ServiceRules (the mechanics/ port) for what may come
## off, in what order, with which tools and lifts. Both read the SAME per-part dictionaries
## (structure, armour, ring, bolts, comps): the wreck state is seeded with rules.js wreck(), and
## weapon hits on the wreck change what the bench later sees.
##
## The verb: a machine's tool point near a part -> plan() -> start() runs the plan's steps on a
## clock -> the part (and its subtree) leaves the wreck as a RigidBody3D in group "cargo", which
## is exactly what the Ox loader's grip and crane hook pick up (controls/loader.gd).

signal stripped(slot: String, body: RigidBody3D, plan: Dictionary)

const LOC := "field"
## Lifts on hand at the wreck: rules.js's field list minus the wrecker crane, which waits on the
## pad (the wreck sits on scree wheels cannot reach; demo-map pois.geojson).
const LIFTS := [
	{"id": "crew", "name": "Two-man carry", "cap_t": 0.09},
	{"id": "suit", "name": "Grandad's suit (restored)", "cap_t": 0.199},
	{"id": "ox", "name": "Ox loader crane (rear pick)", "cap_t": 0.462},
]
const SECONDS_PER_MIN := 0.5          # game clock: one planned minute of work = this many seconds

var world: DestructionWorld
var body: Mech
var mech: Dictionary                  # ServiceRules mech, inst dicts shared with body.dmg.parts
var faults: Array = []
var job := {}                         # {slot, plan, t, total, step}
var salvage: Array = []               # {slot, id, mass_t, condition, value, minutes}


func setup(dw: DestructionWorld, key: String, glb_path: String, dmg_path: String, svc_path: String,
		catalog: Dictionary, seed: int) -> void:
	world = dw
	name = "Wreck_" + key
	body = dw.add_mech(key, glb_path, dmg_path, seed, Color("6f7a5e"))
	var rec: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(svc_path))
	var r := ServiceRules.Mulberry.new(seed)
	mech = ServiceRules.make_mech(rec, catalog, r.next)
	for nm in mech["slots"]:
		var s: Dictionary = mech["slots"][nm]
		if not body.dmg.parts.has(nm):
			continue
		var shared: Dictionary = body.dmg.parts[nm]      # destruction's state IS the instance
		shared["part"] = s["inst"]["part"]
		shared["cls"] = mech["cls"]
		shared["uid"] = s["inst"]["uid"]
		s["inst"] = shared
	faults = ServiceRules.wreck(mech, 3)                 # the Paladin 3 night-raid state


## Lay the body face-down at `pos` heading `heading_deg` (map convention, 0 = north, clockwise),
## then sink it so its lowest point sits `bury` m under the ground sampled by `ground`.
func lay(pos: Vector3, heading_deg: float, ground: Callable, bury := 0.4) -> void:
	var yaw := Basis(Vector3.UP, deg_to_rad(180.0 - heading_deg))   # library mechs face +Z
	body.global_transform = Transform3D(yaw * Basis(Vector3.RIGHT, deg_to_rad(90.0)), pos)
	var lo := INF
	var under := -INF
	for k in body.part_node:
		var mi: MeshInstance3D = body.part_node[k]
		var ab: AABB = mi.global_transform * mi.get_aabb()
		lo = minf(lo, ab.position.y)
		for c in [ab.get_center(), ab.position, ab.end]:
			under = maxf(under, ground.call(c.x, c.z))
	body.global_position.y += (under - bury) - lo


## The attached part whose hit box is nearest `p` (within `reach` m), or "". Hit boxes overlap
## where an attachment sits on its host, so on a near-tie (15 cm) the lighter part wins: a hand
## on a hip gun means the gun, not the 12 t hip plate under it.
func part_near(p: Vector3, reach := 2.5) -> String:
	return part_near_any([p], reach)


## Same rule over several points (both of a machine's hands): the nearest part to any of them.
func part_near_any(points: Array, reach := 2.5) -> String:
	var near := {}
	var dmin := reach
	for k in body.part_node:
		if not body.dmg.parts[k]["attached"] or mech["slots"][k]["inst"] == null:
			continue
		var d := INF
		for p in points:
			d = minf(d, _dist_to_part(k, p))
		if d < reach:
			near[k] = d
			dmin = minf(dmin, d)
	var best := ""
	var bm := INF
	for k in near:
		var m := ServiceRules.inst_mass(mech["slots"][k]["inst"])
		if near[k] <= dmin + 0.15 and m < bm:
			bm = m
			best = k
	return best


## Where a hand should go to work on `slot`: the point of its box nearest `from`, 10 cm in.
func grab_point(slot: String, from: Vector3) -> Vector3:
	var mi: MeshInstance3D = body.part_node[slot]
	var ab := mi.get_aabb()
	var local := mi.global_transform.affine_inverse() * from
	var q := local.clamp(ab.position, ab.end)
	q = q.lerp(ab.get_center(), clampf(0.1 / maxf(q.distance_to(ab.get_center()), 0.01), 0.0, 1.0))
	return mi.global_transform * q


func _dist_to_part(k: String, p: Vector3) -> float:
	var mi: MeshInstance3D = body.part_node[k]
	var local := mi.global_transform.affine_inverse() * p
	var ab := mi.get_aabb()
	var q := local.clamp(ab.position, ab.end)
	return (mi.global_transform * q).distance_to(p)


func plan(slot: String) -> Dictionary:
	return ServiceRules.removal_plan(mech, slot, LOC, false, LIFTS)


## One line for the HUD: what pressing the verb would do here.
func describe(slot: String) -> String:
	if slot == "":
		return ""
	var p := plan(slot)
	var inst: Dictionary = mech["slots"][slot]["inst"]
	var head := "%s (%s, %.2f t, cond %s)" % [slot, inst["part"]["id"], ServiceRules.inst_mass(inst), ServiceRules.pct(ServiceRules.condition(inst))]
	if not p["blockers"].is_empty():
		return head + ": remove first " + ", ".join(p["blockers"])
	if not p["refuse"].is_empty():
		return head + ": " + "; ".join(p["refuse"])
	return head + ": " + " -> ".join(p["steps"].map(func(s): return "%s (%d min)" % [s["text"], s["min"]]))


func start(slot: String) -> bool:
	if not job.is_empty() or slot == "":
		return false
	var p := plan(slot)
	if not p["ok"]:
		return false
	job = {"slot": slot, "plan": p, "t": 0.0, "total": maxf(p["minutes"] * SECONDS_PER_MIN, 0.5), "step": ""}
	return true


func _physics_process(delta: float) -> void:
	if job.is_empty():
		return
	job["t"] += delta
	var m: float = job["t"] / SECONDS_PER_MIN
	var acc := 0.0
	for s in job["plan"]["steps"]:
		acc += s["min"]
		if m < acc:
			job["step"] = s["text"]
			break
	if job["t"] >= job["total"]:
		_finish()


func progress() -> String:
	if job.is_empty():
		return ""
	return "%s: %s  [%d%%]" % [job["slot"], job["step"], int(100.0 * job["t"] / job["total"])]


## The plan is done: the part (and anything riding on it) comes off as one cargo body.
func _finish() -> void:
	var p: Dictionary = job["plan"]
	var slot: String = job["slot"]
	job = {}
	var removed := ServiceRules.remove(mech, p)
	var node: MeshInstance3D = body.part_node[slot]
	var ab: AABB = node.global_transform * node.get_aabb()
	var rb := RigidBody3D.new()
	rb.name = "salvage_" + slot
	world.stage.add_child(rb)
	rb.global_position = ab.get_center()
	for k in removed:
		body.dmg.parts[k]["attached"] = false
	node.reparent(rb, true)
	var cs := CollisionShape3D.new()
	var bx := BoxShape3D.new()
	bx.size = node.get_aabb().size * 0.9
	cs.shape = bx
	rb.add_child(cs)
	cs.global_transform = node.global_transform * Transform3D(Basis(), node.get_aabb().get_center())
	var hb: StaticBody3D = body.hitbox.get(slot)
	if hb:
		hb.collision_layer = 0
	rb.mass = maxf(p["mass"] * 1000.0, 20.0)
	rb.freeze = true                     # the plan's last step holds it on the lift until a hand takes it
	rb.add_to_group("cargo")
	rb.set_meta("salvage", slot)
	var inst: Dictionary = mech["slots"][slot]["removed_inst"]
	var row := {"slot": slot, "id": inst["part"]["id"], "mass_t": snappedf(p["mass"], 0.001),
		"condition": ServiceRules.condition(inst), "value": ServiceRules.part_value(inst), "minutes": p["minutes"],
		"steps": p["steps"].map(func(s): return s["text"]), "lift": p["lift"]["name"] if p["lift"] else ""}
	salvage.append(row)
	stripped.emit(slot, rb, p)


func readiness() -> Dictionary:
	return ServiceRules.readiness(mech)
