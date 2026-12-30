class_name PveAmmo
extends RefCounted
## One weapon's ammunition: a magazine, a reserve and a reload, from data/ammo.json
## (pve/tools/build_data.py: magazines per family, reserve from the ammo mass a mount carries).
##
##   var a := PveAmmo.make("hmg_small_006")
##   if a.ready(): a.take(1)          # one round (a missile salvo takes `salvo`)
##   a.tick(delta)                    # reload runs here
##   a.add_rounds(n)                  # resupply into the reserve, then the magazine

enum { READY, RELOADING, DRY }

static var _data := {}

var id := ""
var spec: Dictionary
var mag := 0
var reserve := 0
var mag_size := 1
var reserve_full := 0
var reload_s := 1.0
var reload_left := 0.0
var fired := 0
var dry_clicks := 0


static func data() -> Dictionary:
	if _data.is_empty():
		var dir: String = (PveAmmo as Script).resource_path.get_base_dir()
		_data = JSON.parse_string(FileAccess.get_file_as_string(dir + "/data/ammo.json"))
	return _data


## Spec for a library weapon id (weapons/, handheld/ or missiles/ launchers).
static func spec_of(weapon_id: String) -> Dictionary:
	var d := data()
	for table in ["weapons", "handheld", "missiles"]:
		if d[table].has(weapon_id):
			return d[table][weapon_id]
	return {}


## The first library weapon of a family and class ("autocannon", "small") — the slice's mech
## hardpoints don't say which library gun they carry.
static func first_of(family: String, cls: String) -> String:
	for table in ["weapons", "missiles"]:
		for k in data()[table]:
			var s: Dictionary = data()[table][k]
			if s["family"] == family and s["class"] == cls:
				return k
	return ""


## `fill` = share of a full load (0..1) the unit set out with: the magazine is filled first.
static func make(weapon_id: String, fill := 1.0) -> PveAmmo:
	var s := spec_of(weapon_id)
	if s.is_empty():
		return null
	var a := PveAmmo.new()
	a.id = weapon_id
	a.spec = s
	a.mag_size = int(s["mag"])
	a.reserve_full = int(s["reserve"])
	a.reload_s = float(s["reload_s"])
	var total := int(round((a.mag_size + a.reserve_full) * clampf(fill, 0.0, 1.0)))
	a.mag = mini(total, a.mag_size)
	a.reserve = total - a.mag
	return a


func state() -> int:
	if reload_left > 0.0:
		return RELOADING
	if mag <= 0 and reserve <= 0:
		return DRY
	return READY


func ready() -> bool:
	return reload_left <= 0.0 and mag > 0


func per_shot() -> int:
	return int(spec.get("salvo", 1))


## Take up to n rounds from the magazine; an empty magazine starts the reload. Returns rounds taken.
func take(n := 1) -> int:
	if not ready():
		return 0
	var k := mini(n, mag)
	mag -= k
	fired += k
	if mag <= 0:
		start_reload()
	return k


func start_reload() -> bool:
	if reload_left > 0.0 or reserve <= 0 or mag >= mag_size:
		return false
	reload_left = reload_s
	return true


func tick(delta: float) -> void:
	if reload_left > 0.0:
		reload_left -= delta
		if reload_left <= 0.0:
			reload_left = 0.0
			var k := mini(mag_size - mag, reserve)
			mag += k
			reserve -= k


func total() -> int:
	return mag + reserve


## Share of a full load left (0..1).
func fraction() -> float:
	return float(total()) / float(maxi(mag_size + reserve_full, 1))


## Rounds this weapon still has room for.
func room() -> int:
	return mag_size + reserve_full - total()


## Resupply n rounds: the reserve first; an empty magazine then reloads as normal.
func add_rounds(n: int) -> int:
	var k := mini(n, room())
	reserve += k
	if mag <= 0 and reload_left <= 0.0:
		start_reload()
	return k


func round_kg() -> float:
	return float(spec.get("round_kg", 0.1))


func label() -> String:
	match state():
		RELOADING:
			return "RELOAD %.1fs  +%d" % [reload_left, reserve]
		DRY:
			return "EMPTY"
	return "%d/%d  +%d" % [mag, mag_size, reserve]


func to_dict() -> Dictionary:
	return {"id": id, "mag": mag, "reserve": reserve, "fired": fired, "fraction": snappedf(fraction(), 0.001)}
