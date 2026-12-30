class_name MachineParts
extends Node
## Per-part health, typed damage and drawbacks for a machine the player sits in (mech, power
## suit, loader, truck). Child node "Parts" of the machine; the PartPanel HUD reads it.
##
## State is one dict per physical PIECE (a GLB part node, or a named section of a vehicle), the
## same dict the servicing rules and destruction's MachineDamage use (structure, armour, cap,
## ring, bolts, comps, attached, destroyed), plus region, part_id, res, radar, hits, last_hit.
## Crafting harvests pieces; the garage turns the same fields into faults (notes: parts-damage.md).
##
## A REGION is a view over its pieces. What kills the machine is unchanged: the PveHull the slice
## already used (torso / body = hull condition, reactor / engine = hull engine system, cockpit /
## cab = crew). Limbs, head, wheels and the fuel tank get their own pools, a share of the hull's
## structure, so they can be crippled long before the machine dies. Every hit still lands on the
## hull exactly as before, after the struck piece's resistance to the damage type.
##
##   var parts := MachineParts.fit(mech, "mech", hull, "small_patchwork_biped")
##   parts.hit(spec, kj, hit_point, round_dir)     # -> {region, piece, type, resisted, hull}
##   parts.health("leg_L"); parts.effect("leg_L")  # 0..1, "SPEED -38%"

signal part_hit(region: String, info: Dictionary)
signal crippled(region: String)

const RES_PATH := "res://modules/regions/data/part_res.json"
const CRIPPLED := 0.25

const REGIONS := {
	"mech": ["head", "torso", "reactor", "cockpit", "arm_L", "arm_R", "leg_L", "leg_R"],
	"suit": ["head", "torso", "pack", "arm_L", "arm_R", "legs"],
	"loader": ["cab", "mast", "engine", "arm_L", "arm_R", "legs"],
	"truck": ["cab", "engine", "drive", "body", "fuel"],
}
const LABEL := {"head": "SENSORS", "torso": "TORSO", "reactor": "REACTOR", "cockpit": "COCKPIT",
	"arm_L": "L ARM", "arm_R": "R ARM", "leg_L": "L LEG", "leg_R": "R LEG", "legs": "LEGS",
	"pack": "POWER PACK", "cab": "CAB", "mast": "FRAME", "engine": "ENGINE", "drive": "WHEELS",
	"body": "BODY", "fuel": "FUEL TANK"}
## what each region IS in hull terms: "hull" = hull condition, "engine"/"crew" = hull systems,
## anything else = its own pool of SHARE x hull structure
const CORE := {"torso": "hull", "body": "hull", "mast": "hull", "reactor": "engine", "engine": "engine",
	"pack": "engine", "cockpit": "crew", "cab": "crew"}
const SHARE := {"head": 0.08, "arm_L": 0.12, "arm_R": 0.12, "leg_L": 0.16, "leg_R": 0.16, "legs": 0.25,
	"drive": 0.2, "fuel": 0.12}
## chance a round with no hit point lands on each region (rough frontal areas)
const AREA := {"head": 0.05, "torso": 0.38, "arm_L": 0.1, "arm_R": 0.1, "leg_L": 0.135, "leg_R": 0.135,
	"legs": 0.25, "pack": 0.07, "cab": 0.25, "mast": 0.3, "engine": 0.15, "drive": 0.15, "body": 0.4, "fuel": 0.05}
## where in its region a piece sits (share of the region pool, and of hits on it)
const SLOT_W := {"upper_arm": 0.4, "lower_arm": 0.35, "hand": 0.25, "thigh": 0.45, "calf": 0.4, "foot": 0.15,
	"head": 1.0, "upper_torso": 0.6, "hip_plate": 0.3, "attachment": 0.1}
## machines without library parts: one maker's values for all their sections (parts/manifest makers)
const MAKER_OF := {"suit": "old_regime", "loader": "industrial", "truck": "civilian"}
const CIVILIAN := {"res": {"kinetic": 0.0, "heat": 0.0, "emp": 0.0, "explosive": 0.0}, "radar": 1.0}

var kind := "mech"
var machine: Node
var hull: PveHull
var mass_t := 8.0
var pieces := {}               # piece name -> shared state dict
var regions := {}              # region -> {pieces: [names], w: {name: weight}}
var flash := {}                # region -> seconds of hit highlight left
var emp_t := 0.0               # seconds of EMP power dip left
var last := {}                 # the last hit's result
var log: Array = []
var base := {}                 # the machine's tuning values before drawbacks
var _was_crippled := {}
var _t := 0.0
var _brown_t := 0.0
static var _res_cache := {}


## Make and attach a Parts node. `sample`: parts/samples name (which library part each piece is).
static func fit(m: Node, kind_: String, h: PveHull, sample := "", mass := 0.0) -> MachineParts:
	var mp := MachineParts.new()
	mp.name = "Parts"
	mp.kind = kind_
	mp.machine = m
	mp.hull = h
	mp.mass_t = mass if mass > 0.0 else (h.mass_t if h.profile == "vehicle" else 8.0)
	mp._build(sample)
	m.add_child(mp)
	return mp


static func library() -> Dictionary:
	if _res_cache.is_empty() and FileAccess.file_exists(RES_PATH):
		_res_cache = JSON.parse_string(FileAccess.get_file_as_string(RES_PATH))
	return _res_cache


static func region_of_piece(piece: String) -> String:
	var side := piece.right(2) if piece.ends_with("_L") or piece.ends_with("_R") else ""
	if piece == "head":
		return "head"
	if piece.begins_with("upper_arm") or piece.begins_with("lower_arm") or piece.begins_with("hand"):
		return "arm" + side
	if piece.begins_with("thigh") or piece.begins_with("calf") or piece.begins_with("foot"):
		return "leg" + side
	return "torso"


static func new_piece(region: String, part_id := "", res := {}, radar := 1.0) -> Dictionary:
	var r := DamageTypes.zero()
	r.merge(res, true)
	return {"structure": 1.0, "cap": 1.0, "armour": 1.0, "ring": 1.0, "bolts": null, "comps": [],
		"attached": true, "destroyed": false, "region": region, "part_id": part_id, "res": r,
		"radar": radar, "hits": 0, "last_hit": {}}


## Add this module's keys to an existing servicing / MachineDamage piece dict, in place.
static func tag_piece(d: Dictionary, region: String, part_id := "") -> Dictionary:
	var lib: Dictionary = library().get("parts", {}).get(part_id, {})
	var r := DamageTypes.zero()
	r.merge(lib.get("res", {}), true)
	d["region"] = region
	d["part_id"] = part_id
	d["res"] = r
	d["radar"] = float(lib.get("radar", 1.0))
	if not d.has("hits"):
		d["hits"] = 0
		d["last_hit"] = {}
	return d


func _build(sample: String) -> void:
	for r in REGIONS[kind]:
		regions[r] = {"pieces": [], "w": {}}
		_was_crippled[r] = false
	var rig = machine.get("rig")
	var core := "body"
	if kind != "truck" and (rig != null or kind == "mech"):
		# one piece per GLB part (mech, suit, loader all use the parts library's node names)
		var fits: Dictionary = library().get("fits", {}).get(sample, {})
		var lib: Dictionary = library().get("rules", {}).get("maker", {}).get(MAKER_OF.get(kind, ""), {})
		var names: Array = rig.nodes.keys() if rig else fits.keys()
		for n in names:
			var nm := String(n)
			if not _is_piece(nm, rig.nodes[n] if rig else null, fits):
				continue
			var d := tag_piece({"structure": 1.0, "cap": 1.0, "armour": 1.0, "ring": 1.0, "bolts": null,
				"comps": [], "attached": true, "destroyed": false}, region_for(kind, nm), str(fits.get(nm, "")))
			if not lib.is_empty() and d["part_id"] == "":     # no library id: the machine's maker values
				d["res"].merge(lib.get("res", {}), true)
				d["radar"] = float(lib.get("radar", 1.0))
			_add(nm, d)
		core = "upper_torso" if pieces.has("upper_torso") else (regions[_first_core("hull")]["pieces"] + [""])[0]
		if pieces.has("head"):
			pieces["head"]["comps"] = [{"type": "sensor", "name": "sensor head", "frac": 0.5, "health": 1.0, "removed": false}]
	else:
		core = "body"
		var lib: Dictionary = library().get("rules", {}).get("maker", {}).get(MAKER_OF[kind], CIVILIAN)
		for r in REGIONS[kind]:                             # a vehicle: one piece per section (cab, engine bay ...)
			_add(r, new_piece(r, "", lib.get("res", {}), float(lib.get("radar", 1.0))))
	if pieces.has(core):
		pieces[core]["comps"] = [
			{"type": "power", "name": LABEL[_first_core("engine")].to_lower(), "frac": 0.3, "health": 1.0, "removed": false},
			{"type": "link", "name": LABEL[_first_core("crew")].to_lower() if _first_core("crew") != "torso" else "pilot",
				"frac": 0.2, "health": 1.0, "removed": false}]
		if kind == "mech":
			pieces[core]["comps"].append({"type": "sink", "name": "heat sink", "frac": 0.1, "health": 1.0, "removed": false})
		for r in REGIONS[kind]:
			if CORE.get(r, "") in ["engine", "crew"] and regions[r]["pieces"].is_empty():
				regions[r]["pieces"].append(core)           # internal: comps of the core piece
				regions[r]["w"][core] = 1.0
	_update_signature()


func _is_piece(nm: String, node, fits: Dictionary) -> bool:
	if fits.has(nm):
		return true
	if kind == "mech":
		return nm in ["head", "upper_torso", "hip_plate"] or nm.begins_with("upper_arm") or nm.begins_with("lower_arm") 			or nm.begins_with("hand_") or nm.begins_with("thigh") or nm.begins_with("calf") or nm.begins_with("foot") 			or nm.begins_with("att_")
	return node is MeshInstance3D


## Which region a GLB part belongs to on this kind of machine (parts library node names).
static func region_for(kind_: String, nm: String) -> String:
	var r := region_of_piece(nm)
	var side := nm.right(2) if nm.ends_with("_L") or nm.ends_with("_R") else ""
	if nm.begins_with("fingers"):
		r = "arm" + side
	match kind_:
		"suit":
			if r.begins_with("leg"): return "legs"
			if nm in ["backpack", "back_hatch"]: return "pack"
		"loader":
			if r.begins_with("leg"): return "legs"
			if nm in ["seat", "chair"]: return "cab"
			if r == "torso" or r == "head": return "mast"
	return r


func _first_core(sys: String) -> String:
	for r in REGIONS[kind]:
		if CORE.get(r, "") == sys:
			return r
	return "torso"


func _add(nm: String, d: Dictionary) -> void:
	pieces[nm] = d
	var reg: String = d["region"]
	if not regions.has(reg):
		reg = _first_core("hull")
		d["region"] = reg
	regions[reg]["pieces"].append(nm)
	var slot := nm.rstrip("_LR") if not nm.begins_with("att_") else "attachment"
	regions[reg]["w"][nm] = float(SLOT_W.get(slot, 1.0))


# ---------------------------------------------------------------- paper doll
var _doll: Array = []
var doll_bounds := Rect2()

## The paper doll, built from the machine's own meshes: one icon per mesh, its outline in the
## machine's frame (walkers seen from behind, so the left arm is on the left; vehicles from the
## side, nose right), and the piece / region it belongs to. Built once, the first time it is asked
## for in the tree; a machine with other parts gets its own layout.
##   [{rect: Rect2 (m, y down), region, piece, name}], doll_bounds
func doll() -> Array:
	if not _doll.is_empty() or not machine.is_inside_tree():
		return _doll
	var frame: Node3D = machine.get("model") if machine.get("model") is Node3D else machine
	var inv: Transform3D = frame.global_transform.affine_inverse()
	var side_view := kind == "truck"
	var fs := float(machine.get("drive_sign")) if machine.get("drive_sign") != null else 1.0
	var pod_r := Rect2()
	for node in machine.find_children("*", "MeshInstance3D", true, false):
		var m := node as MeshInstance3D
		if m.mesh == null or m.top_level or _owner_machine(m) != machine:
			continue
		var ab := m.mesh.get_aabb()
		var lo := Vector2(INF, INF)
		var hi := Vector2(-INF, -INF)
		for i in 8:
			var c: Vector3 = inv * (m.global_transform * ab.get_endpoint(i))
			var q := Vector2(c.z * fs, -c.y) if side_view else Vector2(-c.x, -c.y)
			lo = lo.min(q)
			hi = hi.max(q)
		var r := Rect2(lo, hi - lo)
		if r.size.x < 0.02 or r.size.y < 0.02 or r.get_area() > 60.0 * 60.0:
			continue
		if kind == "mech" and _under_pod(m):              # the pod's many meshes: one cockpit icon
			pod_r = r if not pod_r.has_area() else pod_r.merge(r)
			continue
		var pn := _piece_of(m)
		var reg: String = pieces[pn]["region"] if pieces.has(pn) else _first_core("hull")
		_doll.append({"rect": r, "region": reg, "piece": pn if pieces.has(pn) else "", "name": String(m.name)})
	if kind == "truck":                                  # inside the sheet metal: the engine bay and tank
		var cab := Rect2()
		var chassis := Rect2()
		for ic in _doll:
			if ic["region"] == "cab" and String(ic["name"]).to_lower().begins_with("cab"):
				cab = ic["rect"]
			if String(ic["name"]).to_lower().begins_with("body"):
				chassis = ic["rect"]
		if cab.has_area():
			_doll.append({"rect": Rect2(cab.position + Vector2(cab.size.x * 0.1, cab.size.y * 0.6), cab.size * Vector2(0.8, 0.36)),
				"region": "engine", "piece": "engine", "name": "engine bay"})
		if chassis.has_area():
			_doll.append({"rect": Rect2(chassis.get_center() - Vector2(chassis.size.x * 0.09, -chassis.size.y * 0.05),
				Vector2(chassis.size.x * 0.18, maxf(chassis.size.y * 0.4, 0.25))), "region": "fuel", "piece": "fuel", "name": "fuel tank"})
	if pod_r.has_area():
		_doll.append({"rect": pod_r.grow_individual(-pod_r.size.x * 0.2, -pod_r.size.y * 0.25, -pod_r.size.x * 0.2, -pod_r.size.y * 0.25),
			"region": "cockpit", "piece": "", "name": "cockpit pod"})
	_doll.sort_custom(func(a, b): return a["rect"].get_area() > b["rect"].get_area())
	for i in _doll.size():
		doll_bounds = _doll[i]["rect"] if i == 0 else doll_bounds.merge(_doll[i]["rect"])
	return _doll


## The machine a mesh belongs to: the nearest ancestor with its own Parts (the loader rides in the truck).
func _owner_machine(n: Node) -> Node:
	var p := n.get_parent()
	while p != null:
		if p.has_node("Parts"):
			return p
		p = p.get_parent()
	return null


func _piece_of(m: Node) -> String:
	if kind == "truck":
		var sec := section_of_name(String(m.name))
		return sec if sec != "" else _truck_section(m.global_transform * (m as MeshInstance3D).mesh.get_aabb().get_center())
	var n := m
	while n != null and n != machine:
		if pieces.has(String(n.name)):
			return String(n.name)
		n = n.get_parent()
	return ""


func _under_pod(m: Node) -> bool:
	var n := m
	while n != null and n != machine:
		if String(n.name).begins_with("pod"):
			return true
		n = n.get_parent()
	return false


## Region health in points (kJ / 10) for the panel: [current, max]; internals in %.
func points(region: String) -> Array:
	var h := health(region)
	match CORE.get(region, ""):
		"engine", "crew":
			return [roundi(h * 100.0), 100]
		"hull":
			return [roundi(hull.structure / 10.0), roundi(hull.structure_max / 10.0)]
	var mx := hull.structure_max * float(SHARE.get(region, 0.1)) / 10.0
	return [roundi(h * mx), roundi(mx)]


# ---------------------------------------------------------------- health
func health(region: String) -> float:
	match CORE.get(region, ""):
		"hull":
			return hull.condition()
		"engine":
			return clampf(hull.systems["engine"], 0.0, 1.0)
		"crew":
			return clampf(hull.systems["crew"], 0.0, 1.0)
	var h := _pool(region)
	if region == "head" and pieces.has("head"):
		for c in pieces["head"]["comps"]:
			if c["type"] == "sensor":
				h = minf(h, c["health"])
	if region == "drive":
		h = minf(h, hull.systems["drive"])
	return h


func _pool(region: String) -> float:
	var g: Dictionary = regions[region]
	var tot := 0.0
	var s := 0.0
	for n in g["pieces"]:
		tot += g["w"][n]
		s += g["w"][n] * float(pieces[n]["structure"])
	return s / tot if tot > 0.0 else 1.0


func is_crippled(region: String) -> bool:
	return health(region) < CRIPPLED


## Mass-weighted resistance of a region (the detail view).
func resist(region: String) -> Dictionary:
	var out := DamageTypes.zero()
	var g: Dictionary = regions[region]
	var tot := 0.0
	for n in g["pieces"]:
		tot += g["w"][n]
	for n in g["pieces"]:
		for t in out:
			out[t] += float(pieces[n]["res"].get(t, 0.0)) * g["w"][n] / maxf(tot, 1e-6)
	return out


func radar() -> float:
	var tot := 0.0
	var s := 0.0
	for r in regions:
		if CORE.get(r, "") in ["engine", "crew"]:
			continue                                            # views onto the core piece
		var g: Dictionary = regions[r]
		for n in g["pieces"]:
			tot += g["w"][n]
			s += g["w"][n] * float(pieces[n]["radar"])
	return s / tot if tot > 0.0 else 1.0


# ---------------------------------------------------------------- hits
## One round on the machine. `at`: world hit point (null = no location: a region by area).
## `dir`: the round's travel direction (vehicle faces). Returns {region, piece, type, kj,
## resisted, hull: PveHull.hit's result}; {} once the machine is out.
func hit(spec: Dictionary, kj: float, at = null, dir := Vector3.ZERO, direct := true) -> Dictionary:
	if hull.out != "":
		return {}
	return hit_piece(piece_at(at) if at is Vector3 else random_piece(), spec, kj, dir, direct)


## The same, on a named piece (tests, scripted hits).
func hit_piece(pn: String, spec: Dictionary, kj: float, dir := Vector3.ZERO, direct := true) -> Dictionary:
	if hull.out != "" or not pieces.has(pn):
		return {}
	var typ := DamageTypes.of(spec)
	var p: Dictionary = pieces[pn]
	var reg: String = p["region"]
	var r := clampf(float(p["res"].get(typ, 0.0)), 0.0, 0.9)
	var kj_res := kj * (1.0 - r)
	var face := ""
	if hull.profile == "vehicle":
		face = _face(dir) if dir != Vector3.ZERO else ("front" if reg in ["cab", "engine"] else "side")
	var hr := hull.hit(spec, kj_res * DamageTypes.STRUCT[typ], direct, face)
	var sk := float(hr.get("structure", 0.0))
	if SHARE.has(reg):
		_wear(reg, pn, sk)
	elif kind == "truck" and reg == "engine":              # a round in the engine bay wears the engine
		hull.systems["engine"] = maxf(hull.systems["engine"] - sk / (hull.structure_max * 0.25), 0.0)
		if hull.systems["engine"] <= 0.0 and hull.out == "":
			hull.out = "engine knocked out"
	match str(hr.get("crit", "")):                        # the hull's crit rolls show on the doll
		"drive":
			var legs: Array = REGIONS[kind].filter(func(x): return x.begins_with("leg") or x in ["legs", "drive"])
			if not legs.is_empty():
				var lg: String = legs[randi() % legs.size()]
				_wear(lg, "", hull.structure_max * SHARE[lg] * 0.3)
		"weapons":
			var arms: Array = REGIONS[kind].filter(func(x): return x.begins_with("arm"))
			if not arms.is_empty():
				var a: String = arms[randi() % arms.size()]
				_wear(a, "", hull.structure_max * SHARE[a] * 0.3)
	var per_t := kj_res / maxf(mass_t, 0.1)
	if typ == "heat" and machine.get("heat") != null:
		machine.set("heat", clampf(float(machine.get("heat")) + per_t * DamageTypes.HEAT_PER_KJ_T, 0.0, 1.0))
	if typ == "emp":
		emp_t = minf(emp_t + per_t * DamageTypes.EMP_S_PER_KJ_T, 8.0)
		for c in pieces.get("head", {}).get("comps", []):
			c["health"] = maxf(c["health"] - per_t * DamageTypes.EMP_SENSOR_PER_KJ_T, 0.0)
	_sync_core()
	p["hits"] = int(p["hits"]) + 1
	p["last_hit"] = {"type": typ, "kj": snappedf(kj, 0.1), "t": snappedf(_t, 0.01)}
	flash[reg] = 1.2
	last = {"region": reg, "piece": pn, "type": typ, "kj": snappedf(kj, 0.1), "resisted": snappedf(kj - kj_res, 0.1),
		"hull": hr}
	if log.size() < 400:
		log.append(last)
	part_hit.emit(reg, last)
	for g in regions:
		var c := is_crippled(g)
		if c and not _was_crippled[g]:
			crippled.emit(g)
		_was_crippled[g] = c
	return last


## Spread `kj` of structure damage over a region's pool: the struck piece first, then the rest.
func _wear(region: String, piece: String, kj: float) -> void:
	var g: Dictionary = regions[region]
	if g["pieces"].is_empty() or kj <= 0.0:
		return
	var tot := 0.0
	for n in g["pieces"]:
		tot += g["w"][n]
	var pool_kj := hull.structure_max * float(SHARE[region])
	var order: Array = g["pieces"].duplicate()
	if piece != "" and order.has(piece):
		order.erase(piece)
		order.push_front(piece)
	var left := kj
	for n in order:
		var cap_kj: float = pool_kj * g["w"][n] / tot
		var d: Dictionary = pieces[n]
		var take := minf(left, float(d["structure"]) * cap_kj)
		d["structure"] = maxf(float(d["structure"]) - take / cap_kj, 0.0)
		if d["structure"] <= 0.0:
			d["destroyed"] = true
		left -= take
		if left <= 0.0:
			break


## Core pieces mirror the hull: their structure is its condition, their comps its systems.
func _sync_core() -> void:
	for n in pieces:
		var d: Dictionary = pieces[n]
		if CORE.get(d["region"], "") == "hull":
			d["structure"] = snappedf(hull.condition(), 0.001)
			d["armour"] = snappedf(hull.armour / maxf(hull.armour_max, 1.0), 0.001)
		for c in d["comps"]:
			if c["type"] == "power":
				c["health"] = clampf(hull.systems["engine"], 0.0, 1.0)
			elif c["type"] == "link":
				c["health"] = clampf(hull.systems["crew"], 0.0, 1.0)


## The piece nearest a world point (centre of its mesh), or by vehicle section.
func piece_at(at: Vector3) -> String:
	if kind == "truck":
		return _vehicle_piece(at) if machine.is_inside_tree() else _truck_section(at)
	var rig = machine.get("rig")
	if rig == null:
		return random_piece()
	var best := ""
	var bd := INF
	for n in pieces:
		var node: Node3D = rig.nodes.get(n)
		if node == null:
			continue
		var c := node.global_position
		if node is MeshInstance3D and (node as MeshInstance3D).mesh:
			c = node.global_transform * (node as MeshInstance3D).mesh.get_aabb().get_center()
		var d := c.distance_squared_to(at)
		if d < bd:
			bd = d
			best = n
	return best if best != "" else random_piece()


func random_piece() -> String:
	var regs: Array = REGIONS[kind].filter(func(r): return not regions[r]["pieces"].is_empty() and CORE.get(r, "") not in ["engine", "crew"])
	var tot := 0.0
	for r in regs:
		tot += float(AREA.get(r, 0.1))
	var x := randf() * tot
	var reg: String = regs[0]
	for r in regs:
		x -= float(AREA.get(r, 0.1))
		if x <= 0.0:
			reg = r
			break
	var g: Dictionary = regions[reg]
	var wt := 0.0
	for n in g["pieces"]:
		wt += g["w"][n]
	var y := randf() * wt
	for n in g["pieces"]:
		y -= g["w"][n]
		if y <= 0.0:
			return n
	return g["pieces"][0]


## A vehicle mesh's section from its library node name (vehicles/ GLBs: body, cab, box, wheel_*,
## susp_*, steer_*, door_*, mirror_*, ramps ...), "" if the name doesn't say.
static func section_of_name(nm: String) -> String:
	var n := nm.to_lower()
	for k in ["wheel", "susp", "steer", "track", "sprocket", "idler", "axle"]:
		if n.begins_with(k):
			return "drive"
	if n.begins_with("door_rear") or n.begins_with("box") or n.begins_with("ramp") or n.begins_with("bed") or n.begins_with("tank"):
		return "body"
	for k in ["cab", "door", "mirror", "glass", "windscreen", "hood", "bonnet"]:
		if n.begins_with(k):
			return "cab"
	if n.begins_with("body") or n.begins_with("chassis") or n.begins_with("hull"):
		return "body"
	return ""


## Where a round struck a vehicle: the nearest mesh's section by name; the lower front of the cab is
## the engine bay, the chassis sides amidships the fuel tank; geometry when the names don't say.
func _vehicle_piece(at: Vector3) -> String:
	var best: MeshInstance3D = null
	var bd := INF
	for node in machine.find_children("*", "MeshInstance3D", true, false):
		var m := node as MeshInstance3D
		if m.mesh == null or m.top_level or _owner_machine(m) != machine:
			continue
		var ab := m.mesh.get_aabb()
		var d := (m.global_transform * ab.get_center()).distance_squared_to(at)
		if d < bd and m.is_inside_tree():
			bd = d
			best = m
	var sec := section_of_name(String(best.name)) if best else ""
	if sec == "":
		return _truck_section(at)
	var lp := best.global_transform.affine_inverse() * at
	var ab := best.mesh.get_aabb()
	var ny := (lp.y - ab.position.y) / maxf(ab.size.y, 0.01)
	if sec == "cab" and ny < 0.4:
		return "engine"
	if String(best.name).to_lower().begins_with("body"):
		var g := _truck_section(at)
		if g == "fuel":
			return "fuel"
	return sec


func _truck_section(at: Vector3) -> String:
	var half: Vector3 = machine.get("half") if machine.get("half") != null else Vector3(1.2, 1.5, 3.5)
	var n3 := machine as Node3D
	var l: Vector3 = (n3.global_transform if n3.is_inside_tree() else n3.transform).affine_inverse() * at
	var fs := float(machine.get("drive_sign")) if machine.get("drive_sign") != null else 1.0
	var n := Vector3(l.x / maxf(half.x, 0.1), l.y / maxf(half.y, 0.1), l.z * fs / maxf(half.z, 0.1))
	if n.y < -0.45:
		return "drive"
	if n.z > 0.5:
		return "cab" if n.y > 0.05 else ("engine" if pieces.has("engine") else "body")
	if absf(n.x) > 0.6 and n.y < 0.0 and absf(n.z) < 0.35:
		return "fuel"
	return "body"


func _face(dir: Vector3) -> String:
	if dir.y < PveHull.FACE_TOP_Y:
		return "top"
	var f: Vector3 = machine.fwd() if machine.has_method("fwd") else -(machine as Node3D).global_basis.z
	var along := dir.normalized().dot(f)
	if absf(along) < 0.7:
		return "side"
	return "rear" if along > 0.0 else "front"          # travelling with the nose = from behind


# ---------------------------------------------------------------- drawbacks
## Multipliers the damage imposes now (1.0 = none). Keys depend on the machine kind.
func drawbacks() -> Dictionary:
	var d := {"speed": 1.0, "turn": 1.0, "sensor": 1.0, "cool": 1.0, "rof": {"L": 1.0, "R": 1.0},
		"gun_off": {"L": false, "R": false}, "sway_deg": {"L": 0.0, "R": 0.0}, "power": 1.0, "leak": 0.0,
		"brownout": false}
	var emp := emp_t > 0.0
	match kind:
		"mech", "suit", "loader":
			var legs: Array = ["leg_L", "leg_R"] if kind == "mech" else ["legs"]
			var hs := 0.0
			var crip := 0
			for l in legs:
				hs += health(l)
				crip += int(is_crippled(l))
			hs /= legs.size()
			d["speed"] = (0.45 + 0.55 * hs) * (0.7 if crip == 1 and legs.size() == 2 else 1.0) * (0.55 if crip == legs.size() else 1.0)
			d["turn"] = 0.6 + 0.4 * hs
			for side in ["L", "R"]:
				var h := health("arm_" + side)
				d["rof"][side] = 0.5 + 0.5 * h
				d["sway_deg"][side] = (1.0 - h) * 2.5
				d["gun_off"][side] = h < CRIPPLED
			if regions.has("head"):
				d["sensor"] = 0.4 + 0.6 * health("head")
			var core := "reactor" if kind == "mech" else ("pack" if kind == "suit" else "engine")
			var hr := health(core)
			d["cool"] = 0.35 + 0.65 * hr
			d["brownout"] = hr < CRIPPLED
		"truck":
			d["power"] = 0.3 + 0.7 * health("engine")
			d["speed"] = 0.4 + 0.6 * health("drive")
			d["turn"] = 0.6 + 0.4 * health("drive")
			d["leak"] = (1.0 - health("fuel")) * 0.002            # share of the tank per second at 0
			d["sensor"] = 0.5 + 0.5 * health("cab")
	if hull.out != "":                                         # knocked out: it goes nowhere
		d["speed"] = 0.0
		d["power"] = 0.0
	if emp:                                                    # power dip: everything sags
		d["speed"] *= 0.5
		d["sensor"] *= 0.3
		d["power"] *= 0.5
		for side in ["L", "R"]:
			d["rof"][side] *= 0.5
	return d


## Short HUD text for what the region's damage costs now, "" when it costs nothing.
func effect(region: String) -> String:
	var h := health(region)
	if h >= 0.97 and not (emp_t > 0.0 and region in ["head", "reactor", "pack", "engine"]):
		return ""
	var crip := h < CRIPPLED
	match region:
		"leg_L", "leg_R", "legs":
			return "LIMPING  SPEED -%d%%" % roundi((1.0 - drawbacks()["speed"]) * 100) if crip else "SPEED -%d%%" % roundi((1.0 - drawbacks()["speed"]) * 100)
		"arm_L", "arm_R":
			return "GUN OFFLINE" if crip else "AIM SWAY  FIRE -%d%%" % roundi((1.0 - (0.5 + 0.5 * h)) * 100)
		"head", "cab":
			if emp_t > 0.0:
				return "EMP: SENSORS DOWN"
			return "SENSORS %d%%" % roundi(drawbacks()["sensor"] * 100)
		"reactor", "pack", "engine":
			if emp_t > 0.0:
				return "EMP: POWER DIP %.0fs" % emp_t
			if kind == "truck":
				return "POWER -%d%%" % roundi((1.0 - drawbacks()["power"]) * 100)
			return "BROWNOUTS" if crip else "COOLING -%d%%" % roundi((1.0 - (0.35 + 0.65 * h)) * 100)
		"cockpit":
			return "POD BREACHED" if crip else "POD DAMAGED"
		"drive":
			return "TOP SPEED -%d%%" % roundi((1.0 - drawbacks()["speed"]) * 100)
		"fuel":
			return "LEAKING"
		"torso", "body", "mast":
			return "FRAME FAILING" if crip else ""
	return ""


func _physics_process(delta: float) -> void:
	_t += delta
	emp_t = maxf(emp_t - delta, 0.0)
	for r in flash.keys():
		flash[r] = maxf(flash[r] - delta, 0.0)
	apply(delta)


## Push the drawbacks into the machine's own tuning values (kept from their first undamaged read).
func apply(delta: float) -> void:
	var d := drawbacks()
	(machine as Node).set_meta("sensor_mult", d["sensor"])
	_update_signature()
	match kind:
		"mech":
			if base.is_empty():
				var p: Dictionary = machine.get("P")
				base = {"P": p.duplicate()}
				machine.set("P", p.duplicate())               # per machine, not the shared CLASS row
			var P: Dictionary = machine.get("P")
			var b: Dictionary = base["P"]
			for k in ["top", "rev", "acc"]:
				P[k] = b[k] * d["speed"]
			P["turn"] = b["turn"] * d["turn"]
			_guns(d)
			_heat(delta, d, 0.12)
			if machine.get("sway") != null:                  # controls hook (mech.gd): side -> Vector2 deg (yaw, pitch)
				var sw: Dictionary = machine.get("sway")
				for side in ["L", "R"]:
					var a: float = d["sway_deg"][side]
					if a < 0.05:
						sw.erase(side)
						continue
					var ph := _t * (1.7 if side == "L" else 2.1)   # a slow, uneven wander: a loose shoulder
					sw[side] = Vector2(sin(ph) + 0.5 * sin(ph * 2.7), 0.6 * sin(ph * 1.3 + 1.0)) * a * 0.67
		"suit":
			if base.is_empty():
				base = {"walk": machine.get("walk_speed"), "run": machine.get("run_speed")}
			machine.set("walk_speed", base["walk"] * d["speed"])
			machine.set("run_speed", base["run"] * d["speed"])
			_guns(d)
			_heat(delta, d, 0.1)
		"loader":
			if machine.get("speed_mult") != null:             # controls hook (loader.gd): walk + pedal turn
				machine.set("speed_mult", d["speed"])
			_heat(delta, d, 0.1)
		"truck":
			if base.is_empty():
				base = {"power_w": machine.get("power_w"), "gov": machine.get("gov"), "traction_n": machine.get("traction_n")}
			machine.set("power_w", base["power_w"] * d["power"])
			machine.set("gov", base["gov"] * d["speed"])
			machine.set("traction_n", base["traction_n"] * (0.5 + 0.5 * d["turn"]))
			if d["leak"] > 0.0 and machine.get("fuel") != null:
				machine.set("fuel", maxf(float(machine.get("fuel")) - d["leak"] * delta, 0.0))


## Arm damage: slower fire, and a crippled arm's guns go offline (controls' w["cool"] gate and
## w["hud"] suffix). Mech: arm guns only (pods and hip guns ride the torso). Suit: hand items.
func _guns(d: Dictionary) -> void:
	var slots = machine.get("weapons") if kind == "mech" else machine.get("items")
	if slots == null:
		return
	for side in ["L", "R"]:
		for w in slots[side]:
			if kind == "mech" and w.get("kind", "") != "arm":
				continue
			if not w.has("rof_base"):
				w["rof_base"] = w["rof"]
			w["rof"] = float(w["rof_base"]) * d["rof"][side]
			if d["gun_off"][side]:
				w["cool"] = maxf(float(w["cool"]), 0.25)
				w["hud"] = " OFFLINE"
			elif str(w.get("hud", "")) == " OFFLINE":
				w.erase("hud")


## Reactor damage: the machine sheds heat slower; crippled, it browns out every few seconds.
func _heat(delta: float, d: Dictionary, shed: float) -> void:
	if machine.get("heat") == null:
		return
	var h := float(machine.get("heat"))
	if h > 0.001 and d["cool"] < 1.0:
		machine.set("heat", minf(h + delta * shed * (1.0 - d["cool"]), 1.0))
	if (d["brownout"] or emp_t > 0.0) and machine.get("shutdown") != null and machine.get("occupied"):
		_brown_t -= delta
		if _brown_t <= 0.0:
			_brown_t = 9.0 if d["brownout"] else 2.5
			machine.set("shutdown", maxf(float(machine.get("shutdown")), 0.7))


func _update_signature() -> void:
	(machine as Node).set_meta("signature_mult", snappedf(radar(), 0.001))


func summary() -> Dictionary:
	var out := {}
	for r in regions:
		out[r] = {"health": snappedf(health(r), 0.001), "crippled": is_crippled(r), "effect": effect(r)}
	return {"kind": kind, "regions": out, "radar": snappedf(radar(), 0.001), "emp_t": snappedf(emp_t, 0.01),
		"hull": hull.summary()}
