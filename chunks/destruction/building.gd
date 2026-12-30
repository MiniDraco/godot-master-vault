class_name Building
extends Node3D
## One pre-fractured building (tools/prefracture.py): convex pieces, a support graph and a
## stress solver. Intact pieces live in sections (one StaticBody3D + one MeshInstance3D per
## ~40 pieces) so a hit rebuilds one small mesh and one small compound shape, not the building.
## Pieces that break or lose support leave through `world.spawn_debris()`.
##
## Looks (destruction/SWAP.md): a town building passes its map mesh (`look.cover`); prepare_look()
## (MeshCut) gives every piece its share of the map mesh's own triangles (`real`) plus its new
## inside faces (`xg`, shown only once a neighbour has gone). Until the first piece goes the map
## mesh itself stays on screen and the sections are hidden (`pristine`), so going live changes no
## pixel; from then on the sections draw the same triangles, minus what broke. The look may arrive
## after going live (attach_look; the town cuts on a worker after the physics data): meanwhile the
## map mesh stays up and pieces that break wait to fall until they have their art (`look_state`
## "wait"). Without a mesh source (the test lot) pieces are flat-shaded vertex-colour hulls.

const SECTION_M := 6.0

var id := ""
var label := ""
var material := ""
var data: Dictionary
var world: Node            # main.gd: debris, rubble, ledger, events
var n := 0
var alive := PackedByteArray()
var anchor := PackedByteArray()
var hp := PackedFloat32Array()
var hp_max := PackedFloat32Array()
var mass := PackedFloat32Array()         # t
var cap := PackedFloat32Array()          # t of load it can carry standing on something, when whole
var cap_hang := PackedFloat32Array()     # ... and hanging from a side bond
var span := PackedInt32Array()
var slender := PackedFloat32Array()      # height / width (walls): a lone slender strip buckles (evaluate)
var vol := PackedFloat32Array()
var centre := PackedVector3Array()       # local
var rating := PackedFloat32Array()
var floor_of := PackedInt32Array()
var kind_of := PackedStringArray()
var mat_of := PackedStringArray()
var down: Array = []                     # [i] -> PackedInt32Array of pieces holding i up
var up: Array = []                       # [i] -> pieces i holds up
var side: Array = []                     # [i] -> side-bonded pieces
var pts: Array = []                      # [i] -> PackedVector3Array (local)
var geo: Array = []                      # [i] -> [verts, normals, colours] (local)
var section_of := PackedInt32Array()
var sections: Array = []                 # {body, mesh, pieces, dirty}
var shape_node: Array = []               # [i] -> CollisionShape3D
var solve_due := -1.0                    # seconds until the next cascade step, < 0 = idle
var removed_log: Array = []              # [piece, how] in order, for the ledger
var stats := {"shot": 0, "contact": 0, "crushed": 0, "fell": 0, "overspan": 0, "impact": 0, "solves": 0,
		"solve_ms_max": 0.0, "first_margin": 0.0}
var total_mass := 0.0
var real: Array = []                     # [i] -> {surface: [v, n, t, uv]} (local), empty without a map mesh
var xg: Array = []                       # [i] -> [v, n, t, uv]: the piece's fracture faces (shown once exposed)
var xr: Array = []                       # [i] -> [v, n, t, uv]: its room-side faces where the map has no inside
var exposed := PackedByteArray()         # [i] -> 1 once a bonded neighbour has gone: its new faces show
var mats: Array = []                     # surface -> Material, the map mesh's own
var x_surface := 0                       # the opaque atlas surface the new faces are drawn with
var cover: GeometryInstance3D            # the map's own mesh, on screen while the building is pristine
var pristine := false
var look_state := "vc"                   # vc (plain hulls) | wait (map mesh up, art on its way) | real
var _late: Array = []                    # [piece, vel, dust] broken while waiting for the art
var ceil_y := PackedFloat32Array()       # [i] -> the map's roofline over the piece (new faces stay under it)
var _shards := {}                        # piece -> debris_shards() (made once, the same every time)
var _baking := {}                        # piece -> [task, holder, vel, dust]: shards being cut (_debris)
## A piece longer than this comes apart into a few irregular shards as it falls, so a 3 m roof tile
## or a storey-high wall strip doesn't fly off as a clean slab or post.
const SHARD_M := 0.9
var cut_stats := {}
var _vc_mat: StandardMaterial3D
var _alive_t := 0.0                      # standing mass above ground (no plinth), kept up to date
var _body_t := 0.0                       # ... and all of it
var collapsed := false                   # brought down by collapse(): destroyed until repaired
## Collapse (town.collapse_at): this many of the top pieces fall as debris; the rest settle at once
## as a heap of rubble where they stood, wearing their own art.
const COLLAPSE_DEBRIS := 30


func setup(file: String, w: Node, pos: Vector3, removed: Array = [], hp_frac: Dictionary = {}) -> void:
	setup_prepared(Building.prepare(file), w, pos, removed, hp_frac)


## A pre-fracture file (.json, or .json.gz from tools/bake_town.py) as a Dictionary.
static func load_data(file: String) -> Dictionary:
	var text := ""
	if file.ends_with(".gz"):
		text = FileAccess.get_file_as_bytes(file).decompress_dynamic(-1, FileAccess.COMPRESSION_GZIP).get_string_from_utf8()
	else:
		text = FileAccess.get_file_as_string(file)
	return JSON.parse_string(text)


## Everything setup needs, computed without touching the scene tree, so a town can run it on a
## WorkerThreadPool thread before the building is needed (DESIGN.md §2.7).
## `src` = {glb, node, M} also runs prepare_look() into P["look"] (one thread, e.g. make_live).
static func prepare(file: String, section_m := SECTION_M, src := {}) -> Dictionary:
	var d := load_data(file)
	var pal: Dictionary = d.get("palette", {})          # the map mesh's own wall / roof colours (bake_town)
	var wall_c = Color(pal["wall"][0], pal["wall"][1], pal["wall"][2]) if pal.has("wall") else null
	var roof_c = Color(pal["roof"][0], pal["roof"][1], pal["roof"][2]) if pal.has("roof") else null
	var pieces: Array = d["pieces"]
	var n := pieces.size()
	var P := {"data": d, "n": n, "section_m": section_m}
	for k in ["anchor"]:
		P[k] = PackedByteArray()
		P[k].resize(n)
	for k in ["hp_max", "mass", "cap", "cap_hang", "vol", "rating", "slender"]:
		P[k] = PackedFloat32Array()
		P[k].resize(n)
	for k in ["span", "floor_of", "section_of"]:
		P[k] = PackedInt32Array()
		P[k].resize(n)
	P["kind_of"] = PackedStringArray()
	P["kind_of"].resize(n)
	P["mat_of"] = PackedStringArray()
	P["mat_of"].resize(n)
	P["centre"] = PackedVector3Array()
	P["centre"].resize(n)
	var down: Array = []
	var up: Array = []
	var side: Array = []
	for i in n:
		down.append(PackedInt32Array()); up.append(PackedInt32Array()); side.append(PackedInt32Array())
	var pts: Array = []
	var geo: Array = []
	var sections: Array = []
	var rng := RandomNumberGenerator.new()
	rng.seed = hash(String(d["id"]))
	var keys := {}
	var total := 0.0
	for p in pieces:
		var i: int = p["id"]
		var m := DRules.mat(p["mat"])
		var q := PackedVector3Array()
		var lo := Vector3(INF, INF, INF)
		var hi := -lo
		for v in p["p"]:
			var x := Vector3(v[0], v[1], v[2])
			q.append(x)
			lo = lo.min(x)
			hi = hi.max(x)
		pts.append(q)
		P["slender"][i] = (hi.y - lo.y) / maxf(maxf(hi.x - lo.x, hi.z - lo.z), 0.05)
		var vol := float(p["vol"])
		P["vol"][i] = vol
		P["centre"][i] = Vector3(p["c"][0], p["c"][1], p["c"][2])
		P["mass"][i] = vol * float(m["density"])
		P["hp_max"][i] = vol * float(m["hp"])
		P["cap"][i] = float(p["bear_a"]) * float(m["bear"])          # bearing area x bearing strength
		P["cap_hang"][i] = float(p["lat_a"]) * float(m["bear"]) * float(m["lat_k"])
		P["span"][i] = int(m["span"])
		P["rating"][i] = float(m["rating"])
		P["floor_of"][i] = int(p["floor"])
		P["kind_of"][i] = p["kind"]
		P["mat_of"][i] = p["mat"]
		P["anchor"][i] = 1 if lo.y < 0.02 else 0
		total += P["mass"][i]
		geo.append(_piece_arrays(p, m, rng.randf_range(0.93, 1.05), roof_c if p["kind"] in ["roof", "slab"] else wall_c))
		var c: Vector3 = P["centre"][i]
		var grp := "s" if p["kind"] in ["slab", "roof"] else "w"
		var key := "%s%d_%d_%d" % [grp, int(p["floor"]), floori(c.x / section_m), floori(c.z / section_m)]
		if not keys.has(key):
			keys[key] = sections.size()
			sections.append({"pieces": PackedInt32Array(), "dirty": true})
		P["section_of"][i] = keys[key]
		sections[keys[key]]["pieces"].append(i)
	for e in d["sup"]:
		down[e[1]].append(e[0]); up[e[0]].append(e[1])
	for e in d["lat"]:
		side[e[0]].append(e[1]); side[e[1]].append(e[0])
	P["down"] = down; P["up"] = up; P["side"] = side
	P["pts"] = pts; P["geo"] = geo; P["sections"] = sections; P["total_mass"] = total
	var sp: Array = []                               # a copy the look worker reads (sections gain nodes)
	for sec in sections:
		sp.append(sec["pieces"].duplicate())
	P["sec_pieces"] = sp
	if not src.is_empty():
		P["look"] = prepare_look(P, src)
	return P


## The map mesh cut into P's pieces (any thread; reads P, writes nothing in it): {real, x, stats,
## sec_init}, or {} if the mesh can't be read. `src` = {glb: the map's GLB file, node: the building's
## node name in it, M: node-local -> building-local}.
static func prepare_look(P: Dictionary, src: Dictionary) -> Dictionary:
	var surfs := MeshCut.read_mesh(String(src["glb"]), String(src["node"]))
	if surfs.is_empty():
		return {}
	for sf in surfs:
		MeshCut.add_tangents(sf)
	var room: Array = X_ROWS.get(String(P["data"].get("material", "")), X_ROWS["brick"])
	var L := MeshCut.cut(surfs, src["M"], P["data"]["pieces"], P["pts"], room)
	var init: Array = []                               # every section as it first shows: all pieces, their room
	for pcs in P["sec_pieces"]:                        # sides (key -1: the atlas surface), no fracture faces
		var acc := {}
		for i in pcs:
			for si in L["real"][i]:
				_cat(acc, si, L["real"][i][si])
			_cat(acc, -1, L["xr"][i])
		init.append(acc)
	L["sec_init"] = init
	return L


## Room-side faces of the new geometry: [walls, floors and ceilings], atlas strips (MeshCut.STRIP).
const X_ROWS := {"brick": ["plaster_w", "conc_floor"], "concrete": ["plaster_w", "conc_floor"],
		"timber": ["planks", "planks"], "steel": ["metal_paint", "conc_floor"], "hall": ["corr_wall", "conc_floor"]}


static func _cat(acc: Dictionary, key: int, bk: Array) -> void:
	if bk[0].is_empty():
		return
	if not acc.has(key):
		acc[key] = [PackedVector3Array(), PackedVector3Array(), PackedFloat32Array(), PackedVector2Array()]
	var a: Array = acc[key]
	a[0].append_array(bk[0]); a[1].append_array(bk[1]); a[2].append_array(bk[2]); a[3].append_array(bk[3])


## Main thread: take a prepared building into this node and build its sections. `look` =
## {cover: the map's MeshInstance3D, look: prepare_look()'s result if there is one yet, pending: true
## if it is still being made (attach_look() follows)}. Without a cover the pieces wear the plain look.
func setup_prepared(P: Dictionary, w: Node, pos: Vector3, removed: Array = [], hp_frac: Dictionary = {},
		look := {}) -> void:
	world = w
	data = P["data"]
	id = data["id"]
	label = data["label"]
	material = data["material"]
	name = id
	position = pos
	n = P["n"]
	for k in ["anchor", "hp_max", "mass", "cap", "cap_hang", "vol", "rating", "span", "floor_of", "section_of",
			"kind_of", "mat_of", "centre", "down", "up", "side", "pts", "geo", "sections", "total_mass", "slender"]:
		set(k, P[k])
	alive = PackedByteArray()
	alive.resize(n)
	alive.fill(1)
	hp = hp_max.duplicate()
	for k in hp_frac:
		hp[int(k)] = hp_max[int(k)] * float(hp_frac[k])
	for i in removed:
		alive[int(i)] = 0
	_alive_t = 0.0
	_body_t = 0.0
	for i in n:
		if kind_of[i] != "plinth":
			_body_t += mass[i]
			if alive[i]:
				_alive_t += mass[i]
	exposed = PackedByteArray()
	exposed.resize(n)
	cover = null
	var cv = look.get("cover")
	if cv is MeshInstance3D and (cv as MeshInstance3D).mesh != null:
		cover = cv
		var cm: Mesh = (cover as MeshInstance3D).mesh
		mats = []
		x_surface = -1
		for k in cm.get_surface_count():
			var m: Material = (cover as MeshInstance3D).get_active_material(k)
			mats.append(m)
			var opaque: bool = m is BaseMaterial3D and (m as BaseMaterial3D).transparency == BaseMaterial3D.TRANSPARENCY_DISABLED
			if opaque and x_surface < 0:
				x_surface = k
		x_surface = maxi(x_surface, 0)
	_build_sections()
	var L = look.get("look", P.get("look", null))
	if cover and L is Dictionary and not (L as Dictionary).is_empty():
		attach_look(L)
	elif cover and look.get("pending", false):
		look_state = "wait"                            # the map mesh stays up; sections hidden until the art comes
		pristine = true
		for s in sections:
			s["mesh"].visible = false
	else:
		_plain_look()


## The plain look: vertex-colour hulls replace the map mesh (no mesh to cut, or the cut failed).
func _plain_look() -> void:
	look_state = "vc"
	real = []
	xg = []
	pristine = false
	if is_instance_valid(cover):
		cover.visible = false
	for s in sections:
		s["mesh"].material_override = _vc_mat
		s["mesh"].visible = true
		s["dirty"] = true
	_rebuild_dirty()
	_flush_late()


## prepare_look()'s result, now or once it has been made on a worker ({} = it failed: plain look).
func attach_look(L: Dictionary) -> void:
	if L.is_empty() or cover == null:
		_plain_look()
		return
	real = L["real"]
	xg = L["x"]
	xr = L.get("xr", [])
	ceil_y = L.get("ceil", PackedFloat32Array())
	cut_stats = L.get("stats", {})
	look_state = "real"
	var broken := false
	for i in n:
		if not alive[i]:
			broken = true
			for j in side[i] + down[i] + up[i]:
				exposed[j] = 1
	var init: Array = L.get("sec_init", [])
	for si in sections.size():
		var s: Dictionary = sections[si]
		var mi: MeshInstance3D = s["mesh"]
		mi.material_override = null
		_dress(mi)
		if not broken and si < init.size():            # made on the worker: just upload it
			mi.mesh = _mesh_from(init[si])
			s["dirty"] = false
		else:
			s["dirty"] = true
		mi.visible = broken
	pristine = not broken
	if broken:                                         # pieces went while the art was on its way
		_rebuild_dirty()
		if is_instance_valid(cover):
			RenderingServer.instance_set_visible(cover.get_instance(), false)
		if world and world.has_method("swap_burst") and not removed_log.is_empty():
			world.swap_burst(self, int(removed_log[0][0]))
	_flush_late()


func _flush_late() -> void:
	if _heap_due:
		_heap_now()
	var late := _late
	_late = []
	for e in late:
		_debris(e[0], e[1], e[2])


## Mesh arrays for one piece: flat-shaded faces, vertex colour by face tag (outside / inside / core).
static func _piece_arrays(p: Dictionary, m: Dictionary, shade: float, outside = null) -> Array:
	var verts := PackedVector3Array()
	var norms := PackedVector3Array()
	var cols := PackedColorArray()
	var q: Array = p["p"]
	var c := Vector3(p["c"][0], p["c"][1], p["c"][2])
	var tag_col := [m["out"] if outside == null else outside, m["in"], m["core"]]
	for face in p["f"]:
		var idx: Array = face[0]
		var poly: Array = []
		for k in idx:
			poly.append(Vector3(q[k][0], q[k][1], q[k][2]))
		var nrm := Vector3.ZERO                                  # Newell normal
		var fc := Vector3.ZERO
		for k in poly.size():
			var a: Vector3 = poly[k]
			var b: Vector3 = poly[(k + 1) % poly.size()]
			nrm += Vector3((a.y - b.y) * (a.z + b.z), (a.z - b.z) * (a.x + b.x), (a.x - b.x) * (a.y + b.y))
			fc += a
		fc /= poly.size()
		if nrm.length_squared() < 1e-12:
			continue
		nrm = nrm.normalized()
		if nrm.dot(fc - c) < 0.0:
			nrm = -nrm
			poly.reverse()
		var col: Color = (tag_col[int(face[1])] as Color) * shade
		col.a = 1.0
		for k in range(1, poly.size() - 1):                     # fan, clockwise seen from outside
			for v in [poly[0], poly[k + 1], poly[k]]:
				verts.append(v); norms.append(nrm); cols.append(col)
	return [verts, norms, cols]


func _build_sections() -> void:
	_vc_mat = StandardMaterial3D.new()
	_vc_mat.vertex_color_use_as_albedo = true
	_vc_mat.vertex_color_is_srgb = true
	_vc_mat.roughness = 0.92
	for si in sections.size():
		var s: Dictionary = sections[si]
		var body := StaticBody3D.new()
		body.collision_layer = DRules.L_WORLD
		body.collision_mask = 0
		body.set_meta("building", self)
		add_child(body)
		var mi := MeshInstance3D.new()
		mi.material_override = _vc_mat
		body.add_child(mi)
		s["body"] = body
		s["mesh"] = mi
	shape_node.resize(n)
	for i in n:
		if not alive[i] or kind_of[i] == "plinth":        # the foundation carries load but has no collider:
			continue                                       # on slopes it stands proud of the ground, and walkers
		var cs := CollisionShape3D.new()                   # without step-up would stall on it (the terrain is the floor)
		var sh := ConvexPolygonShape3D.new()
		sh.points = pts[i]
		cs.shape = sh
		cs.set_meta("piece", i)
		sections[section_of[i]]["body"].add_child(cs)
		shape_node[i] = cs


## The section meshes take the map mesh's draw settings, so shadows, layers and fade match.
func _dress(mi: MeshInstance3D) -> void:
	mi.cast_shadow = cover.cast_shadow
	mi.gi_mode = cover.gi_mode
	mi.layers = cover.layers
	mi.lod_bias = cover.lod_bias
	mi.ignore_occlusion_culling = cover.ignore_occlusion_culling
	mi.visibility_range_begin = cover.visibility_range_begin
	mi.visibility_range_begin_margin = cover.visibility_range_begin_margin
	mi.visibility_range_end = cover.visibility_range_end
	mi.visibility_range_end_margin = cover.visibility_range_end_margin
	mi.visibility_range_fade_mode = cover.visibility_range_fade_mode
	mi.material_overlay = cover.material_overlay


func _mesh_from(acc: Dictionary) -> ArrayMesh:
	if acc.has(-1):                                    # new faces made before the materials were known
		_cat(acc, x_surface, acc[-1])
		acc.erase(-1)
	var keys := acc.keys()
	keys.sort()
	var am := ArrayMesh.new()
	for key in keys:
		var a: Array = acc[key]
		if a[0].is_empty():
			continue
		var arr := []
		arr.resize(Mesh.ARRAY_MAX)
		arr[Mesh.ARRAY_VERTEX] = a[0]
		arr[Mesh.ARRAY_NORMAL] = a[1]
		arr[Mesh.ARRAY_TANGENT] = a[2]
		arr[Mesh.ARRAY_TEX_UV] = a[3]
		am.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
		am.surface_set_material(am.get_surface_count() - 1, mats[key] if key < mats.size() else null)
	return am if am.get_surface_count() > 0 else null


## Everything piece i draws, by material: [[material, v, n, t, uv, colours], ...] (local; t / uv
## or colours empty). Debris and rubble are built from this.
func piece_parts(i: int) -> Array:
	if look_state != "real":
		return [[_vc_mat, geo[i][0], geo[i][1], PackedFloat32Array(), PackedVector2Array(), geo[i][2]]]
	var acc := {}
	for si in real[i]:
		_cat(acc, si, real[i][si])
	_cat(acc, x_surface, xg[i])
	if not xr.is_empty():
		_cat(acc, x_surface, xr[i])
	var out: Array = []
	for key in acc:
		out.append([mats[key], acc[key][0], acc[key][1], acc[key][2], acc[key][3], PackedColorArray()])
	return out


## What piece i falls as: [{s, pts (local hull points), parts (piece_parts format), c (local centre),
## frac (share of the piece's mass)}]. One whole piece (s = -1) for small pieces and the plain look;
## longer ones are split 1-3 times by tilted planes across their long axis, each part keeping its
## share of the map mesh, the cut faces on the piece's broken-material strip (under the roofline).
func debris_shards(i: int) -> Array:
	if not _shards.has(i):
		_shards[i] = _make_shards(i)
	return _shards[i]


func _shard_cuts(i: int) -> int:
	var e := _extent(pts[i])
	if look_state != "real":
		return 0
	var most := 1 if mat_of[i] in ["timber", "cladding", "roof_sheet"] else 4   # boards and sheets split once
	return clampi(int(maxf(maxf(e.x, e.y), e.z) / SHARD_M), 0, most)


## debris_shards() without the cache: reads the piece's art only, so it runs on a worker (_debris).
func _make_shards(i: int) -> Array:
	var out: Array = [{"s": -1, "pts": pts[i], "parts": piece_parts(i), "c": centre[i], "frac": 1.0}]
	if look_state == "real":
		var g := RandomNumberGenerator.new()
		g.seed = hash(id) + i * 7919
		var cuts := _shard_cuts(i)
		var strip: String = MeshCut.CORE_STRIP.get(mat_of[i], "conc_rough")
		var top: float = ceil_y[i] if i < ceil_y.size() else INF
		for k in cuts:
			var j := 0
			var best := -1.0
			for m in out.size():
				var em := _extent(out[m]["pts"])
				if em.x * em.y * em.z > best:
					best = em.x * em.y * em.z
					j = m
			var sd: Dictionary = out[j]
			var lo := Vector3(INF, INF, INF)
			var hi := -lo
			for q in sd["pts"]:
				lo = lo.min(q); hi = hi.max(q)
			var ex := hi - lo
			var ax := Vector3.RIGHT if ex.x >= ex.y and ex.x >= ex.z else (Vector3.UP if ex.y >= ex.z else Vector3.BACK)
			var nrm := (ax + Vector3(g.randf_range(-0.9, 0.9), g.randf_range(-0.9, 0.9), g.randf_range(-0.9, 0.9))).normalized()
			var at := (lo + hi) * 0.5 + ax * ex.dot(ax) * g.randf_range(-0.25, 0.25)
			var pl := Plane(nrm, nrm.dot(at))
			var h := MeshCut.split_hull(sd["pts"], pl)
			if h[0].size() < 4 or h[1].size() < 4 or h[2].size() < 3:
				continue
			var halves := [[], []]
			for part in sd["parts"]:
				var sp := MeshCut.split_tris([part[1], part[2], part[3], part[4]], pl)
				for side in 2:
					if not sp[side][0].is_empty():
						halves[side].append([part[0], sp[side][0], sp[side][1], sp[side][2], sp[side][3], PackedColorArray()])
			var cap: PackedVector3Array = h[2]
			if top < INF:
				cap = Geometry3D.clip_polygon(cap, Plane(Vector3.UP, top))
			if cap.size() >= 3:
				var cb := MeshCut._bucket()
				MeshCut.face_bucket(cb, cap, nrm, strip)              # the back half's cut faces +normal
				var rc := cap.duplicate()
				rc.reverse()
				var cf := MeshCut._bucket()
				MeshCut.face_bucket(cf, rc, -nrm, strip)
				halves[0].append([mats[x_surface], cb[0], cb[1], cb[2], cb[3], PackedColorArray()])
				halves[1].append([mats[x_surface], cf[0], cf[1], cf[2], cf[3], PackedColorArray()])
			out[j] = {"s": 0, "pts": h[0], "parts": halves[0]}
			out.append({"s": 0, "pts": h[1], "parts": halves[1]})
		if out.size() > 1:
			var tot := 0.0
			for m in out.size():
				var em := _extent(out[m]["pts"])
				out[m]["frac"] = maxf(em.x * em.y * em.z, 1e-6)
				tot += out[m]["frac"]
				var c := Vector3.ZERO
				for q in out[m]["pts"]:
					c += q
				out[m]["c"] = c / out[m]["pts"].size()
				out[m]["s"] = m
			for m in out.size():
				out[m]["frac"] = out[m]["frac"] / tot
	return out


## A broken piece leaves: small ones (and the plain look) at once; one that falls as shards has them
## cut on a worker and stays drawn in its wall (its collider is already gone) until they land, a
## frame or two later, so the main thread never pays for the cutting.
func _debris(i: int, vel: Vector3, dust: bool) -> void:
	if dust or _shards.has(i) or _shard_cuts(i) == 0:
		world.spawn_debris(self, i, vel, dust)
		return
	var holder: Array = []
	var t := WorkerThreadPool.add_task(func(): holder.append(_make_shards(i)), false, "shards")
	_baking[i] = [t, holder, vel, dust]


func _land_shards() -> void:
	for i in _baking.keys():
		var e: Array = _baking[i]
		if not WorkerThreadPool.is_task_completed(e[0]):
			continue
		WorkerThreadPool.wait_for_task_completion(e[0])
		_baking.erase(i)
		_shards[i] = e[1][0]
		sections[section_of[i]]["dirty"] = true
		world.spawn_debris(self, i, e[2], e[3])


func _exit_tree() -> void:
	for i in _baking.keys():
		WorkerThreadPool.wait_for_task_completion(_baking[i][0])
	_baking.clear()


static func _extent(q: PackedVector3Array) -> Vector3:
	var lo := Vector3(INF, INF, INF)
	var hi := -lo
	for p in q:
		lo = lo.min(p); hi = hi.max(p)
	return hi - lo


## A shard as a mesh of its own, its vertices relative to its centre.
func shard_mesh(sd: Dictionary) -> ArrayMesh:
	return _parts_mesh(sd["parts"], sd["c"])


## Piece i as a mesh of its own (debris), its vertices relative to `origin` (local).
func piece_mesh(i: int, origin := Vector3.ZERO) -> ArrayMesh:
	return _parts_mesh(piece_parts(i), origin)


func _parts_mesh(parts: Array, origin: Vector3) -> ArrayMesh:
	var am := ArrayMesh.new()
	for part in parts:
		var v := PackedVector3Array()
		v.resize(part[1].size())
		for k in v.size():
			v[k] = part[1][k] - origin
		var arr := []
		arr.resize(Mesh.ARRAY_MAX)
		arr[Mesh.ARRAY_VERTEX] = v
		arr[Mesh.ARRAY_NORMAL] = part[2]
		if not part[3].is_empty():
			arr[Mesh.ARRAY_TANGENT] = part[3]
			arr[Mesh.ARRAY_TEX_UV] = part[4]
		if not part[5].is_empty():
			arr[Mesh.ARRAY_COLOR] = part[5]
		am.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
		am.surface_set_material(am.get_surface_count() - 1, part[0])
	return am


## The first piece has gone: the sections take over from the map mesh, this frame.
func _reveal(i: int) -> void:
	pristine = false
	for s in sections:
		s["mesh"].visible = true
	if is_instance_valid(cover):
		RenderingServer.instance_set_visible(cover.get_instance(), false)
	if world and world.has_method("swap_burst"):
		world.swap_burst(self, i)


func _rebuild_dirty() -> void:
	if look_state == "wait":
		return
	for s in sections:
		if not s["dirty"]:
			continue
		s["dirty"] = false
		if look_state == "real":
			var acc := {}
			for i in s["pieces"]:
				if alive[i] or _baking.has(i):                 # (a piece whose shards are cutting still shows)
					for si in real[i]:
						_cat(acc, si, real[i][si])
					if not xr.is_empty():
						_cat(acc, x_surface, xr[i])            # room sides: from inside the walls aren't see-through
					if exposed[i]:
						_cat(acc, x_surface, xg[i])
			s["mesh"].mesh = _mesh_from(acc)
			continue
		var v := PackedVector3Array()
		var nm := PackedVector3Array()
		var c := PackedColorArray()
		for i in s["pieces"]:
			if alive[i]:
				v.append_array(geo[i][0]); nm.append_array(geo[i][1]); c.append_array(geo[i][2])
		var mi: MeshInstance3D = s["mesh"]
		if v.is_empty():
			mi.mesh = null
			continue
		var arr := []
		arr.resize(Mesh.ARRAY_MAX)
		arr[Mesh.ARRAY_VERTEX] = v
		arr[Mesh.ARRAY_NORMAL] = nm
		arr[Mesh.ARRAY_COLOR] = c
		var am := ArrayMesh.new()
		am.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
		mi.mesh = am


func piece_of_shape(body: Object, shape_idx: int) -> int:
	var owner_id: int = body.shape_find_owner(shape_idx)
	var node: Node = body.shape_owner_get_owner(owner_id)
	return int(node.get_meta("piece", -1))


func alive_count() -> int:
	var k := 0
	for i in n:
		k += alive[i]
	return k


## The share of the building's mass still standing, 0..1: its hidden health (town.health() adds
## repair work on top).
func standing() -> float:
	return clampf(_alive_t / maxf(_body_t, 1e-6), 0.0, 1.0)      # the foundation underground doesn't count


## Bring down everything still standing: the top COLLAPSE_DEBRIS pieces fall as debris, the rest
## settle as a heap where they stood (world.rubble_piece), a dust burst over it. It counts as
## destroyed (standing 0) until a repair resets the building.
func collapse() -> void:
	if collapsed:
		return
	collapsed = true
	var left: Array = []
	for i in n:
		if alive[i] and kind_of[i] != "plinth":        # the foundation stays in the ground
			left.append(i)
	left.sort_custom(func(a, b): return centre[a].y > centre[b].y)
	var heap := world.has_method("rubble_piece")
	for k in left.size():
		var i: int = left[k]
		if k < COLLAPSE_DEBRIS or not heap:
			var away := Vector3(centre[i].x, 0.0, centre[i].z).normalized()
			remove_piece(i, "collapse", global_basis * (away * (0.5 + 1.5 * fposmod(i * 0.618, 1.0)) + Vector3(0, -1.0, 0)))
			continue
		alive[i] = 0                                   # straight to the heap: no body, no solver step
		_alive_t -= mass[i]
		var cs: CollisionShape3D = shape_node[i]
		if cs:
			cs.get_parent().remove_child(cs)
			cs.free()
		shape_node[i] = null
		sections[section_of[i]]["dirty"] = true
		removed_log.append([i, "collapse"])
		stats["collapse"] = int(stats.get("collapse", 0)) + 1
		world.rubble_piece(self, i, _heap_xf(i))
	if pristine and look_state == "real":
		_reveal(left[0] if not left.is_empty() else 0)
	_alive_t = 0.0
	solve_due = -1.0
	if world.has_method("collapse_burst"):
		world.collapse_burst(self)


## Where piece i lies in the heap (building-local -> world): flattened onto the footprint, tilted;
## the same for the same piece every time (a streamed-back building rebuilds the same heap).
func _heap_xf(i: int) -> Transform3D:
	var g := RandomNumberGenerator.new()
	g.seed = hash(id) + i * 131 + 17
	var c := centre[i]
	var drop := Vector3(c.x * 1.08 + g.randf_range(-0.4, 0.4), 0.25 + c.y * 0.12 + g.randf_range(0.0, 0.35),
			c.z * 1.08 + g.randf_range(-0.4, 0.4))
	var tilt := Basis(Vector3(g.randf_range(-1, 1), 0, g.randf_range(-1, 1)).normalized(), g.randf_range(0.2, 0.9))
	tilt = tilt * Basis(Vector3.UP, g.randf_range(-0.6, 0.6))
	return global_transform * Transform3D(Basis(), drop) * Transform3D(tilt, Vector3.ZERO) * Transform3D(Basis(), -c)


## A collapsed building streamed back in (town.restore_damage): no debris, every gone piece above
## the foundation on the heap again. Waits for the art if it isn't there yet.
var _heap_due := false

func restore_collapsed() -> void:
	collapsed = true
	_alive_t = 0.0
	if look_state == "wait":
		_heap_due = true
		return
	_heap_now()


func _heap_now() -> void:
	_heap_due = false
	if not world.has_method("rubble_piece"):
		return
	for i in n:
		if not alive[i] and kind_of[i] != "plinth":
			world.rubble_piece(self, i, _heap_xf(i))


func alive_mass() -> float:
	var m := 0.0
	for i in n:
		if alive[i]:
			m += mass[i]
	return m


func world_centre(i: int) -> Vector3:
	return global_transform * centre[i]


# --------------------------------------------------------------------------- damage
## Damage one piece. `how` names the cause for the stats and ledger.
func damage(i: int, kj: float, how: String, push: Vector3 = Vector3.ZERO) -> bool:
	if i < 0 or not alive[i] or kj <= 0.0:
		return false
	hp[i] -= kj
	if hp[i] > 0.0:
		return false
	remove_piece(i, how, push)
	return true


func remove_piece(i: int, how: String, vel: Vector3 = Vector3.ZERO) -> void:
	if not alive[i]:
		return
	alive[i] = 0
	if kind_of[i] != "plinth":
		_alive_t -= mass[i]
	var cs: CollisionShape3D = shape_node[i]          # freed, not disabled: the navmesh parser
	if cs:                                            # would still see a disabled shape (plinths have none)
		cs.get_parent().remove_child(cs)
		cs.free()
	shape_node[i] = null
	sections[section_of[i]]["dirty"] = true
	if look_state == "real":
		for j in side[i] + down[i] + up[i]:               # its neighbours' new faces are now in the open
			if alive[j] and not exposed[j]:
				exposed[j] = 1
				sections[section_of[j]]["dirty"] = true
		if pristine:
			_reveal(i)
	stats[how] = int(stats.get(how, 0)) + 1
	removed_log.append([i, how])
	var dust: bool = vol[i] < float(DRules.mat(mat_of[i])["debris_vol"])
	if look_state == "wait":                          # no art yet: it falls once attach_look() has it
		_late.append([i, vel, dust])
	else:
		_debris(i, vel, dust)
	if solve_due < 0.0:
		solve_due = 0.0


## A weapon hit at a world point on piece `i`, travelling along `dir`.
## Returns the pieces destroyed (for the caller's events).
func hit(i: int, point: Vector3, dir: Vector3, w: Dictionary) -> int:
	var e := float(w["damage_kJ"])
	var t := String(w["type"])
	if t == "incendiary":
		e *= 1.5 if material == "timber" else 0.2
	var broken := 0
	var push := dir * 6.0
	if DRules.penetrates(w, rating[i]) and not DRules.is_blast(w):
		broken += int(damage(i, e * DRules.OVERPEN_KEEP, "shot", push))    # punches through
	else:
		broken += int(damage(i, e, "shot", push))
	for j in side[i] + down[i] + up[i]:                                    # spall into bonded pieces
		broken += int(damage(j, e * DRules.SPALL, "shot", push * 0.5))
	if DRules.is_blast(w):
		var r := float(w["splash_m"]) * DRules.STRUCT_SPLASH
		var lp := to_local(point)
		for j in n:
			if alive[j] and j != i:
				var d := centre[j].distance_to(lp)
				if d < r:
					var away := (centre[j] - lp).normalized()
					broken += int(damage(j, e * DRules.falloff(w, d, r), "shot", global_basis * away * 8.0))
	return broken


# --------------------------------------------------------------------------- stress solver
func _physics_process(delta: float) -> void:
	if solve_due >= 0.0:
		solve_due -= delta
		if solve_due < 0.0:
			if solve() > 0:
				solve_due = 0.08            # cascade: the next step a moment later, so it reads
			else:
				solve_due = -1.0


func _process(_delta: float) -> void:
	if not _baking.is_empty():
		_land_shards()
	_rebuild_dirty()


## One step of the structural check: evaluate, then remove what failed.
## Returns how many pieces it removed this step.
func solve() -> int:
	var t0 := Time.get_ticks_usec()
	stats["solves"] += 1
	var ev := evaluate()
	if stats["solves"] == 1:
		stats["first_margin"] = snappedf(ev[1], 0.01)
	for o in ev[0]:
		var v := Vector3(randf_range(-0.3, 0.3), -0.5, randf_range(-0.3, 0.3)) if o[1] == "crushed" else Vector3.ZERO
		remove_piece(o[0], o[1], v)
	stats["solve_ms_max"] = maxf(stats["solve_ms_max"], (Time.get_ticks_usec() - t0) / 1000.0)
	return ev[0].size()


## A wall strip with no wall left beside it (it had some) can't stand as a column: under a load it buckles past
## BUCKLE_LOADED (height / width), standing free past BUCKLE_FREE. Frame columns are built for it.
const BUCKLE_LOADED := 1.6
const BUCKLE_FREE := 2.8
const _WALLISH := ["wall", "cladding", "lintel"]

func _buckles(i: int) -> bool:
	if kind_of[i] != "wall" and kind_of[i] != "cladding":
		return false
	if slender[i] < BUCKLE_LOADED:
		return false
	var had := false                                   # only a strip that has lost the wall beside it:
	for j in side[i]:                                  # some are built standing alone (door jambs)
		if kind_of[j] in _WALLISH:
			had = true
			if alive[j]:
				return false
	if not had:
		return false
	if slender[i] >= BUCKLE_FREE:
		return true
	for j in up[i]:
		if alive[j]:
			return true
	return false


## The check itself, without side effects. 1) 0-1 BFS from the ground: going up a support edge
## costs nothing, hanging from a side bond (or below a piece) costs one hop. Unreached pieces
## fall; pieces more hops out than their material's span tear off. 2) If nothing falls, loads
## flow from each piece to what carries it (the live pieces under it, else the neighbour it
## hangs from), in carrier order; a piece carrying more than its rating x health crushes (or,
## when it hangs, tears off: its rating is then the side bond's).
## Returns [[[piece, how], ...], weakest margin (rated / carried)].
func evaluate() -> Array:
	var hop := PackedInt32Array()
	hop.resize(n)
	hop.fill(1 << 20)
	var parent := PackedInt32Array()
	parent.resize(n)
	parent.fill(-1)
	var dq: Array[int] = []
	for i in n:
		if alive[i] and anchor[i]:
			hop[i] = 0
			dq.append(i)
	var head := 0
	var back: Array[int] = []                 # 0-1 BFS as two queues
	var bhead := 0
	while head < dq.size() or bhead < back.size():
		var i: int
		if head < dq.size():
			i = dq[head]; head += 1
		else:
			i = back[bhead]; bhead += 1
		for j in up[i]:
			if alive[j] and hop[j] > hop[i]:
				hop[j] = hop[i]; parent[j] = i
				dq.append(j)
		for j in side[i]:
			if alive[j] and hop[j] > hop[i] + 1:
				hop[j] = hop[i] + 1; parent[j] = i
				back.append(j)
		for j in down[i]:
			if alive[j] and hop[j] > hop[i] + 1:
				hop[j] = hop[i] + 1; parent[j] = i
				back.append(j)
	var out: Array = []
	for i in n:
		if not alive[i]:
			continue
		if hop[i] >= (1 << 20):
			out.append([i, "fell"])
		elif hop[i] > span[i]:
			out.append([i, "overspan"])
		elif _buckles(i):
			out.append([i, "buckled"])
	var worst := INF
	if not out.is_empty():
		return [out, worst]
	var carriers: Array = []
	carriers.resize(n)
	var indeg := PackedInt32Array()
	indeg.resize(n)
	var hanging := PackedByteArray()
	hanging.resize(n)
	for i in n:
		if not alive[i]:
			continue
		var cs := PackedInt32Array()
		for s in down[i]:
			if alive[s] and hop[s] <= hop[i]:
				cs.append(s)
		if cs.is_empty() and parent[i] >= 0 and hop[parent[i]] < hop[i]:
			cs.append(parent[i])
			hanging[i] = 1
		carriers[i] = cs
		for s in cs:
			indeg[s] += 1
	var load := PackedFloat32Array()
	load.resize(n)
	var order: Array[int] = []
	for i in n:
		if alive[i]:
			load[i] = mass[i]
			if indeg[i] == 0:
				order.append(i)
	var k := 0
	while k < order.size():
		var i: int = order[k]; k += 1
		var cs: PackedInt32Array = carriers[i]
		for s in cs:
			load[s] += load[i] / cs.size()
			indeg[s] -= 1
			if indeg[s] == 0:
				order.append(s)
		var rated: float = (cap_hang[i] if hanging[i] else cap[i]) * maxf(DRules.CRUSH_FLOOR, hp[i] / hp_max[i])
		worst = minf(worst, rated / maxf(load[i], 1e-6))
		if load[i] > rated:
			out.append([i, "crushed"])
	return [out, worst]


# --------------------------------------------------------------------------- 4X summary
## What the hidden 4X keeps for this building (DESIGN.md §5).
func summary() -> Dictionary:
	var am := alive_mass()
	var integ := am / total_mass
	var state := "intact"
	if integ < 0.97: state = "damaged"
	if integ < 0.6: state = "collapsed"
	if integ < 0.2: state = "rubble"
	var gw := 0
	var ga := 0
	for i in n:
		if floor_of[i] == 0 and kind_of[i] in ["wall", "cladding"]:
			gw += 1
			ga += alive[i]
	return {"id": id, "label": label, "material": material, "integrity": snappedf(integ, 0.001), "state": state,
			"pieces_alive": alive_count(), "pieces_total": n, "mass_t": snappedf(total_mass, 0.1),
			"lost_t": snappedf(total_mass - am, 0.1), "cover": snappedf(float(ga) / maxf(gw, 1), 0.001),
			"removed_by": _tally()}


func _tally() -> Dictionary:
	var t := {}
	for r in removed_log:
		t[r[1]] = int(t.get(r[1], 0)) + 1
	return t
