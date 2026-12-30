class_name DamageTypes
extends RefCounted
## The four damage types and what each does on top of the plate / soak rule (PveHull, DRules).
## Weapon stats already carry a type: weapons/stats.csv `damage_type` (kinetic | HE | incendiary),
## handheld/stats.csv `ballistics.damage_type`, ammo.json `type`. They map onto:
##   kinetic    bullets, AP shot, rivets: the plate rule as it is
##   explosive  HE shells, rockets, missiles, demo charges: the plate rule as it is (+ splash)
##   heat       incendiary, flamers: the plate rule as it is, plus heat poured into the target
##   emp        EMP warheads (none in the library yet): a quarter of the structure damage, but it
##              drains sensors and reactor power for a few seconds
## A part's resistance r to the type takes r x kJ off before anything else (MachineParts.hit).

const TYPES := ["kinetic", "heat", "emp", "explosive"]
const SHORT := {"kinetic": "KIN", "heat": "HEAT", "emp": "EMP", "explosive": "EXP"}
const ALIAS := {"kinetic": "kinetic", "ap": "kinetic", "pierce": "kinetic", "blunt": "kinetic", "cut": "kinetic",
	"he": "explosive", "explosive": "explosive", "heat": "heat", "incendiary": "heat", "fire": "heat",
	"thermal": "heat", "emp": "emp", "electric": "emp"}
## share of the (resisted) kJ that goes into the plate / structure rule
const STRUCT := {"kinetic": 1.0, "explosive": 1.0, "heat": 1.0, "emp": 0.25}
## heat: target heat gauge (0..1) per kJ per tonne of the target
const HEAT_PER_KJ_T := 1.0 / 900.0
## emp: seconds of power dip per kJ per tonne, and sensor-comp wear per kJ per tonne
const EMP_S_PER_KJ_T := 1.0 / 40.0
const EMP_SENSOR_PER_KJ_T := 1.0 / 400.0


## The canonical type of a weapon spec (ammo.json row, weapons.json row, a stats.csv row or a
## plain {type}). Missiles without a type are explosive; anything unknown is kinetic.
static func of(spec: Dictionary) -> String:
	for k in ["damage_type", "type", "ballistics.damage_type"]:
		var v := str(spec.get(k, "")).to_lower()
		if v != "" and ALIAS.has(v):
			return ALIAS[v]
	if str(spec.get("source", "")).begins_with("missiles"):
		return "explosive"
	return "kinetic"


## Zeros for every type (a stock part with no data).
static func zero() -> Dictionary:
	return {"kinetic": 0.0, "heat": 0.0, "emp": 0.0, "explosive": 0.0}
