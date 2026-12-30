class_name ImmCockpit
extends Node3D
## The cockpit you see from the pilot's eye in first person: a faceted window
## ring with struts, a header and a sill, glass panes (glass.gdshader: grime,
## scratches, reflections, dust and rain hooks), a dash carrying cockpit/
## library items (gauges driven live, one screen showing a status page) and a
## few HUD symbols on the glass (conformal compass ticks and a legs marker).
##
## Built around the eye, in a frame where -Z is the view at rest, +Y up. It
## is parented to the eye's parent (the mech's head), so it rides the chassis:
## every dip, nod and sway of the body moves the frame, and the camera's share
## of that motion is the comfort setting (immersion.gd).
##
## Scale by class (RESEARCH.md §4): small = a cramped slot about 0.4 m from the
## eye with cheek windows down to the arms; mid = a three-pane canopy about
## 0.8 m out; giant = a bridge about 2 m out with a console row, a crew seat
## and overhead beams. The middle of the view is always clear:
## the centre pane is at least +-25 deg wide and the band +12 / -15 deg is open.

## facets: [from deg, to deg, "W" window | "F" solid, top deg, bottom deg] (+ = right)
const CLASSES := {
	"small": {"d": 0.42, "floor": -0.5, "ceil": 0.3, "strut": 0.026, "lip": 0.016, "color": Color(0.27, 0.25, 0.19),
		"facets": [[-115, -62, "F"], [-62, -30, "W", 11, -38], [-30, 30, "W", 20, -17], [30, 62, "W", 11, -38], [62, 115, "F"]],
		"dash": {"z": 0.27, "y": -0.21, "w": 0.56, "h": 0.14, "tilt": 55.0}, "light": 0.5, "wear": 0.35},
	"mid": {"d": 0.82, "floor": -1.0, "ceil": 0.6, "strut": 0.045, "lip": 0.028, "color": Color(0.56, 0.57, 0.56),
		"facets": [[-115, -66, "F"], [-66, -27, "W", 20, -40], [-27, 27, "W", 24, -20], [27, 66, "W", 20, -40], [66, 115, "F"]],
		"dash": {"z": 0.55, "y": -0.36, "w": 1.0, "h": 0.26, "tilt": 50.0}, "light": 0.9, "wear": 0.1},
	"giant": {"d": 2.1, "floor": -1.55, "ceil": 1.35, "strut": 0.09, "lip": 0.06, "color": Color(0.30, 0.33, 0.25),
		"facets": [[-115, -74, "F"], [-74, -50, "W", 15, -30], [-50, -26, "W", 16, -22], [-26, 26, "W", 17, -16],
			[26, 50, "W", 16, -22], [50, 74, "W", 15, -30], [74, 115, "F"]],
		"dash": {"z": 0.5, "y": -0.45, "w": 1.3, "h": 0.3, "tilt": 45.0}, "light": 1.6, "wear": 0.22},
}
const HUD_COLOR := Color(1.0, 0.72, 0.3, 0.9)
const GLASS_DRY := preload("res://modules/immersion/glass.gdshader")
const GLASS_WET := preload("res://modules/immersion/glass_wet.gdshader")

var cls := "small"
var C: Dictionary
var ws := ""
var glass_mats: Array[ShaderMaterial] = []
var driven: Array = []              # [node, rest Transform3D, joint dict, channel]
var status_vp: SubViewport
var _status: Label
var _stride: Line2D
var _stride_pts: Array = []
var _ticks: Array = []              # [Label3D, heading deg]
var _legs: Label3D
var _hud_r := 0.4
var _hud_top := 10.0
var _pane_half := 25.0
var _frame_mat: StandardMaterial3D
var _dark_mat: StandardMaterial3D
var _bolts: PackedVector3Array = PackedVector3Array()
var _light: OmniLight3D
var _tick := 0
var _peak_imp := 0.0
var _weather_set := Vector3(-1, -1, -1)
var _strength_set := -1.0
var _sun_set := Vector3.ZERO
var data := {}                      # last readout (speed, throttle, heat, heading, pitch, roll, twist)


static func make(mech_class: String, workspace: String) -> ImmCockpit:
	var c := ImmCockpit.new()
	c.cls = mech_class if CLASSES.has(mech_class) else "small"
	c.C = CLASSES[c.cls]
	c.ws = workspace
	c.name = "cockpit_" + c.cls
	c._build()
	return c


func _ang(a_deg: float, r: float, y: float) -> Vector3:
	var a := deg_to_rad(a_deg)
	return Vector3(sin(a) * r, y, -cos(a) * r)


func _build() -> void:
	_frame_mat = StandardMaterial3D.new()
	_frame_mat.albedo_color = C["color"]
	_frame_mat.roughness = 0.72
	_frame_mat.metallic = 0.35
	_frame_mat.cull_mode = BaseMaterial3D.CULL_DISABLED
	var nt := NoiseTexture2D.new()                  # paint mottle, triplanar so it needs no UVs
	nt.width = 256
	nt.height = 256
	nt.seamless = true
	var fn := FastNoiseLite.new()
	fn.frequency = 0.03
	nt.noise = fn
	nt.color_ramp = Gradient.new()
	var lo := 1.0 - float(C.get("wear", 0.25))
	nt.color_ramp.set_color(0, Color(lo, lo, lo))
	nt.color_ramp.set_color(1, Color(1.0, 1.0, 1.0))
	_frame_mat.albedo_texture = nt
	_frame_mat.uv1_triplanar = true
	_frame_mat.uv1_scale = Vector3.ONE * (10.0 / C["d"])
	_dark_mat = StandardMaterial3D.new()
	_dark_mat.albedo_color = Color(0.06, 0.06, 0.06)
	_dark_mat.roughness = 0.9
	_dark_mat.cull_mode = BaseMaterial3D.CULL_DISABLED
	_shell()
	_dash()
	_glass_hud()
	if cls == "giant":
		_bridge()
	_bolt_mesh()
	_light = OmniLight3D.new()                       # cabin light: the frame is otherwise in the head's shadow
	_light.light_color = Color(1.0, 0.86, 0.68)
	_light.light_energy = C["light"]
	_light.omni_range = C["d"] * 2.2
	_light.shadow_enabled = false
	_light.position = Vector3(0, C["ceil"] * 0.8, 0.15)
	add_child(_light)
	for n in _walk(self):
		if n is GeometryInstance3D:
			n.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF


# ---- shell: window ring, struts, header, sill, floor, ceiling -----------------
func _shell() -> void:
	var d: float = C["d"]
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	var floor_y: float = C["floor"]
	var ceil_y: float = C["ceil"]
	var back := 0.6                                  # floor and ceiling run back past the eye
	var facets: Array = C["facets"]
	var pane_i := 0
	for i in facets.size():
		var f: Array = facets[i]
		var a0: float = f[0]
		var a1: float = f[1]
		var p0 := _ang(a0, d, 0)
		var p1 := _ang(a1, d, 0)
		if f[2] == "F":
			_quad(st, Vector3(p0.x, floor_y, p0.z), Vector3(p1.x, floor_y, p1.z), Vector3(p1.x, ceil_y, p1.z), Vector3(p0.x, ceil_y, p0.z))
		else:
			var yt := d * tan(deg_to_rad(f[3]))
			var yb := d * tan(deg_to_rad(f[4]))
			# the facet's chord is nearer than d in the middle; heights are taken at the corners
			_quad(st, Vector3(p0.x, yt, p0.z), Vector3(p1.x, yt, p1.z), Vector3(p1.x, ceil_y, p1.z), Vector3(p0.x, ceil_y, p0.z))
			_quad(st, Vector3(p0.x, floor_y, p0.z), Vector3(p1.x, floor_y, p1.z), Vector3(p1.x, yb, p1.z), Vector3(p0.x, yb, p0.z))
			_pane(p0, p1, yt, yb, pane_i)
			pane_i += 1
			# frame lips along the top and bottom edge, struts at both sides
			_bar(Vector3(p0.x, yt, p0.z), Vector3(p1.x, yt, p1.z), C["lip"])
			_bar(Vector3(p0.x, yb, p0.z), Vector3(p1.x, yb, p1.z), C["lip"] * 1.4)
			_strut(a0, yb, yt)
			_strut(a1, yb, yt)
		# floor and ceiling wedges for this facet
		_tri(st, Vector3(p0.x, floor_y, p0.z), Vector3(p1.x, floor_y, p1.z), Vector3(0, floor_y, back))
		_tri(st, Vector3(p0.x, ceil_y, p0.z), Vector3(p1.x, ceil_y, p1.z), Vector3(0, ceil_y, back))
	st.generate_normals()
	var mi := MeshInstance3D.new()
	mi.name = "shell"
	mi.mesh = st.commit()
	mi.material_override = _frame_mat
	add_child(mi)
	# a few ribs across the ceiling, a grab bar, a sun visor strip over the centre pane
	for k in 3:
		var z := -d * (0.25 + 0.3 * k)
		_box(Vector3(0, ceil_y - C["lip"] * 0.6, z), Vector3(d * 2.4, C["lip"] * 1.2, C["lip"] * 1.5), _frame_mat)


func _quad(st: SurfaceTool, a: Vector3, b: Vector3, c: Vector3, e: Vector3) -> void:
	_tri(st, a, b, c)
	_tri(st, a, c, e)


func _tri(st: SurfaceTool, a: Vector3, b: Vector3, c: Vector3) -> void:
	# wind so the face looks at the eye (origin); Godot's front faces are clockwise
	var n := (b - a).cross(c - a)
	if n.dot(-(a + b + c) / 3.0) > 0.0:
		st.add_vertex(a)
		st.add_vertex(c)
		st.add_vertex(b)
	else:
		st.add_vertex(a)
		st.add_vertex(b)
		st.add_vertex(c)


func _box(pos: Vector3, sz: Vector3, mat: Material, basis := Basis()) -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	var bm := BoxMesh.new()
	bm.size = sz
	mi.mesh = bm
	mi.material_override = mat
	mi.transform = Transform3D(basis, pos)
	add_child(mi)
	return mi


func _strut(a_deg: float, yb: float, yt: float) -> void:
	var d: float = C["d"]
	var w: float = C["strut"]
	var p := _ang(a_deg, d + w * 0.2, (yt + yb) * 0.5)
	_box(p, Vector3(w, yt - yb + C["lip"] * 2.0, w * 1.3), _frame_mat, Basis(Vector3.UP, -deg_to_rad(a_deg)))
	var n := int((yt - yb) / (0.08 * d / 0.42)) + 1
	for k in n:
		var y := lerpf(yb, yt, (k + 0.5) / n)
		_bolts.append(_ang(a_deg, d - w * 0.5, y))


func _bar(a: Vector3, b: Vector3, h: float) -> void:
	var mid := (a + b) * 0.5
	var along := b - a
	var basis := Basis(Vector3.UP, atan2(-along.z, along.x))
	_box(mid, Vector3(along.length() + C["strut"], h, C["strut"] * 1.2), _frame_mat, basis)
	var n := int(along.length() / (0.1 * C["d"] / 0.42)) + 1
	var inward: Vector3 = -mid.normalized() * C["strut"] * 0.6
	for k in n:
		_bolts.append(a.lerp(b, (k + 0.5) / n) + inward)


func _bolt_mesh() -> void:
	var mm := MultiMesh.new()
	mm.transform_format = MultiMesh.TRANSFORM_3D
	var cm := CylinderMesh.new()
	var r: float = C["strut"] * 0.12
	cm.top_radius = r
	cm.bottom_radius = r * 1.1
	cm.height = r * 0.8
	cm.radial_segments = 6
	cm.rings = 1
	mm.mesh = cm
	mm.instance_count = _bolts.size()
	for i in _bolts.size():
		var p: Vector3 = _bolts[i]
		var toward := -Vector3(p.x, 0, p.z).normalized()       # bolt heads face the eye
		var basis := Basis.looking_at(toward, Vector3.UP) * Basis(Vector3.RIGHT, PI / 2)
		mm.set_instance_transform(i, Transform3D(basis, p))
	var mmi := MultiMeshInstance3D.new()
	mmi.name = "bolts"
	mmi.multimesh = mm
	var bm := StandardMaterial3D.new()
	bm.albedo_color = (C["color"] as Color).darkened(0.35)
	bm.metallic = 0.7
	bm.roughness = 0.45
	mmi.material_override = bm
	add_child(mmi)


func _pane(p0: Vector3, p1: Vector3, yt: float, yb: float, idx: int) -> void:
	var inset := -(p0 + p1).normalized() * 0.0          # glass in the strut plane
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	var c := [Vector3(p0.x, yt, p0.z), Vector3(p1.x, yt, p1.z), Vector3(p1.x, yb, p1.z), Vector3(p0.x, yb, p0.z)]
	var uv := [Vector2(0, 0), Vector2(1, 0), Vector2(1, 1), Vector2(0, 1)]
	var n: Vector3 = (c[1] - c[0]).cross(c[3] - c[0]).normalized()
	if n.dot(-c[0]) < 0:
		n = -n
	for k in [0, 1, 2, 0, 2, 3]:
		st.set_normal(n)
		st.set_uv(uv[k])
		st.set_uv2(Vector2(float(idx) + 0.37, 0))
		st.add_vertex(c[k] + inset)
	var mi := MeshInstance3D.new()
	mi.name = "glass_%d" % idx
	mi.mesh = st.commit()
	var mat := ShaderMaterial.new()
	mat.shader = GLASS_DRY
	mat.set_meta("pane_size", Vector2((c[1] - c[0]).length(), yt - yb))
	mat.set_shader_parameter("pane_size", mat.get_meta("pane_size"))
	mi.material_override = mat
	glass_mats.append(mat)
	add_child(mi)


# ---- dash: a sloped slab with library items -----------------------------------
func _dash() -> void:
	var D: Dictionary = C["dash"]
	var tilt := deg_to_rad(D["tilt"])
	# slab frame: +Y up the slope toward the window, +Z out of the face toward the eye
	var basis := Basis(Vector3.RIGHT, -(PI / 2 - tilt))
	var centre := Vector3(0, D["y"], -D["z"])
	var thick := 0.05
	_box(centre - basis.z * thick * 0.5, Vector3(D["w"], D["h"], thick), _frame_mat, basis)
	# a glare shield lip over the instruments
	_box(centre + basis.y * D["h"] * 0.5 + basis.z * D["h"] * 0.12, Vector3(D["w"] * 0.9, D["h"] * 0.05, D["h"] * 0.25), _dark_mat, basis)
	# fill from the slab down to the floor so it reads as a console, not a shelf
	var low: Vector3 = centre - basis.y * D["h"] * 0.5
	_box(Vector3(0, (low.y + C["floor"]) * 0.5, low.z - 0.03), Vector3(D["w"], low.y - C["floor"], 0.06), _frame_mat)
	var layouts: Dictionary = JSON.parse_string(FileAccess.get_file_as_string("res://modules/immersion/dash.json"))
	var lay: Dictionary = layouts.get(cls, {})
	for it in lay.get("items", []):
		var pos: Vector3 = centre + basis.x * float(it["x"]) + basis.y * float(it["y"])
		var node := _item(it["path"], Transform3D(basis, pos))
		if node and it.get("live", false):
			_live_screen(node)
	if cls == "giant" and lay.has("crew_seat"):
		_item(lay["crew_seat"], Transform3D(Basis(Vector3.UP, PI * 0.9), Vector3(-1.25, C["floor"], -0.5)))


## One library item; its panel origin is the footprint centre, +Z out of the face.
func _item(rel: String, xf: Transform3D) -> Node3D:
	var r := Rig.load_glb(ws.path_join(rel))
	if r == null:
		return null
	r.root.transform = xf
	add_child(r.root)
	var nm := rel.get_file().get_basename()
	var gauge := 0
	for n in r.ex:
		var j = r.ex[n].get("joint")
		if j is Dictionary and str(j.get("input", "")) == "driven":
			driven.append([r.nodes[n], r.rest[n], j, _channel(nm, n, j, gauge)])
			gauge += 1
	return r.root


func _channel(item: String, node: String, j: Dictionary, idx: int) -> String:
	var note := str(j.get("note", "")) + " " + node
	if note.contains("heading"): return "heading"
	if note.contains("ball pitch") or node == "pitch": return "pitch"
	if note.contains("ball roll") or node == "roll": return "roll"
	if node.contains("hour"): return "hour"
	if node.contains("minute"): return "minute"
	if node.contains("second"): return "second"
	return ["speed", "heat", "throttle", "stride"][idx % 4]


func _live_screen(item: Node3D) -> void:
	var scr: Node = item.find_child("screen", true, false)
	if not scr is MeshInstance3D:
		return
	status_vp = SubViewport.new()
	status_vp.size = Vector2i(320, 240)
	status_vp.transparent_bg = false
	status_vp.render_target_update_mode = SubViewport.UPDATE_ONCE
	add_child(status_vp)
	var bg := ColorRect.new()
	bg.color = Color(0.02, 0.03, 0.02)
	bg.size = Vector2(320, 240)
	status_vp.add_child(bg)
	_status = Label.new()
	_status.position = Vector2(10, 6)
	_status.add_theme_font_size_override("font_size", 19)
	_status.add_theme_color_override("font_color", HUD_COLOR)
	status_vp.add_child(_status)
	_stride = Line2D.new()
	_stride.width = 2.0
	_stride.default_color = HUD_COLOR
	status_vp.add_child(_stride)
	var mat := StandardMaterial3D.new()
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.albedo_texture = status_vp.get_texture()
	mat.albedo_color = Color(1.25, 1.25, 1.25)
	(scr as MeshInstance3D).material_override = mat


# ---- HUD on the glass -----------------------------------------------------------
func _glass_hud() -> void:
	var facets: Array = C["facets"]
	var centre: Array = facets[facets.size() / 2]
	_pane_half = minf(absf(centre[0]), absf(centre[1]))
	_hud_top = float(centre[3]) - 3.0
	_hud_r = C["d"] * 0.97
	for h in range(0, 360, 15):
		var l := _label("N" if h == 0 else ("E" if h == 90 else ("S" if h == 180 else ("W" if h == 270 else "%03d" % h))), 0.75 if h % 90 else 1.0)
		_ticks.append([l, float(h)])
	_legs = _label("^ LEGS", 0.7)


func _label(text: String, s: float) -> Label3D:
	var l := Label3D.new()
	l.text = text
	l.font_size = 40
	l.pixel_size = 0.0011 * C["d"] * s
	l.modulate = HUD_COLOR
	l.outline_size = 0
	l.shaded = false
	l.double_sided = false
	l.no_depth_test = true
	l.render_priority = 10
	l.fixed_size = false
	add_child(l)
	return l


func _place(l: Label3D, a_deg: float, e_deg: float) -> void:
	var p := Vector3(sin(deg_to_rad(a_deg)), tan(deg_to_rad(e_deg)), -cos(deg_to_rad(a_deg))) * _hud_r
	l.transform = Transform3D(Basis(Vector3.UP, -deg_to_rad(a_deg)), p)


# ---- per tick ---------------------------------------------------------------------
## d: heading (deg, compass), legs (deg, legs relative to view), speed, top, throttle,
## heat, pitch, roll (deg), impact (0 or this tick's footfall size), time.
func update(d: Dictionary, dt: float) -> void:
	data = d
	var heading: float = d.get("heading", 0.0)
	for t in _ticks:
		var rel := wrapf(t[1] - heading, -180.0, 180.0)
		var l: Label3D = t[0]
		l.visible = absf(rel) < _pane_half - 3.0
		if l.visible:
			_place(l, rel, _hud_top)
	var legs: float = d.get("legs", 0.0)
	_legs.visible = absf(legs) > 2.0
	if _legs.visible:
		_place(_legs, clampf(-legs, -_pane_half + 4.0, _pane_half - 4.0), _hud_top - 3.0)
	var sp: float = d.get("speed", 0.0)
	var top: float = maxf(d.get("top", 1.0), 0.1)
	for g in driven:
		var node: Node3D = g[0]
		var rest: Transform3D = g[1]
		var j: Dictionary = g[2]
		var v := 0.0                      # 0..1 of the joint range, or degrees for spin/attitude
		match g[3]:
			"heading": v = heading / 360.0
			"pitch": v = 0.5 + clampf(d.get("pitch", 0.0) * 4.0 / 120.0, -0.5, 0.5)
			"roll": v = 0.5 + clampf(d.get("roll", 0.0) * 6.0 / 360.0, -0.5, 0.5)
			"speed": v = clampf(absf(sp) / (top * 1.3), 0, 1)
			"heat": v = clampf(d.get("heat", 0.0), 0, 1)
			"throttle": v = clampf(0.5 + d.get("throttle", 0.0) * 0.5, 0, 1)
			"stride": v = clampf(d.get("dip", 0.0) * 8.0, 0, 1)
			"hour": v = fmod(d.get("time", 0.0) / 43200.0, 1.0)
			"minute": v = fmod(d.get("time", 0.0) / 3600.0, 1.0)
			"second": v = fmod(d.get("time", 0.0) / 60.0, 1.0)
		var axis := Vector3(j.get("axis", [0, 0, 1])[0], j.get("axis", [0, 0, 1])[1], j.get("axis", [0, 0, 1])[2]).normalized()
		var lo: float = j.get("min", 0.0)
		var hi: float = j.get("max", 1.0)
		if str(j.get("type", "")) == "slide":
			node.transform = Transform3D(rest.basis, rest.origin + axis * lerpf(lo, hi, v))
		else:
			node.transform = Transform3D(Basis(axis, deg_to_rad(lerpf(lo, hi, v))) * rest.basis, rest.origin)
	var imp: float = d.get("impact", 0.0)
	_peak_imp = maxf(_peak_imp, imp)
	_tick += 1
	if _status and _tick % 4 == 0:                      # the status page runs at 15 Hz
		_stride_pts.append(_peak_imp)
		_peak_imp = 0.0
		if _stride_pts.size() > 75:
			_stride_pts.pop_front()
		_status.text = "%s\nSPD %5.1f m/s\nTHR %+4d %%\nHEAT %3d %%\nTWIST %+4.0f\n\nSTRIDE" % [
			{"small": "PATCHWORK  SYS OK", "mid": "CORP-MID  NOMINAL", "giant": "BRIDGE  ALL STA"}.get(cls, ""),
			sp, int(d.get("throttle", 0.0) * 100), int(d.get("heat", 0.0) * 100), -legs]
		var pts := PackedVector2Array()
		for i in _stride_pts.size():
			pts.append(Vector2(10 + i * 4, 228 - _stride_pts[i] * 40))
		_stride.points = pts
		status_vp.render_target_update_mode = SubViewport.UPDATE_ONCE


func set_weather(rain: float, dust: float, wiped := 0.0) -> void:
	var key := Vector3(rain, dust, wiped)
	if key == _weather_set:
		return
	_weather_set = key
	# dry glass never reads the screen copy (it breaks alpha-to-coverage foliage behind it);
	# the wet variant does, only to refract inside the drops
	var want: Shader = GLASS_WET if rain > 0.0 else GLASS_DRY
	for m in glass_mats:
		if m.shader != want:
			m.shader = want
			m.set_shader_parameter("pane_size", m.get_meta("pane_size"))
			_strength_set = -1.0                         # re-send the rest on the next tick
			_sun_set = Vector3.ZERO
	for m in glass_mats:
		m.set_shader_parameter("rain", rain)
		m.set_shader_parameter("dust", dust)
		m.set_shader_parameter("wiped", wiped)


func set_glass_strength(s: float) -> void:
	if s == _strength_set:
		return
	_strength_set = s
	for m in glass_mats:
		m.set_shader_parameter("strength", s)


func set_sun(dir: Vector3, color: Color) -> void:
	if dir.is_equal_approx(_sun_set):
		return
	_sun_set = dir
	for m in glass_mats:
		m.set_shader_parameter("sun_dir", dir)
		m.set_shader_parameter("sun_color", Vector3(color.r, color.g, color.b))


# ---- giant: bridge console row and overhead -----------------------------------------
func _bridge() -> void:
	var d: float = C["d"]
	var lay: Dictionary = (JSON.parse_string(FileAccess.get_file_as_string("res://modules/immersion/dash.json")) as Dictionary).get("giant", {})
	var r := d - 0.45
	var y := r * tan(deg_to_rad(-21.0))
	# a console ledge along the side window facets (the centre pane stays clear)
	for f in C["facets"]:
		if f[2] != "W" or (f[0] < 0.0 and f[1] > 0.0):
			continue
		var a0: float = f[0]
		var a1: float = f[1]
		var am := (a0 + a1) * 0.5
		var wid := 2.0 * r * sin(deg_to_rad((a1 - a0) * 0.5))
		var p := _ang(am, r * cos(deg_to_rad((a1 - a0) * 0.5)), y)
		var b := Basis(Vector3.UP, -deg_to_rad(am)) * Basis(Vector3.RIGHT, -deg_to_rad(35.0))
		_box(p, Vector3(wid, 0.5, 0.06), _frame_mat, b)
		var low: Vector3 = p - b.y * 0.25
		_box(Vector3(low.x, (low.y + C["floor"]) * 0.5, low.z), Vector3(wid, low.y - C["floor"], 0.08), _frame_mat, Basis(Vector3.UP, -deg_to_rad(am)))
	for it in lay.get("bridge", []):
		var am: float = it["a"]
		var p := _ang(am, r * 0.985, y + 0.05)
		var b := Basis(Vector3.UP, -deg_to_rad(am)) * Basis(Vector3.RIGHT, -deg_to_rad(35.0))
		_item(it["path"], Transform3D(b, p + b.z * 0.035))
	# overhead beams across the bridge
	for k in 2:
		var z := -d * (0.35 + 0.35 * k)
		_box(Vector3(0, C["ceil"] - 0.12, z), Vector3(d * 2.2, 0.24, 0.18), _frame_mat)


static func _walk(n: Node) -> Array:
	var out := [n]
	for c in n.get_children():
		out += _walk(c)
	return out
