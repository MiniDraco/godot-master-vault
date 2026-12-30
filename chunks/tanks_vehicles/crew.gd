class_name VehicleCrew
extends RefCounted
## A vehicle's visible crew (humans/ library bodies) and their bail-out.
##   commander  head and shoulders out of hatch_commander (the hatch swung open), looking at the
##              aim; ducks and closes the hatch under fire (suppression) or when the gun is busy
##   driver     tanks / APCs: head out of hatch_driver on the move outside a fight, buttoned up in
##              one; trucks: sitting in the cab at the cockpit eye point, hands on the wheel
##   gunner     open weapon stations with no hatch (technicals): standing behind the gun, turning
##              with it, hands on its grips
## The rest of the crew (spec "crew") is inside. When the vehicle is knocked out, the survivors
## (by how it died: PveHull's dead reason and its crew system) climb out and become CrewDismounts.

const HEAD_OUT := 1.28           # commander: body origin this far below the hatch opening (shoulders out)
const DRIVER_OUT := 1.42         # driver: head only
const DUCK_M := 0.95
const DUCK_SUPPRESSION := 0.9    # the commander ducks above this
const SURVIVE := {"mission kill": 1.0, "engine knocked out": 0.9, "burning": 0.6, "crew hit": 0.35, "hull destroyed": 0.0}
const FACTION_LOOK := {"regime": ["soldier_fatigues_a", "soldier_fatigues_b", "soldier_fatigues_c"],
	"meridian": ["contractor_kit_a", "contractor_kit_b"],
	"resistance": ["civilian_clothes_a", "worker_overalls_a", "mechanic_gear_a", "civilian_clothes_b"],
	"old_army": ["soldier_fatigues_c", "worker_overalls_b"]}
const DEFAULT_LOOK := ["soldier_fatigues_b", "contractor_kit_a", "worker_overalls_c"]

var vm: VehicleMotion
var faction := ""
var crew_n := 2
var members: Array = []          # {role, body: HumanBody, fm: FootMotion, host: Node3D, base: Vector3, hatch, out: float}
var seated: Array = []           # cab drivers (static seated pose)
var _vi := 0


static func look_for(fac: String, i: int) -> String:
	var key := fac
	for k in FACTION_LOOK:
		if fac.begins_with(k):
			key = k
	var list: Array = FACTION_LOOK.get(key, DEFAULT_LOOK)
	return str(list[i % list.size()])


func _human(i: int) -> HumanBody:
	var b := HumanLib.build(look_for(faction, i))
	b.set_pose("stand")
	return b


func seat(v: VehicleMotion, crew: int, fac: String) -> void:
	vm = v
	faction = fac
	crew_n = crew
	if crew <= 0:
		return
	var used := 0
	if vm.has_hatch("hatch_commander"):
		_hatch_member("commander", "hatch_commander", HEAD_OUT)
		used += 1
	if used < crew and vm.has_hatch("hatch_driver"):
		_hatch_member("driver", "hatch_driver", DRIVER_OUT)
		used += 1
	elif used < crew and vm.hatches.is_empty():
		_cab_driver()
		used += 1
	if vm.hatches.is_empty():
		for g in vm.guns:
			if used >= crew:
				break
			if g["mount"] == "station" and g["yaw"] != "":
				_gunner(g)
				used += 1


func _hatch_member(role: String, hatch: String, below: float) -> void:
	var hn: Node3D = vm.nodes[hatch]
	var host := hn.get_parent() as Node3D
	var at := vm.hatch_opening(hatch)
	if not at.is_finite():
		return
	var b := _human(members.size())
	host.add_child(b)
	var base := at - Vector3(0, below, 0)
	b.position = base
	var fm := FootMotion.for_human(b)
	members.append({"role": role, "body": b, "fm": fm, "host": host, "base": base, "hatch": hatch, "out": 1.0})
	vm.set_hatch(hatch, true)


func _cab_driver() -> void:
	var eye := Vector3.INF
	for hp in vm.js.get("hardpoints", []):
		if str(hp.get("type", "")) == "cockpit_camera":
			var p: Array = hp["pos"]
			eye = Vector3(float(p[0]), float(p[1]), float(p[2]))
			break
	if not eye.is_finite():
		return
	var b := _human(members.size() + seated.size())
	vm.vis.add_child(b)
	b.set_pose("seated")
	# measure the seated eye height on the body itself
	var head: Node3D = b.bones["head"]
	var xf := Transform3D.IDENTITY
	var c: Node = head
	while c != null and c != b:
		xf = (c as Node3D).transform * xf
		c = c.get_parent()
	var eye_h := xf.origin.y + 0.1
	var w := float(vm.js.get("specs", {}).get("geometry", {}).get("hull_box_m", [2.4])[0])
	var x := eye.x if absf(eye.x) > 0.1 or w < 1.7 else 0.36       # +x = the vehicle's left: the driver's side
	b.position = Vector3(x, eye.y - eye_h, eye.z - 0.12)
	seated.append(b)


func _gunner(g: Dictionary) -> void:
	var yn: Node3D = vm.nodes[g["yaw"]]
	var pn: Node3D = g["node"]
	var pivot: Vector3 = vm.rest[String(pn.name)].origin if pn.get_parent() == yn else Vector3(0, 0.3, 0)
	var b := _human(members.size())
	yn.add_child(b)
	var base := pivot + Vector3(0, -1.32, -0.62)
	b.position = base
	var fm := FootMotion.for_human(b)
	members.append({"role": "gunner", "body": b, "fm": fm, "host": yn, "base": base, "hatch": "", "out": 1.0, "gun": g})


## Per frame: state from the brain (fighting, suppressed, aim).
func tick(dt: float, fighting: bool, suppression: float, aim: Vector3) -> void:
	for m in members:
		var b: HumanBody = m["body"]
		if not is_instance_valid(b):
			continue
		var want_out := 1.0
		match str(m["role"]):
			"commander":
				want_out = 0.0 if suppression > DUCK_SUPPRESSION else 1.0
			"driver":
				want_out = 0.0 if fighting or suppression > 0.3 else 1.0
		m["out"] = move_toward(float(m["out"]), want_out, dt * 1.8)
		var out: float = m["out"]
		if str(m["hatch"]) != "":
			vm.set_hatch(m["hatch"], out > 0.05 or want_out > 0.5)
		b.position = (m["base"] as Vector3) - Vector3(0, DUCK_M * (1.0 - out), 0)
		b.visible = out > 0.02
		# look at the aim: the body turns in its hatch (gunners turn with the gun already)
		var pitch := 0.0
		if aim.is_finite() and b.is_inside_tree():
			var host: Node3D = m["host"]
			var lp := host.global_transform.affine_inverse() * aim - b.position
			if str(m["role"]) != "gunner":
				var yaw := atan2(lp.x, lp.z)
				b.rotation.y = lerp_angle(b.rotation.y, clampf(yaw, -2.4, 2.4), minf(dt * 3.0, 1.0))
			pitch = atan2(lp.y - 1.5, Vector2(lp.x, lp.z).length())
		elif str(m["role"]) != "gunner":
			b.rotation.y = lerp_angle(b.rotation.y, 0.0, minf(dt * 1.5, 1.0))
		var hands := 1.0 if str(m["role"]) == "gunner" else 0.55
		(m["fm"] as FootMotion).step(dt, {"v_f": 0.0, "aim": 0.0, "aim_pitch": pitch, "hands_fwd": hands})


## The vehicle is knocked out: who gets out. Returns their start points (world) and looks.
func survivors(reason: String, crew_sys: float) -> Array:
	var share: float = SURVIVE.get(reason, 0.5)
	var n := int(round(crew_n * share * clampf(0.4 + crew_sys, 0.0, 1.0)))
	if reason == "hull destroyed":
		n = 0
	n = clampi(n, 0, crew_n)
	var out: Array = []
	var exits: Array = []
	for m in members:
		var b: HumanBody = m["body"]
		if is_instance_valid(b) and b.is_inside_tree():
			exits.append((m["host"] as Node3D).global_transform * ((m["base"] as Vector3) + Vector3(0, 1.2, 0)))
	for h in vm.hatches:
		if exits.size() >= n:
			break
		var o := vm.hatch_opening(h)
		var hn: Node3D = vm.nodes[h]
		if o.is_finite() and hn.get_parent() is Node3D:
			exits.append((hn.get_parent() as Node3D).global_transform * o)
	for b in seated:
		if is_instance_valid(b) and b.is_inside_tree():
			exits.append(b.global_transform * Vector3(0, 1.0, 0))
	var vpos := vm.vis.global_position
	while exits.size() < n:
		exits.append(vpos + Vector3(randf_range(-1, 1), 1.6, randf_range(-1, 1)))
	for i in n:
		out.append({"from": exits[i], "look": look_for(faction, i)})
	return out


## Everyone still on board goes (the vehicle is a wreck now).
func clear() -> void:
	for m in members:
		if is_instance_valid(m["body"]):
			(m["body"] as Node).queue_free()
	for b in seated:
		if is_instance_valid(b):
			b.queue_free()
	members.clear()
	seated.clear()
