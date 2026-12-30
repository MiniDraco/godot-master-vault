class_name InfantryWeapon
extends RefCounted
## One carried weapon: its magazine, fire mode, rate of fire and reload, drawing reserve rounds from
## the pilot's ammo pools (PilotGear.ammo by calibre). Same verbs and HUD text as the mech's
## PveAmmo: "mag/size +reserve", "RELOAD 1.2s", "EMPTY"; R reloads, an empty magazine reloads itself.
##
##   var w := InfantryWeapon.make("carbine", gear)
##   if w.can_fire(): w.fire()            # one round out of the magazine
##   w.tick(delta)                         # rate-of-fire cooldown and the reload

enum { READY, RELOADING, DRY }

var id := ""
var spec: Dictionary
var gear: PilotGear
var cal := ""
var mag := 0.0                   # rounds in the weapon (the torch: seconds of gas)
var mag_size := 1
var cool := 0.0
var reload_left := 0.0
var reload_total := 0.0
var mode := 0
var fired := 0
var reloads := 0
var dry_clicks := 0


static func make(weapon_id: String, g: PilotGear, full := true) -> InfantryWeapon:
	var s := InfantryDB.weapon(weapon_id)
	if s.is_empty():
		return null
	var w := InfantryWeapon.new()
	w.id = weapon_id
	w.spec = s
	w.gear = g
	w.cal = str(s["calibre"])
	w.mag_size = int(s["mag"])
	if full:
		w.mag = float(w.mag_size)
	return w


## Rounds one reserve unit fills: a cartridge of torch gas fills the whole tank, else one round.
func per_unit() -> float:
	return float(mag_size) if cal == "torch_gas" else 1.0


## Magazine use per shot: the torch burns a quarter second per tick, guns use a round.
func per_shot() -> float:
	return 60.0 / float(spec["rpm"]) if cal == "torch_gas" else 1.0


func reserve() -> int:
	return gear.count(cal) if gear else 0


func state() -> int:
	if reload_left > 0.0:
		return RELOADING
	if mag < per_shot() - 1e-4 and reserve() <= 0:
		return DRY
	return READY


func can_fire() -> bool:
	return reload_left <= 0.0 and cool <= 0.0 and mag >= per_shot() - 1e-4


func auto() -> bool:
	var modes: Array = spec["modes"]
	return str(modes[mode % modes.size()]) in ["auto", "hold"]


func mode_name() -> String:
	var modes: Array = spec["modes"]
	return str(modes[mode % modes.size()])


func next_mode() -> void:
	mode = (mode + 1) % (spec["modes"] as Array).size()


func fire() -> bool:
	if not can_fire():
		return false
	mag = maxf(mag - per_shot(), 0.0)
	cool = 60.0 / float(spec["rpm"])
	fired += 1
	if mag < per_shot() - 1e-4:
		start_reload()
	return true


## R, or an empty magazine. A round still in the chamber makes it the quicker tactical reload.
func start_reload() -> bool:
	if reload_left > 0.0 or reserve() <= 0 or mag >= float(mag_size) - 1e-4:
		return false
	reload_total = float(spec["reload_tactical_s"] if mag >= per_shot() else spec["reload_s"])
	reload_left = reload_total
	reloads += 1
	return true


func tick(delta: float) -> void:
	cool = maxf(cool - delta, 0.0)
	if reload_left > 0.0:
		reload_left -= delta
		if reload_left <= 0.0:
			reload_left = 0.0
			var need := float(mag_size) - mag
			var units := int(ceil(need / per_unit() - 1e-4))
			var got := gear.take_ammo(cal, units) if gear else 0
			mag = minf(mag + got * per_unit(), float(mag_size))


func cancel_reload() -> void:
	reload_left = 0.0


func label() -> String:
	match state():
		RELOADING:
			return "RELOAD %.1fs  +%d" % [reload_left, reserve()]
		DRY:
			return "EMPTY"
	if cal == "torch_gas":
		return "gas %ds  +%d" % [int(ceil(mag)), reserve()]
	return "%d/%d  +%d" % [int(mag), mag_size, reserve()]


func to_dict() -> Dictionary:
	return {"id": id, "mag": snappedf(mag, 0.01), "reserve": reserve(), "fired": fired, "reloads": reloads, "mode": mode_name()}
