# weapons.gd — the armoury, as a data table.
#
# Every entry has to answer "what is this FOR", or it is just a damage number
# with a different colour. The roles are deliberately circular so no single
# fit wins:
#
#   FLAK     proximity-fused burst. Cannot miss, barely reaches. The answer to
#            fighters and the only real answer to missiles. Useless past 900 m.
#   MISSILE  seeking, long reach, defeats armour — and is defeated by flak. The
#            standoff answer to capitals, if you can get it past the screen.
#   GAUSS    hypervelocity slug. Flat trajectory, almost no lead, punches armour.
#            Slow to cycle, so a miss is expensive.
#   LASER    hits instantly. No lead, no travel time, no ammunition. Weak per
#            shot and it cooks the mounting, so it is chip damage forever.
#   PLASMA   slow, enormous, needs real lead. Melts anything it touches. The
#            gamble weapon.
#   EM       does no hull damage at all. Drops shields, blinds sensors and dumps
#            drive charge. Turns a fight into a capture, or a getaway.
#
# Capitals do not carry these to duel with. They carry dozens of flak and PD
# mounts to make a volume of space unusable, which is the only thing a ship that
# takes ninety seconds to turn can meaningfully do.
class_name Weapons

const HITSCAN := -1.0   # laser: arrives the instant it is fired

const TABLE := {
	"FLAK": {
		"name": "FLAK CANNON",
		"speed": 1400.0,
		"damage": 11.0,
		"interval": 0.30,
		"range": 900.0,
		"burst_radius": 85.0,   # proximity fuse; does not need to hit
		"shield_mult": 0.6,
		"hull_mult": 0.7,
		"colour": Color(1.0, 0.72, 0.30),
		"role": "anti-fighter, anti-missile screen",
	},
	"MISSILE": {
		"name": "MISSILE",
		"speed": 340.0,          # launch speed; it accelerates
		"accel": 240.0,
		"damage": 140.0,
		"interval": 2.4,
		"range": 6000.0,
		"turn_rate": 95.0,       # degrees/sec of seeking
		"health": 6.0,           # flak can shoot it down
		"shield_mult": 0.8,
		"hull_mult": 1.6,
		"colour": Color(1.0, 0.85, 0.6),
		"role": "standoff strike, defeated by point defence",
	},
	"GAUSS": {
		"name": "GAUSS DRIVER",
		"speed": 4200.0,         # so fast the lead is nearly zero
		"damage": 52.0,
		"interval": 1.35,
		"range": 3200.0,
		"shield_mult": 0.55,     # kinetic slugs are poor against fields
		"hull_mult": 1.75,       # and excellent against plate
		"colour": Color(0.85, 0.9, 1.0),
		"role": "armour piercing, punishing to miss with",
	},
	"LASER": {
		"name": "PULSE LASER",
		"speed": HITSCAN,
		"damage": 7.0,
		"interval": 0.16,
		"range": 1800.0,
		"heat": 0.09,            # per shot; mounts cook and must cool
		"shield_mult": 1.35,     # fields absorb it poorly
		"hull_mult": 0.65,
		"colour": Color(0.45, 1.0, 0.55),
		"role": "no lead, no ammunition, never decisive",
	},
	"PLASMA": {
		"name": "PLASMA THROWER",
		"speed": 620.0,          # slow enough that a crossing target can dodge
		"damage": 165.0,
		"interval": 1.9,
		"range": 1400.0,
		"shield_mult": 1.1,
		"hull_mult": 1.5,
		"colour": Color(0.75, 0.45, 1.0),
		"role": "the gamble: devastating, and easy to waste",
	},
	# --- naval electronic warfare ---------------------------------------------
	# Navies carry these and freelancers mostly do not, which is a large part of
	# why a naval flight is frightening out of proportion to its size.
	"DISRUPTOR": {
		"name": "SYSTEM DISRUPTOR",
		"speed": 2400.0,
		"damage": 0.0,
		"interval": 4.0,
		"range": 2600.0,
		"tether_down": Drones.TETHER_DISRUPT_SECONDS,
		"blind_seconds": 4.0,
		"colour": Color(0.6, 0.9, 1.0),
		# The answer to a drone flight. Do not shoot twenty drones; cut the beam
		# feeding them and let their own power budget do the work.
		"role": "cuts charging tethers; disables a whole drone flight at once",
	},
	"TETHER": {
		"name": "GRAPPLE LANCE",
		"speed": 900.0,
		"damage": 0.0,
		"interval": 6.0,
		"range": 1100.0,
		"drain_per_sec": 34.0,   # bleeds the target's power while attached
		"drag": 0.35,            # and physically holds them back
		"colour": Color(0.95, 0.95, 0.4),
		# The tazer. A cable, not a beam: it is for people who are running.
		"role": "stops a runner by draining them, not by killing them",
	},

	# --- capital grade --------------------------------------------------------
	# The heavy end. These are not scaled-up fighter guns; they change what the
	# ship is for.
	"SPINAL": {
		"name": "SPINAL LANCE",
		"speed": 9000.0,
		"damage": 4200.0,
		"interval": 16.0,
		"range": 14000.0,
		"fixed": true,           # bolted to the keel. It does not traverse.
		"shield_mult": 0.9,
		"hull_mult": 2.2,
		"colour": Color(0.7, 0.95, 1.0),
		# THIS is what makes a battleship feel like a battleship. The gun cannot
		# turn, so aiming it means aiming eight hundred metres of hull at 2 deg/s.
		# Ninety seconds to come about stops being an annoyance and becomes the
		# entire tactical problem — you commit to a firing line minutes early and
		# live with it.
		"role": "aim the ship, not the gun",
	},
	"SIEGE": {
		"name": "SIEGE TORPEDO",
		"speed": 180.0,
		"accel": 90.0,
		"damage": 2600.0,
		"interval": 22.0,
		"range": 18000.0,
		"turn_rate": 12.0,       # barely steers; meant for things that cannot dodge
		"health": 40.0,          # tough, but a flak screen will still kill it
		"shield_mult": 1.0,
		"hull_mult": 2.6,
		"colour": Color(1.0, 0.55, 0.35),
		"role": "station and capital breaker, hopeless against anything nimble",
	},
	"BATTERY": {
		"name": "MAIN BATTERY",
		"speed": 2600.0,
		"damage": 190.0,
		"interval": 3.4,
		"range": 6500.0,
		"shield_mult": 0.85,
		"hull_mult": 1.4,
		"colour": Color(1.0, 0.8, 0.5),
		"role": "capital broadside; will not track a fighter",
	},
	"EM": {
		"name": "EM LANCE",
		"speed": 2100.0,
		"damage": 0.0,           # none. That is the point.
		"interval": 1.6,
		"range": 1600.0,
		"shield_strip": 55.0,    # dumps shields outright
		"blind_seconds": 6.0,    # degrades their sensors
		"drive_dump": 0.45,      # bleeds charge off a spooling ramp drive
		"colour": Color(0.5, 0.85, 1.0),
		"role": "disables rather than kills; enables capture and escape",
	},
}


static func get_def(id: String) -> Dictionary:
	return TABLE.get(id, TABLE["LASER"])


static func damage_against(id: String, amount: float, vs_shield: bool) -> float:
	var d := get_def(id)
	var m: float = d.get("shield_mult", 1.0) if vs_shield else d.get("hull_mult", 1.0)
	return amount * m


# Time for a shot to reach `distance`. Hitscan is zero, which is the whole
# advantage of a laser — there is nothing to lead.
static func flight_time(id: String, distance: float) -> float:
	var d := get_def(id)
	var s: float = d["speed"]
	if s <= 0.0:
		return 0.0
	if d.has("accel"):
		# v0*t + 0.5*a*t^2 = distance
		var a: float = d["accel"]
		return (-s + sqrt(s * s + 2.0 * a * distance)) / a
	return distance / s


# Sustained damage per second, ignoring travel and accuracy. Used for balance
# assertions rather than by the game itself.
# What a yard charges to fit one. Derived rather than tabled, so an eleventh
# gun added tomorrow is priced the moment it exists: you pay for sustained
# damage and you pay for reach, and reach is the more expensive of the two.
const COST_PER_DPS := 260.0
const COST_PER_METRE := 6.0

static func cost(id: String) -> float:
	var d := get_def(id)
	if d.is_empty():
		return 0.0
	# The utility guns do no damage at all and would otherwise be free.
	var rate: float = maxf(dps(id), 12.0)
	return rate * COST_PER_DPS + float(d.get("range", 0.0)) * COST_PER_METRE


static func dps(id: String) -> float:
	var d := get_def(id)
	return float(d["damage"]) / float(d["interval"])
