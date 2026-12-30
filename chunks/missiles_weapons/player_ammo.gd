class_name PlayerAmmo
extends Node
## Finite ammo for a controls/ mech (controls/godot/scripts/mech.gd) without editing it.
##
## The mech keeps its own trigger, groups and rate of fire. This node runs after it every physics
## tick (process_physics_priority) and:
## - counts each slot's shots by its `cool` going up (the mech sets cool = 1/rof when a slot fires);
## - holds a slot's `cool` at the reload time while it reloads, and keeps it closed while dry, so
##   the mech's own `if w["cool"] > 0: continue` stops the gun;
## - clicks once per trigger pull on an empty gun, and when every active slot is dry, switches to
##   the next weapon group that still has rounds (mech.select_group);
## - refills from ammo points (crate, truck, garage) while the mech stands still beside one;
## - fills each slot's `hud` suffix (mech.gd shows it after the weapon name) and sets `ammo`, which
##   turns on the controls HUD's "[R] reload" hint; R (aux_up) reloads the active slots by hand;
## - draws its own panel with every slot and the resupply prompt.
##
##   var pa := PlayerAmmo.new(); add_child(pa); pa.attach(mech)    # loadout from the mech class
##   pa.add_supply(crate_node, "crate")

signal clicked(side: String)
signal switched(group: int, why: String)
signal resupplied(kind: String, rounds: int, kg: float)
signal reload_started(side: String)
signal reload_finishing(side: String)                 # RELOAD_DONE_LEAD s before the gun is ready

const GROUP_KINDS := ["arm", "missiles", "hip"]          # mech.gd KIND_ORDER; group 3 = all
## Ammo points: stock (kg of rounds it holds; -1 = no limit), rate (kg/s it can hand over), reach (m).
const SUPPLY := {
	"crate": {"stock_kg": 400.0, "rate_kg_s": 40.0, "reach_m": 6.0},
	"truck": {"stock_kg": 1500.0, "rate_kg_s": 60.0, "reach_m": 9.0},
	"garage": {"stock_kg": -1.0, "rate_kg_s": 150.0, "reach_m": 14.0},
}
const STILL_MS := 1.0                                     # resupply only while (nearly) standing
const RELOAD_DONE_LEAD := 0.9                             # sfx: the "done" sound's slam lands on ready

var mech: Node
var slots: Array = []            # {side, w (the mech's slot dict), ammo: PveAmmo, last_cool}
var supplies: Array = []         # {node, kind, stock_kg, rate_kg_s, reach_m, given_kg}
var trigger := Callable()        # side -> bool; default reads the Controls autoload
var reload_key := Callable()     # -> bool (just pressed); default: Controls "aux_up" (R)
var show_hud := Callable()       # -> bool; default: always
var events: Array = []
var reloads := 0
var t := 0.0
var _held := {"L": false, "R": false}
var _carry := {}                 # slot index -> kg handed over, not yet a whole round
var _label: Label


func _init() -> void:
	process_physics_priority = 100                        # after the host ticked the mech


## loadout: {"arm": weapon id, "hip": ..., "missiles": ...}, else the first library gun of the
## mech's class: autocannon on the arms (the slice re-casts arm rounds as autocannon), HMG on the
## hips and shoulders, a rocket pod in missile ports.
func attach(m: Node, loadout := {}) -> void:
	mech = m
	slots.clear()
	var cls: String = str(m.get("cls")) if m.get("cls") != null else "small"
	var def := {"arm": PveAmmo.first_of("autocannon", cls), "hip": PveAmmo.first_of("hmg", cls),
		"missiles": PveAmmo.first_of("rocket_pod", cls)}
	def.merge(loadout, true)
	for side in ["L", "R"]:
		for w in m.weapons[side]:
			var a := PveAmmo.make(def.get(w["kind"], def["arm"]))
			slots.append({"side": side, "w": w, "ammo": a, "last_cool": float(w["cool"])})
			w["ammo"] = true
	_hud()


func add_supply(node: Node3D, kind: String, stock_kg := NAN) -> Dictionary:
	var s: Dictionary = SUPPLY[kind].duplicate()
	s["node"] = node
	s["kind"] = kind
	s["given_kg"] = 0.0
	if not is_nan(stock_kg):
		s["stock_kg"] = stock_kg
	supplies.append(s)
	return s


func _trigger(side: String) -> bool:
	if trigger.is_valid():
		return trigger.call(side)
	var c := get_node_or_null("/root/Controls")
	return c != null and c.held("primary" if side == "L" else "secondary")


func _reload_pressed() -> bool:
	if reload_key.is_valid():
		return reload_key.call()
	var c := get_node_or_null("/root/Controls")
	return c != null and c.pressed("aux_up")


func _active(side: String) -> Array:
	var act: Array = mech.active_weapons(side)
	return slots.filter(func(s): return s["side"] == side and act.has(s["w"]))


func _physics_process(delta: float) -> void:
	if mech == null or not is_instance_valid(mech):
		return
	t += delta
	if _reload_pressed():
		for side in ["L", "R"]:
			for s in _active(side):
				if (s["ammo"] as PveAmmo).start_reload():
					reload_started.emit(side)
					reloads += 1
					events.append({"t": snappedf(t, 0.01), "what": "reload", "side": side, "kind": s["w"]["kind"]})
	for s in slots:
		var w: Dictionary = s["w"]
		var a: PveAmmo = s["ammo"]
		var r0 := a.reload_left
		if float(w["cool"]) > float(s["last_cool"]) + 1e-5:        # the mech fired this slot
			a.take(int(w.get("salvo", 1)))
		if r0 <= 0.0 and a.reload_left > 0.0:
			reload_started.emit(s["side"])
			reloads += 1
			r0 = a.reload_left
		a.tick(delta)
		if r0 > RELOAD_DONE_LEAD and a.reload_left <= RELOAD_DONE_LEAD and r0 > 0.0:
			reload_finishing.emit(s["side"])
		if not a.ready():
			# closed: the reload time, or a short hold while dry (re-armed every tick)
			w["cool"] = maxf(float(w["cool"]), a.reload_left if a.reload_left > 0.0 else 0.2)
		s["last_cool"] = float(w["cool"])
		w["hud"] = "  " + a.label()
	_dry_logic()
	_resupply(delta)
	_draw()


func _dry_logic() -> void:
	var all_dry := true
	for side in ["L", "R"]:
		var act := _active(side)
		var pulled := _trigger(side)
		if pulled and not _held[side] and not act.is_empty() and act.all(func(s): return not (s["ammo"] as PveAmmo).ready()):
			clicked.emit(side)
			events.append({"t": snappedf(t, 0.01), "what": "click", "side": side})
		_held[side] = pulled
		if act.any(func(s): return (s["ammo"] as PveAmmo).state() != PveAmmo.DRY):
			all_dry = false
	if all_dry and slots.any(func(s): return (s["ammo"] as PveAmmo).state() != PveAmmo.DRY):
		var g0: int = mech.group
		for k in range(1, 4):
			var g := (g0 + k) % 4
			if _group_has_ammo(g):
				mech.select_group(g)
				switched.emit(g, "dry")
				events.append({"t": snappedf(t, 0.01), "what": "switch", "from": g0, "to": g})
				break


func _group_has_ammo(g: int) -> bool:
	return slots.any(func(s): return (g == 3 or s["w"]["kind"] == GROUP_KINDS[g]) and (s["ammo"] as PveAmmo).state() != PveAmmo.DRY)


func _resupply(delta: float) -> void:
	var v: Vector3 = mech.velocity if "velocity" in mech else Vector3.ZERO
	if Vector2(v.x, v.z).length() > STILL_MS:
		return
	for sp in supplies:
		if not is_instance_valid(sp["node"]):
			continue
		if (sp["node"] as Node3D).global_position.distance_to(mech.global_position) > sp["reach_m"]:
			continue
		var budget: float = sp["rate_kg_s"] * delta
		if sp["stock_kg"] >= 0.0:
			budget = minf(budget, sp["stock_kg"] - sp["given_kg"])
		if budget <= 0.0:
			continue
		var gave_kg := 0.0
		var gave_n := 0
		var needy := slots.filter(func(s): return (s["ammo"] as PveAmmo).room() > 0)
		for s in needy:
			# the point's stock pays for the kg handed over; whole rounds land as their kg adds up
			var a: PveAmmo = s["ammo"]
			var i := slots.find(s)
			var share := budget / needy.size()
			var kg: float = _carry.get(i, 0.0) + share
			var whole := int(kg / a.round_kg())
			var k := a.add_rounds(whole)
			_carry[i] = kg - k * a.round_kg() if k == whole else 0.0
			gave_n += k
			gave_kg += share
		if gave_n > 0:
			sp["given_kg"] += gave_kg
			resupplied.emit(sp["kind"], gave_n, gave_kg)
			if events.is_empty() or events[-1].get("what") != "resupply" or events[-1].get("kind") != sp["kind"]:
				events.append({"t": snappedf(t, 0.01), "what": "resupply", "kind": sp["kind"], "rounds": 0, "kg": 0.0})
			events[-1]["rounds"] += gave_n
			events[-1]["kg"] = snappedf(events[-1]["kg"] + gave_kg, 0.1)


func full() -> bool:
	return slots.all(func(s): return (s["ammo"] as PveAmmo).room() == 0)


func summary() -> Array:
	return slots.map(func(s): return {"side": s["side"], "kind": s["w"]["kind"], "name": s["w"]["name"]}.merged((s["ammo"] as PveAmmo).to_dict()))


# ---- HUD ------------------------------------------------------------------------------------
func _hud() -> void:
	if _label:
		return
	var layer := CanvasLayer.new()
	layer.layer = 5
	add_child(layer)
	_label = Label.new()
	_label.anchor_left = 1.0
	_label.anchor_right = 1.0
	_label.anchor_top = 1.0
	_label.anchor_bottom = 1.0
	_label.offset_left = -430                            # above the controls HUD's throttle/heat bars
	_label.offset_top = -330
	_label.offset_right = -14
	_label.offset_bottom = -170
	_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	_label.vertical_alignment = VERTICAL_ALIGNMENT_BOTTOM
	_label.add_theme_font_size_override("font_size", 14)
	_label.add_theme_color_override("font_color", Color("ece6d6"))
	_label.add_theme_color_override("font_outline_color", Color(0, 0, 0, 0.85))
	_label.add_theme_constant_override("outline_size", 4)
	layer.add_child(_label)


func _draw() -> void:
	if _label == null:
		return
	_label.visible = show_hud.call() if show_hud.is_valid() else true
	if not _label.visible:
		return
	var lines := ["AMMO"]
	for side in ["L", "R"]:
		var act := _active(side)
		for s in slots.filter(func(x): return x["side"] == side):
			var a: PveAmmo = s["ammo"]
			lines.append("%s%s %-12s %s" % ["> " if act.has(s) else "  ", side, s["w"]["name"], a.label()])
	for sp in supplies:
		if is_instance_valid(sp["node"]) and (sp["node"] as Node3D).global_position.distance_to(mech.global_position) < sp["reach_m"] and not full():
			lines.append("resupplying at the %s — stand still" % sp["kind"])
	_label.text = "\n".join(lines)
