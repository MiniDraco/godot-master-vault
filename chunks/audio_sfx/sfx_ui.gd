extends Node
## UI sounds for SfxHooks (slice_sfx.gd), without editing the UI modules: every BaseButton and
## Slider in the tree is voiced as it appears (click / toggle / hover), and a few game states are
## polled or their signals connected. Runs while the tree is paused (menus).
##
## - Buttons: pressed -> ui_click (ui_toggle for CheckBox/CheckButton), mouse_entered -> ui_hover,
##   Slider drag_ended -> ui_click. A control with meta "no_sfx" is left alone.
## - Pause menu (main.ui.paused): ui_open / ui_close.  Toasts (main.ui._toast text): ui_notify.
## - PlayerAmmo.switched -> ui_toggle, resupplied -> ui_confirm.  NavGuide.arrived -> ui_notify,
##   rerouted -> ui_toggle.  PveSliceBridge.disabled (mech knocked out) -> mech_disabled_alarm.

const HOVER_GAP_MS := 60             # hover spam guard when the mouse sweeps a list

var hooks: Node
var stats := {"clicks": 0, "hovers": 0, "opens": 0, "notifies": 0, "alarms": 0, "hooked": 0}
var _paused := false
var _toast_text := ""
var _disabled := false
var _hover_ms := 0
var _connected := {}


func setup(h: Node) -> void:
	hooks = h
	process_mode = Node.PROCESS_MODE_ALWAYS
	get_tree().node_added.connect(_on_node_added)
	_scan(get_tree().root)


func _scan(n: Node) -> void:
	_on_node_added(n)
	for c in n.get_children():
		_scan(c)


func _on_node_added(n: Node) -> void:
	if not (n is BaseButton or n is Slider) or n.has_meta("no_sfx"):
		return
	if n is BaseButton:
		var b := n as BaseButton
		if b is CheckBox or b is CheckButton:
			b.toggled.connect(func(_on: bool) -> void: _ui("ui_toggle"))
		else:
			b.pressed.connect(func() -> void: _ui("ui_click"))
		b.mouse_entered.connect(_hover)
	else:
		(n as Slider).drag_ended.connect(func(_changed: bool) -> void: _ui("ui_click"))
	stats["hooked"] += 1


func _hover() -> void:
	var now := Time.get_ticks_msec()
	if now - _hover_ms < HOVER_GAP_MS:
		return
	_hover_ms = now
	stats["hovers"] += 1
	hooks._play("ui_hover", Vector3.ZERO)


func _ui(id: String) -> void:
	if id == "ui_click" or id == "ui_toggle":
		stats["clicks"] += 1
	hooks._play(id, Vector3.ZERO)


func _process(_delta: float) -> void:
	var main: Node = hooks.main
	var ui = main.get("ui")
	if ui != null and is_instance_valid(ui):
		var p := bool(ui.get("paused"))
		if p != _paused:
			_paused = p
			stats["opens"] += 1
			_ui("ui_open" if p else "ui_close")
		var t = ui.get("_toast")
		if t != null and is_instance_valid(t):
			var txt: String = t.text if t.visible else ""
			if txt != "" and txt != _toast_text:
				stats["notifies"] += 1
				_ui("ui_notify")
			_toast_text = txt
	var b = main.get("pve")
	if b != null and is_instance_valid(b):
		var d := bool(b.get("disabled"))
		if d and not _disabled:
			stats["alarms"] += 1
			_ui("mech_disabled_alarm")
		_disabled = d
		_connect(b.get("ammo"), {"switched": func(_g: int, _why: String) -> void: _ui("ui_toggle"),
			"resupplied": func(_k: String, _r: int, _kg: float) -> void: _ui("ui_confirm")})
	var nav = main.get("nav")
	if nav != null and is_instance_valid(nav) and nav.get("guide") != null:
		_connect(nav.guide, {"arrived": func(_l: String) -> void: _ui("ui_notify"),
			"rerouted": func(_r: String) -> void: _ui("ui_toggle")})


func _connect(src, sigs: Dictionary) -> void:
	if src == null or not is_instance_valid(src) or _connected.has(src):
		return
	_connected[src] = true
	for s in sigs:
		if src.has_signal(s):
			src.connect(s, sigs[s])
