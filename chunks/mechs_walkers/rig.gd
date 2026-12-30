class_name Rig
extends RefCounted
## A rigged library GLB loaded at runtime (the path player mods take). Joint
## type, side and limits come from the glTF node extras, which Godot keeps as
## node metadata ("extras"); the raw glTF JSON is the fallback, as in
## godot/main.gd. Every drive goes through the limits read from the file.

var root: Node3D
var scene_extras: Dictionary = {}
var nodes := {}          # name -> Node3D
var ex := {}             # name -> extras Dictionary
var rest := {}           # name -> Transform3D at load
var clamp_hits := 0
var path := ""


static func load_glb(abs_path: String) -> Rig:
	var r := Rig.new()
	r.path = abs_path
	var doc := GLTFDocument.new()
	var state := GLTFState.new()
	var err := doc.append_from_file(abs_path, state)
	if err != OK:
		push_error("GLB load failed (%d): %s" % [err, abs_path])
		return null
	r.root = doc.generate_scene(state)
	var raw := {}
	for gn in state.json.get("nodes", []):
		raw[gn.get("name", "")] = gn.get("extras", {})
	var scenes: Array = state.json.get("scenes", [])
	if not scenes.is_empty():
		r.scene_extras = scenes[0].get("extras", {})
	for n in _walk(r.root):
		if not n is Node3D:
			continue
		var name := String(n.name)
		r.nodes[name] = n
		r.rest[name] = n.transform
		if n.has_meta("extras"):
			r.ex[name] = n.get_meta("extras")
		elif raw.has(name):
			r.ex[name] = raw[name]
	return r


static func _walk(n: Node) -> Array:
	var out := [n]
	for c in n.get_children():
		out += _walk(c)
	return out


func has(name: String) -> bool:
	return nodes.has(name)


func joint(name: String) -> String:
	return str(ex.get(name, {}).get("joint", ""))


func limits(name: String, axis: String) -> Array:
	return ex.get(name, {}).get("limits_deg", {}).get(axis, [])


func slide_limits(name: String, axis: String) -> Array:
	var e: Dictionary = ex.get(name, {})
	var s: Dictionary = e.get("slide_m", e.get("slide_range_m", e.get("limits_m", {})))
	return s.get(axis, [])


## Names of nodes whose extras joint equals `j` (e.g. all "knee" nodes).
func find_joint(j: String) -> Array:
	var out := []
	for n in ex:
		if ex[n].get("joint", "") == j:
			out.append(n)
	return out


func clamp_deg(name: String, axis: String, deg: float) -> float:
	var lim := limits(name, axis)
	if lim.is_empty():
		return 0.0
	var d := clampf(deg, lim[0], lim[1])
	if not is_equal_approx(d, deg):
		clamp_hits += 1
	return d


## Set a node's rotation relative to its rest pose. `deg` = {"x": .., "y": .., "z": ..};
## applied as Rx * Ry * Rz * rest (z first), each clamped to the GLB limits.
## Returns the clamped angles actually used.
func pose(name: String, deg: Dictionary) -> Dictionary:
	var n: Node3D = nodes.get(name)
	if n == null:
		return {}
	var used := {}
	var b := Basis()
	for axis in ["x", "y", "z"]:
		if deg.has(axis):
			var d := clamp_deg(name, axis, deg[axis])
			used[axis] = d
			var ax: Vector3 = {"x": Vector3.RIGHT, "y": Vector3.UP, "z": Vector3.BACK}[axis]
			b = b * Basis(ax, deg_to_rad(d))
	var t: Transform3D = rest[name]
	n.transform = Transform3D(b * t.basis, t.origin)
	return used


## Slide a prismatic node along its listed axis (metres), clamped.
func slide(name: String, axis: String, m: float) -> float:
	var n: Node3D = nodes.get(name)
	if n == null:
		return 0.0
	var lim := slide_limits(name, axis)
	var v := clampf(m, lim[0], lim[1]) if lim.size() == 2 else m
	var t: Transform3D = rest[name]
	var off: Vector3 = {"x": Vector3.RIGHT, "y": Vector3.UP, "z": Vector3.BACK}[axis] * v
	n.transform = Transform3D(n.transform.basis, t.origin + off)
	return v


## World-space AABB of every mesh under `n`.
static func aabb_of(n: Node) -> AABB:
	var box := AABB()
	var first := true
	for c in _walk(n):
		if c is MeshInstance3D and c.mesh:
			var b: AABB = c.global_transform * c.get_aabb()
			box = b if first else box.merge(b)
			first = false
	return box


## Minimal OBJ reader for library pieces that ship without a GLB (loader
## hands, two-arm attachments): v / f / usemtl, colours from the MTL's Kd.
static func load_obj(abs_path: String) -> MeshInstance3D:
	var text := FileAccess.get_file_as_string(abs_path)
	if text == "":
		push_error("OBJ missing: " + abs_path)
		return null
	var kd := {}
	var verts := PackedVector3Array()
	var by_mat := {}        # material -> PackedVector3Array of triangle corners
	var mat := ""
	for line in text.split("\n"):
		if line.begins_with("v "):
			var p := line.split(" ", false)
			verts.append(Vector3(float(p[1]), float(p[2]), float(p[3])))
		elif line.begins_with("f "):
			var p := line.split(" ", false)
			var idx := []
			for i in range(1, p.size()):
				idx.append(int(p[i].split("/")[0]) - 1)
			if not by_mat.has(mat):
				by_mat[mat] = PackedVector3Array()
			for i in range(1, idx.size() - 1):          # fan; OBJ is CCW, Godot front faces are CW
				by_mat[mat].append_array([verts[idx[0]], verts[idx[i + 1]], verts[idx[i]]])
		elif line.begins_with("usemtl "):
			mat = line.substr(7).strip_edges()
		elif line.begins_with("mtllib ") and kd.is_empty():
			kd = _read_mtl(abs_path.get_base_dir().path_join(line.substr(7).strip_edges()))
	var mesh := ArrayMesh.new()
	for m in by_mat:
		var st := SurfaceTool.new()
		st.begin(Mesh.PRIMITIVE_TRIANGLES)
		for v in by_mat[m]:
			st.add_vertex(v)
		st.generate_normals()
		st.commit(mesh)
		var sm := StandardMaterial3D.new()
		sm.albedo_color = kd.get(m, Color(0.6, 0.6, 0.6))
		sm.roughness = 0.8
		sm.cull_mode = BaseMaterial3D.CULL_DISABLED      # right-hand copies are mirrored
		mesh.surface_set_material(mesh.get_surface_count() - 1, sm)
	var mi := MeshInstance3D.new()
	mi.mesh = mesh
	mi.name = abs_path.get_file().get_basename()
	return mi


static func _read_mtl(p: String) -> Dictionary:
	var out := {}
	var cur := ""
	for line in FileAccess.get_file_as_string(p).split("\n"):
		line = line.strip_edges()
		if line.begins_with("newmtl "):
			cur = line.substr(7)
		elif line.begins_with("Kd ") and cur != "":
			var k := line.split(" ", false)
			out[cur] = Color(float(k[1]), float(k[2]), float(k[3]))
	return out


## Hardpoint nodes by type (importer writes hp_<type>_<n> nodes; vehicles list
## them in scene extras instead).
func hardpoints(kind: String) -> Array:
	var out := []
	for n in ex:
		if ex[n].get("hardpoint", ex[n].get("type", "")) == kind and n.begins_with("hp_"):
			out.append(nodes[n])
	return out
