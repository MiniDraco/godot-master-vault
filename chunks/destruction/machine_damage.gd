class_name MachineDamage
extends RefCounted
## Per-part damage for a rigged library mech (DESIGN.md §6). The state of each part is exactly
## the servicing system's instance (mechanics/DESIGN.md §2): structure, cap, armour, ring, bolts
## {n, seized, sheared} and internals [{type, name, frac, health, removed}], all 0..1, so a wreck
## hands over to the garage without translation. What this file adds is how a hit in game
## units (damage_kJ, pen_mm) turns into those fractions, plus limb loss and death.

var data: Dictionary          # data/mechs/<name>.json (tools/prep_data.py)
var parts := {}               # name -> state
var mass_t := 0.0
var stagger := 0.0
var rng := RandomNumberGenerator.new()
var log: Array[String] = []


func _init(d: Dictionary, seed: int) -> void:
	data = d
	rng.seed = seed
	for name in data["parts"]:
		var p: Dictionary = data["parts"][name]
		var m := float(p["mass_t"])
		mass_t += m
		var comps: Array = []
		for c in p["comps"]:
			var cc: Dictionary = c.duplicate()
			cc["removed"] = false
			comps.append(cc)
		parts[name] = {
			"structure": 1.0, "cap": 1.0, "armour": 1.0, "ring": 1.0,
			"bolts": null if p["bolts"] == null else {"n": int(p["bolts"]["n"]), "seized": 0, "sheared": 0},
			"comps": comps, "attached": true, "destroyed": false,
			"armour_mm": float(p["armour_mm"]),
			"armour_kj": float(p["armour_mm"]) * pow(m, 2.0 / 3.0) * DRules.ARMOUR_KJ_K,
			"structure_kj": m * DRules.STRUCT_KJ_PER_T,
		}


## The mechanics session's seeded night-raid wreck (mechanics/proto/rules.js wreck()), so the demo
## mech starts with the same faults the garage proof diagnoses.
func night_raid() -> void:
	var r := RandomNumberGenerator.new()
	r.seed = 3
	for name in parts:
		var s: Dictionary = parts[name]
		s["structure"] = snappedf(0.6 + 0.35 * r.randf(), 0.01)
		s["armour"] = snappedf(0.2 + 0.6 * r.randf(), 0.01)
		for c in s["comps"]:
			c["health"] = snappedf(0.7 + 0.25 * r.randf(), 0.01)
	_comp("thigh_R", "drive", 0.18)
	_comp("hip_plate", "gyro", 0.45)
	_comp("upper_torso", "sink", 0.3)
	var arm: Dictionary = parts["lower_arm_R"]
	arm["structure"] = 0.22; arm["ring"] = 0.3; arm["armour"] = 0.05
	arm["bolts"]["sheared"] = int(arm["bolts"]["n"] / 2)


func _comp(part: String, type: String, h: float) -> void:
	for c in parts[part]["comps"]:
		if c["type"] == type:
			c["health"] = h
			return


func children(name: String) -> Array[String]:
	var out: Array[String] = []
	for k in data["parts"]:
		if data["parts"][k]["parent"] == name:
			out.append(k)
	return out


func subtree(name: String) -> Array[String]:
	var out: Array[String] = [name]
	for c in children(name):
		if parts[c]["attached"]:
			out.append_array(subtree(c))
	return out


## One hit on one part. `w` is a weapons.json row; `kj` lets splash pass a reduced amount.
## Returns {penetrated, soak, structure, crit, sheared, bent, detach}: detach is the part whose
## subtree comes off ("" if none).
func hit(part: String, w: Dictionary, kj: float, direct := true) -> Dictionary:
	var s: Dictionary = parts[part]
	var res := {"part": part, "kj": snappedf(kj, 0.1), "penetrated": false, "soak": 0.0, "structure": 0.0,
			"crit": "", "sheared": 0, "bent": false, "detach": ""}
	if not s["attached"]:
		return res
	var eff_mm: float = s["armour_mm"] * (0.5 + 0.5 * s["armour"])          # worn plate is thinner
	var pen: bool = direct and DRules.penetrates(w, eff_mm)
	res["penetrated"] = pen
	var e := kj
	var soak := minf(s["armour"] * s["armour_kj"], e * (DRules.SOAK_PEN if pen else DRules.SOAK_NONPEN))
	s["armour"] = maxf(0.0, s["armour"] - soak / s["armour_kj"])
	e -= soak
	res["soak"] = snappedf(soak, 0.1)
	var ds: float = e / s["structure_kj"]
	s["structure"] = maxf(0.0, s["structure"] - ds)
	res["structure"] = snappedf(ds, 0.001)
	if pen and ds > 0.0:
		var live: Array = s["comps"].filter(func(c): return not c["removed"] and c["health"] > 0.0)
		if not live.is_empty() and rng.randf() < 0.25 + minf(0.5, ds * 2.0):
			var c: Dictionary = live[rng.randi() % live.size()]
			c["health"] = maxf(0.0, c["health"] - (0.3 + rng.randf() * 0.5))
			res["crit"] = "%s %d%%" % [c["name"], roundi(c["health"] * 100)]
		if s["bolts"] != null and rng.randf() < minf(1.0, ds * 2.0):
			var k := 1 + rng.randi() % 3
			s["bolts"]["sheared"] = mini(s["bolts"]["n"], s["bolts"]["sheared"] + k)
			res["sheared"] = k
	if s["structure"] < 0.3 and ds > 0.0 and rng.randf() < 0.5 and s["ring"] > 0.2:
		s["ring"] = snappedf(s["ring"] * 0.4, 0.01)
		res["bent"] = true
	stagger += kj / (mass_t * DRules.STAGGER_K)
	# limb loss: the frame is gone, or the ring let go (every bolt sheared, or a bent ring on half)
	if data["parts"][part]["parent"] != null:
		var b = s["bolts"]
		var let_go: bool = b != null and (b["sheared"] >= b["n"] or (s["ring"] < 0.15 and b["sheared"] * 2 >= b["n"]))
		if s["structure"] <= 0.0 or let_go:
			if s["structure"] <= 0.0:
				s["destroyed"] = true
			res["detach"] = part
			for k in subtree(part):
				parts[k]["attached"] = false
	log.append(_fmt(res))
	return res


func _fmt(r: Dictionary) -> String:
	var s := "%s %.0f kJ: %s, armour -%.0f kJ, structure -%d%%" % [r["part"], r["kj"],
			"through" if r["penetrated"] else "stopped", r["soak"], roundi(r["structure"] * 100)]
	if r["crit"] != "": s += ", CRIT " + r["crit"]
	if r["sheared"] > 0: s += ", %d bolts sheared" % r["sheared"]
	if r["bent"]: s += ", ring bent"
	if r["detach"] != "": s += ", OFF"
	return s


## Why the machine is out, or "" if it still runs.
func dead_reason() -> String:
	if parts["upper_torso"]["structure"] <= 0.0: return "torso structure gone"
	if parts["hip_plate"]["structure"] <= 0.0: return "hip plate broken"
	for c in parts["upper_torso"]["comps"]:
		if c["type"] == "power" and c["health"] <= 0.0: return "reactor dead"
		if c["type"] == "link" and c["health"] <= 0.0: return "cockpit hit"
	var legs := 0
	var lost := 0
	for k in parts:
		if data["parts"][k]["slot"] in ["thigh", "calf", "foot"]:
			legs += 1
			lost += int(not parts[k]["attached"])
	if lost > 0 and (data["template"] != "quad" or lost * 2 >= legs):
		return "lost a leg"
	return ""


## Salvage manifest: per part, the servicing instance plus where it is and what the bench would say.
func manifest(where: Dictionary) -> Dictionary:
	var out := {}
	var k_price: float = {"small": 900, "mid": 160, "giant": 30}[data["class"]]
	for name in parts:
		var s: Dictionary = parts[name]
		var p: Dictionary = data["parts"][name]
		var live: Array = s["comps"].filter(func(c): return not c["removed"])
		var ch := 1.0
		if not live.is_empty():
			ch = live.reduce(func(a, c): return a + c["health"], 0.0) / live.size()
		var cond: float = 0.45 * s["structure"] + 0.15 * s["armour"] + 0.1 * s["ring"] + 0.3 * ch
		out[name] = {
			"id": p["id"], "slot": p["slot"], "mass_t": p["mass_t"], "where": where.get(name, "on wreck"),
			"structure": snappedf(s["structure"], 0.01), "cap": s["cap"], "armour": snappedf(s["armour"], 0.01),
			"ring": snappedf(s["ring"], 0.01), "bolts": s["bolts"],
			"comps": s["comps"].map(func(c): return {"type": c["type"], "name": c["name"], "frac": c["frac"],
					"health": snappedf(c["health"], 0.01), "removed": c["removed"]}),
			"condition": snappedf(cond, 0.01),
			"bench": "scrap for steel" if s["structure"] < DRules.SCRAP_FLOOR else "repair or strip",
			"value": roundi(float(p["mass_t"]) * 1000.0 * k_price / 100.0 * cond * cond),
		}
	return out
