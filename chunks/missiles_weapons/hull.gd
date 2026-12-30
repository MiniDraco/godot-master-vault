class_name PveHull
extends RefCounted
## A machine's whole-hull damage, after destruction's MachineDamage.hit() (DRules constants), for
## the AI units and the player's mech alike:
## - armour soaks a share of every hit (SOAK_PEN through, SOAK_NONPEN stopped) and wears thinner;
##   a round penetrates if its pen_mm beats the worn plate (missiles: on kJ);
## - the rest comes off structure (mass_t x 1500 kJ);
## - a penetrating hit that does structure damage rolls 0.25 + min(0.5, 2 x ds) for a crit, ds
##   being the share of the struck PART's structure (a part is about PART_SHARE of the hull); a
##   crit takes 0.3-0.8 off one system (CRIT_SHARE).
## Knocked out when structure is gone, or engine or crew reach 0 (as dead_reason() does). Drive
## at 0 immobilises; a weapons crit at 0 wrecks one gun (the owner decides which).

const SOAK_NONPEN := 0.9
const SOAK_PEN := 0.3
const MISSILE_PEN_KJ := 1000.0
const PART_SHARE := 0.1
## In destruction a reactor or cockpit crit needs a torso hit and then a roll among its components,
## so vital crits are rare: a small mech under a 23 mm autocannon dies after a median ~55 hits
## (tests/probe_crits.gd). "none": a crit on something that doesn't stop it.
const CRIT_SHARE := {"engine": 0.08, "crew": 0.05, "drive": 0.27, "weapons": 0.3, "none": 0.3}

var structure_max := 1.0
var structure := 1.0
var armour_max := 1.0
var armour := 1.0
var armour_mm := 10.0
var systems := {"engine": 1.0, "crew": 1.0, "drive": 1.0, "weapons": 1.0}
var out := ""                    # why it's knocked out ("" = still running)
var hits := 0
var kj_taken := 0.0
var crits := 0
var crit_log: Array = []         # {crit, left} in order
## Vital guard (0 = off): while condition() is above this, engine and crew crits stop at
## VITAL_FLOOR, so the machine has to be worn down before a vital crit can end it. The player's
## mech gets 0.5 (PveSliceBridge): two unlucky crits at 97 % hull read as a one-shot. AI units keep
## the plain rule.
var vital_guard := 0.0
const VITAL_FLOOR := 0.1

## Vehicle profile (2026-11-04: "trucks are too tough", "weapons need more damage on tanks"). Mechs
## keep the rule above unchanged. A vehicle is a hollow box round a crew, an engine, fuel and ammo:
## - plate by facing (units.json armour_face, from vehicles/specs.csv): a round must beat the face it
##   strikes (front / side / rear / top), worn thinner as the armour points go;
## - missiles penetrate on their warhead's pen_mm (ammo.json, shaped charges), not on kJ;
## - HE splash goes through soft skin (plate under FRAG_PEN_MM);
## - a penetration does its work inside: BEHIND_K x the kJ on structure, and a crit roll of
##   VEH_CRIT_P + kJ / (t x VEH_CRIT_KJ_T) (shaped charges and big rounds near-certain), on the
##   VEH_CRIT table with a severity that grows with kJ per tonne; "fire" (fuel, ammo) is a kill;
## - a round that doesn't get through can still strip tracks, wheels, optics or a gun
##   (EXT_P_KJ_T), so a long hosing with an autocannon mission-kills a tank (PveUnit: no drive and no
##   working gun = out).
var profile := "mech"
var mass_t := 1.0
var face_mm := {}                # front, side, rear, top, belly
const FRAG_PEN_MM := 6.0
const BEHIND_K := 2.0
const VEH_CRIT_P := 0.45
const VEH_CRIT_KJ_T := 120.0
const SHAPED_PEN_MM := 150.0     # a jet this strong wrecks what it reaches: crit near-certain
const VEH_CRIT := {"engine": 0.22, "crew": 0.24, "drive": 0.18, "weapons": 0.12, "fire": 0.08, "none": 0.16}
const SEV_KJ_T := 60.0           # crit severity = 0.6 + kJ / (t x this), up to 2.5
const EXT_P_KJ_T := 100.0        # non-penetrating hit: a track/optic/gun crit with p = kJ / (t x this), max 0.25
const EXT_MIN_KJ := 40.0         # ... from a round this heavy at least (rifle and HMG bullets bounce off running gear)
const FACE_TOP_Y := -0.6         # a round falling steeper than this strikes the roof


## From a units.json stats row (structure_kj, armour_kj, armour_mm) at a sim `condition` (0..1).
static func make(stats: Dictionary, condition := 1.0) -> PveHull:
	var h := PveHull.new()
	var c := clampf(condition, 0.0, 1.0)
	h.structure_max = float(stats["structure_kj"])
	h.armour_max = float(stats["armour_kj"])
	h.armour_mm = float(stats["armour_mm"])
	h.structure = h.structure_max * c
	h.armour = h.armour_max * clampf(0.5 + c * 0.5, 0.0, 1.0)
	if stats.has("armour_face"):
		h.profile = "vehicle"
		h.mass_t = float(stats.get("mass_t", 1.0))
		h.face_mm = (stats["armour_face"] as Dictionary).duplicate()
	return h


## Which face a round travelling `dir` (world) strikes on a body with basis `b` (forward -Z), or
## "top" for a top-attack munition.
static func face_of(b: Basis, dir: Vector3, top_attack := false) -> String:
	if top_attack or dir.y < FACE_TOP_Y:
		return "top"
	var l := b.inverse() * dir
	if absf(l.x) > absf(l.z):
		return "side"
	return "front" if l.z > 0.0 else "rear"


func condition() -> float:
	return clampf(structure / structure_max, 0.0, 1.0)


## One round or splash. Returns {pen, soak, structure, crit, out}. `face`: the vehicle face it strikes.
func hit(spec: Dictionary, kj: float, direct: bool, face := "") -> Dictionary:
	if out != "":
		return {}
	if profile == "vehicle":
		return _hit_vehicle(spec, kj, direct, face)
	var eff_mm := armour_mm * (0.5 + 0.5 * armour / maxf(armour_max, 1.0))
	var pen: bool
	if str(spec.get("source", "")).begins_with("missiles"):
		pen = direct and kj >= MISSILE_PEN_KJ
	else:
		pen = direct and float(spec.get("pen_mm", 0.0)) >= eff_mm
	var soak := minf(armour, kj * (SOAK_PEN if pen else SOAK_NONPEN))
	armour -= soak
	structure = maxf(structure - (kj - soak), 0.0)
	hits += 1
	kj_taken += kj
	var crit := ""
	var ds := (kj - soak) / maxf(structure_max * PART_SHARE, 1.0)
	if pen and ds > 0.0 and randf() < 0.25 + minf(0.5, ds * 2.0):
		crit = _crit()
	if structure <= 0.0:
		out = "hull destroyed"
	elif systems["engine"] <= 0.0:
		out = "engine knocked out"
	elif systems["crew"] <= 0.0:
		out = "crew hit"
	return {"pen": pen, "soak": soak, "structure": kj - soak, "crit": crit, "out": out}


func _hit_vehicle(spec: Dictionary, kj: float, direct: bool, face: String) -> Dictionary:
	var wear := 0.5 + 0.5 * armour / armour_max if armour_max > 0.0 else 1.0
	var plate := float(face_mm.get(face if face != "" else "side", armour_mm)) * wear
	var pen_mm := float(spec.get("pen_mm", 0.0))
	var pen: bool
	if direct:
		if str(spec.get("source", "")).begins_with("missiles") and pen_mm <= 0.0:
			pen = kj >= MISSILE_PEN_KJ                      # old data without warhead pen
		else:
			pen = pen_mm >= plate
	else:
		pen = plate < FRAG_PEN_MM                           # fragments through soft skin
	var soak := minf(armour, kj * (SOAK_PEN if pen else SOAK_NONPEN))
	armour -= soak
	var inside := (kj - soak) * (BEHIND_K if pen else 1.0) * (1.0 if direct else 0.5)
	structure = maxf(structure - inside, 0.0)
	hits += 1
	kj_taken += kj
	var crit := ""
	var per_t := kj / maxf(mass_t, 0.1)
	if pen:
		var p := VEH_CRIT_P + per_t / VEH_CRIT_KJ_T
		var sev := clampf(0.6 + per_t / SEV_KJ_T, 0.6, 2.5)
		if direct and pen_mm >= SHAPED_PEN_MM:
			p = maxf(p, 0.9)
			sev = maxf(sev, 1.4)
		if not direct:
			p *= 0.5
		if randf() < minf(p, 0.97):
			crit = _crit_vehicle(sev)
	elif direct and kj >= EXT_MIN_KJ and randf() < minf(per_t / EXT_P_KJ_T, 0.25):
		# outside the plate: tracks, wheels, optics, the gun
		crit = "drive" if randf() < 0.5 else "weapons"
		crits += 1
		systems[crit] = maxf(systems[crit] - randf_range(0.2, 0.5), 0.0)
		crit_log.append({"crit": crit, "left": snappedf(systems[crit], 0.01), "ext": true})
	if structure <= 0.0:
		out = "hull destroyed"
	elif systems["engine"] <= 0.0:
		out = "engine knocked out"
	elif systems["crew"] <= 0.0:
		out = "crew hit"
	elif systems.get("fire", 1.0) <= 0.0:
		out = "burning"
	return {"pen": pen, "soak": soak, "structure": inside, "crit": crit, "out": out, "face": face, "plate_mm": snappedf(plate, 0.1)}


func _crit_vehicle(sev: float) -> String:
	var r := randf()
	var sys := "none"
	for k in VEH_CRIT:
		r -= VEH_CRIT[k]
		if r <= 0.0:
			sys = k
			break
	crits += 1
	if sys == "fire":
		systems["fire"] = 0.0                              # fuel or ammo: it burns out
	elif sys != "none":
		systems[sys] = maxf(systems[sys] - randf_range(0.3, 0.8) * sev, 0.0)
	crit_log.append({"crit": sys, "left": snappedf(systems.get(sys, 1.0), 0.01)})
	return sys


func _crit() -> String:
	var r := randf()
	var sys := "none"
	for k in CRIT_SHARE:
		r -= CRIT_SHARE[k]
		if r <= 0.0:
			sys = k
			break
	crits += 1
	if sys != "none":
		var floor_v := VITAL_FLOOR if (vital_guard > 0.0 and sys in ["engine", "crew"] and condition() > vital_guard) else 0.0
		systems[sys] = maxf(systems[sys] - randf_range(0.3, 0.8), minf(floor_v, systems[sys]))
	crit_log.append({"crit": sys, "left": snappedf(systems.get(sys, 1.0), 0.01)})
	return sys


func summary() -> Dictionary:
	return {"condition": snappedf(condition(), 0.001), "armour": snappedf(armour / maxf(armour_max, 1.0), 0.001),
		"systems": systems.duplicate(), "hits": hits, "kj_taken": snappedf(kj_taken, 0.1), "crits": crits, "out": out}
