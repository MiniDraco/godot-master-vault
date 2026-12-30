class_name Rubble
extends Node3D
## Persistent rubble. A settled piece stops being a rigid body: its mesh and convex shape are
## baked into the static body and merged mesh of its 12 m grid cell, so a street of rubble costs
## a handful of draw calls and no simulation. Pieces under RUBBLE_COLLIDE_VOL are visual only.
## The merged mesh keeps one surface per material, so a piece cut from a map building settles
## wearing the same art it fell with (Building.piece_parts). Each cell keeps what each building
## put in it, so a repaired building takes its rubble back (remove_building).
## `records` is what the ledger saves: building id, piece id, shard, and the piece's placement.

var cells := {}                # Vector2i -> {body, mesh, entries: [{b, parts (world), shapes}], dirty}
var records: Array = []        # {b, p, s, xf}
var shapes := 0


## Bake piece i of building b (or its shard `s`, Building.debris_shards) into the cell under it.
## `xf` maps building-local points to world.
func add(b: Building, i: int, xf: Transform3D, s := -1) -> void:
	records.append({"b": b.id, "p": i, "s": s, "xf": Ledger.xf_to_array(xf)})
	var parts: Array = b.piece_parts(i)
	var hull: PackedVector3Array = b.pts[i]
	var vol: float = b.vol[i]
	if s >= 0:
		var sd: Dictionary = b.debris_shards(i)[s]
		parts = sd["parts"]
		hull = sd["pts"]
		vol *= float(sd["frac"])
	var c := xf * b.centre[i]
	var key := Vector2i(floori(c.x / DRules.RUBBLE_CELL), floori(c.z / DRules.RUBBLE_CELL))
	if not cells.has(key):
		var body := StaticBody3D.new()
		body.collision_layer = DRules.L_RUBBLE
		body.collision_mask = 0
		body.set_meta("rubble", true)
		add_child(body)
		var mi := MeshInstance3D.new()
		body.add_child(mi)
		cells[key] = {"body": body, "mesh": mi, "entries": [], "dirty": true}
	var cell: Dictionary = cells[key]
	var dark := Color(0.86, 0.85, 0.83)                     # dust-covered (vertex-colour pieces)
	var wparts: Array = []
	for part in parts:
		var V: PackedVector3Array = part[1]
		var N: PackedVector3Array = part[2]
		var T: PackedFloat32Array = part[3]
		var v := PackedVector3Array()
		var nm := PackedVector3Array()
		var t := PackedFloat32Array()
		var col := PackedColorArray()
		v.resize(V.size())
		nm.resize(V.size())
		for k in V.size():
			v[k] = xf * V[k]
			nm[k] = (xf.basis * N[k]).normalized()
		for k in range(0, T.size(), 4):
			var tg := (xf.basis * Vector3(T[k], T[k + 1], T[k + 2])).normalized()
			t.append(tg.x); t.append(tg.y); t.append(tg.z); t.append(T[k + 3])
		for cc in part[5]:
			col.append(cc * dark)
		wparts.append([part[0], v, nm, t, part[4], col])
	var entry := {"b": b.id, "parts": wparts, "shapes": []}
	if vol >= DRules.RUBBLE_COLLIDE_VOL:
		var cs := CollisionShape3D.new()
		var sh := ConvexPolygonShape3D.new()
		var q := PackedVector3Array()
		for p in hull:
			q.append(xf * p)
		sh.points = q
		cs.shape = sh
		cell["body"].add_child(cs)
		entry["shapes"].append(cs)
		shapes += 1
	cell["entries"].append(entry)
	cell["dirty"] = true


## Everything building `id` left as rubble goes (it has been repaired).
func remove_building(id: String) -> int:
	var gone := 0
	for key in cells:
		var cell: Dictionary = cells[key]
		var keep: Array = []
		for e in cell["entries"]:
			if e["b"] == id:
				for cs in e["shapes"]:
					(cs as Node).queue_free()
					shapes -= 1
				gone += 1
			else:
				keep.append(e)
		if keep.size() != cell["entries"].size():
			cell["entries"] = keep
			cell["dirty"] = true
	records = records.filter(func(r): return r["b"] != id)
	return gone


func _process(_d: float) -> void:
	for key in cells:
		var cell: Dictionary = cells[key]
		if not cell["dirty"]:
			continue
		cell["dirty"] = false
		var by := {}                                          # Material -> [v, n, t, uv, c]
		for e in cell["entries"]:
			for part in e["parts"]:
				var m: Material = part[0]
				if not by.has(m):
					by[m] = [PackedVector3Array(), PackedVector3Array(), PackedFloat32Array(), PackedVector2Array(), PackedColorArray()]
				var a: Array = by[m]
				for k in 5:
					a[k].append_array(part[k + 1])
		var am := ArrayMesh.new()
		for m in by:
			var a: Array = by[m]
			if a[0].is_empty():
				continue
			var arr := []
			arr.resize(Mesh.ARRAY_MAX)
			arr[Mesh.ARRAY_VERTEX] = a[0]
			arr[Mesh.ARRAY_NORMAL] = a[1]
			if not a[2].is_empty():
				arr[Mesh.ARRAY_TANGENT] = a[2]
				arr[Mesh.ARRAY_TEX_UV] = a[3]
			if not a[4].is_empty():
				arr[Mesh.ARRAY_COLOR] = a[4]
			am.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
			am.surface_set_material(am.get_surface_count() - 1, m)
		cell["mesh"].mesh = am if am.get_surface_count() > 0 else null


func flush() -> void:
	_process(0.0)
