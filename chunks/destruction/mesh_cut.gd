class_name MeshCut
extends RefCounted
## Cuts a building's own map mesh (demo-map's GLB, read straight from the file so it can run on a
## worker thread) into its pre-fracture pieces, so a live building wears exactly the art the map
## showed: same triangles, UVs, normals, tangents and materials (destruction/SWAP.md).
##
## Every map triangle is split by the pieces' convex hulls (pushed out by EPS, so faces lying on a
## hull face belong to it). Each part goes to the first piece that holds it; what lies outside every
## hull (pitched roofs over the flat roof slab, eaves, sills, chimneys, the plinth flare) is diced
## on a DICE_M grid and each bit goes to the nearest piece. Nothing is dropped or drawn twice.
## Only the hull faces inside the wall (fracture and room faces) are new geometry: `x`, drawn
## with the map's own opaque atlas material on its brick / concrete / plank / metal strips.

const EPS := 0.03
const OUT_EPS := 0.25       # outside faces reach this far: the map's skin, plinth flare, sills, posters
const REACH_M := 4.5        # pass 2: through the outside faces, for gables, parapets and pitched roofs
const DICE_M := 2.5
const GRID_M := 2.0
const GRID2_M := 6.0
const TOP_M := 0.5
const AREA_MIN := 1e-6

## demo-map/godot/assets/buildings/textures/atlas.json: strip rows, 512 px each, 16 px pad,
## 128 px per metre, u wraps every 16 m. V in the GLB = (row * 512 + 496 - v_m * 128) / 8192.
const ATLAS_H := 8192.0
const ROW_PX := 512.0
const PAD_PX := 16.0
const PX_M := 128.0
const U_M := 16.0
const BAND_M := 3.6
const STRIP := {"plaster_w": 0, "plaster_o": 1, "plaster_b": 2, "panel": 3, "brick": 4, "corr_wall": 5,
		"roof_rust": 6, "roof_slate": 7, "conc_rough": 8, "conc_floor": 9, "bitumen": 10, "planks": 11,
		"metal_paint": 12, "roller": 13, "debris": 14}
## Fracture (core) faces by piece material; room-side faces by kind.
const CORE_STRIP := {"brick": "brick", "concrete": "conc_rough", "slab_concrete": "conc_rough",
		"lintel": "conc_rough", "blockwall": "conc_rough", "timber": "planks", "steel": "metal_paint",
		"cladding": "corr_wall", "roof_sheet": "metal_paint"}

static var _glb := {}
static var _lock := Mutex.new()


# --------------------------------------------------------------------------- reading the GLB
## The GLB's JSON chunk, parsed once per file (any thread).
static func glb_index(path: String) -> Dictionary:
	_lock.lock()
	if _glb.has(path):
		var d: Dictionary = _glb[path]
		_lock.unlock()
		return d
	var out := {}
	var f := FileAccess.open(path, FileAccess.READ)
	if f:
		f.seek(12)
		var jlen := f.get_32()
		f.get_32()
		var j = JSON.parse_string(f.get_buffer(jlen).get_string_from_utf8())
		if j is Dictionary:
			var nodes := {}
			for k in (j["nodes"] as Array).size():
				var nd: Dictionary = j["nodes"][k]
				if nd.has("mesh") and nd.has("name"):
					nodes[String(nd["name"])] = int(nd["mesh"])
			out = {"json": j, "bin": 20 + jlen + 8, "nodes": nodes, "size": f.get_length()}
	_glb[path] = out
	_lock.unlock()
	return out


static func _acc(f: FileAccess, j: Dictionary, bin: int, i: int) -> PackedByteArray:
	var a: Dictionary = j["accessors"][i]
	var bv: Dictionary = j["bufferViews"][int(a["bufferView"])]
	var comps: int = {"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4}[a["type"]]
	var csize: int = {5126: 4, 5125: 4, 5123: 2, 5121: 1}[int(a["componentType"])]
	var el := comps * csize
	var stride := int(bv.get("byteStride", el))
	f.seek(bin + int(bv.get("byteOffset", 0)) + int(a.get("byteOffset", 0)))
	var cnt := int(a["count"])
	if stride == el:
		return f.get_buffer(cnt * el)
	var raw := f.get_buffer(stride * (cnt - 1) + el)
	var out := PackedByteArray()
	out.resize(cnt * el)
	for k in cnt:
		for b in el:
			out[k * el + b] = raw[k * stride + b]
	return out


## The node's mesh as Godot draws it: one entry per glTF primitive (= Godot surface, in order),
## {v, n, uv, idx} in the node's local frame, indices in Godot's (clockwise) winding.
static func read_mesh(path: String, node_name: String) -> Array:
	var gi := glb_index(path)
	if gi.is_empty() or not gi["nodes"].has(node_name):
		return []
	var j: Dictionary = gi["json"]
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		return []
	var out: Array = []
	for pr in j["meshes"][gi["nodes"][node_name]]["primitives"]:
		var at: Dictionary = pr["attributes"]
		if not (at.has("POSITION") and at.has("NORMAL") and at.has("TEXCOORD_0") and pr.has("indices")):
			return []
		var pf := _acc(f, j, gi["bin"], int(at["POSITION"])).to_float32_array()
		var nf := _acc(f, j, gi["bin"], int(at["NORMAL"])).to_float32_array()
		var uf := _acc(f, j, gi["bin"], int(at["TEXCOORD_0"])).to_float32_array()
		var ia := int(pr["indices"])
		var ct := int(j["accessors"][ia]["componentType"])
		var ib := _acc(f, j, gi["bin"], ia)
		var idx := PackedInt32Array()
		if ct == 5125:
			idx = ib.to_int32_array()
		elif ct == 5123:
			idx.resize(ib.size() / 2)
			for k in idx.size():
				idx[k] = ib.decode_u16(k * 2)
		else:
			idx.resize(ib.size())
			for k in idx.size():
				idx[k] = ib[k]
		for k in range(0, idx.size(), 3):                  # glTF counter-clockwise -> Godot clockwise
			var t := idx[k + 1]
			idx[k + 1] = idx[k + 2]
			idx[k + 2] = t
		var nv := pf.size() / 3
		var v := PackedVector3Array()
		var n := PackedVector3Array()
		var uv := PackedVector2Array()
		v.resize(nv); n.resize(nv); uv.resize(nv)
		for k in nv:
			v[k] = Vector3(pf[k * 3], pf[k * 3 + 1], pf[k * 3 + 2])
			n[k] = Vector3(nf[k * 3], nf[k * 3 + 1], nf[k * 3 + 2])
			uv[k] = Vector2(uf[k * 2], uf[k * 2 + 1])
		var mi := int(pr.get("material", -1))
		var mode := "OPAQUE"
		if mi >= 0 and j.has("materials"):
			mode = String(j["materials"][mi].get("alphaMode", "OPAQUE"))
		out.append({"v": v, "n": n, "uv": uv, "idx": idx, "mat": mi, "opaque": mode == "OPAQUE"})
	return out


## Tangents the way Godot's importer makes them (ensure_tangents: SurfaceTool, mikktspace).
static func add_tangents(s: Dictionary) -> void:
	var arr := []
	arr.resize(Mesh.ARRAY_MAX)
	arr[Mesh.ARRAY_VERTEX] = s["v"]
	arr[Mesh.ARRAY_NORMAL] = s["n"]
	arr[Mesh.ARRAY_TEX_UV] = s["uv"]
	arr[Mesh.ARRAY_INDEX] = s["idx"]
	var st := SurfaceTool.new()
	st.create_from_arrays(arr)
	st.generate_tangents()
	var out := st.commit_to_arrays()
	s["v"] = out[Mesh.ARRAY_VERTEX]
	s["n"] = out[Mesh.ARRAY_NORMAL]
	s["uv"] = out[Mesh.ARRAY_TEX_UV]
	s["t"] = out[Mesh.ARRAY_TANGENT]
	s["idx"] = out[Mesh.ARRAY_INDEX]


# --------------------------------------------------------------------------- cutting
## One output bucket: [v, n, t, uv].
static func _bucket() -> Array:
	return [PackedVector3Array(), PackedVector3Array(), PackedFloat32Array(), PackedVector2Array()]


static func _area2(poly: PackedVector3Array) -> float:
	var s := Vector3.ZERO
	for k in range(1, poly.size() - 1):
		s += (poly[k] - poly[0]).cross(poly[k + 1] - poly[0])
	return s.length()


## surfs: read_mesh() entries with tangents, M: node-local -> building-local.
## pieces: the pre-fracture records (faces `f` with tags 0 out / 1 room / 2 core), pts: their
## hull points (building-local). Returns {real: [i] -> {surface: bucket}, x: [i] -> bucket, stats}.
static func cut(surfs: Array, M: Transform3D, pieces: Array, pts: Array, x_rows: Array) -> Dictionary:
	var t0 := Time.get_ticks_usec()
	var n := pieces.size()
	var pl1: Array = []                          # [i] -> outward planes; outside faces pushed OUT_EPS
	var pl2: Array = []                          # ... outside faces pushed REACH_M (pass 2)
	var fl1: Array = []                          # the same planes flipped (what lies outside each face)
	var fl2: Array = []
	var lo1 := PackedVector3Array(); var hi1 := PackedVector3Array()
	var lo2 := PackedVector3Array(); var hi2 := PackedVector3Array()
	lo1.resize(n); hi1.resize(n); lo2.resize(n); hi2.resize(n)
	var grid1 := {}
	var grid2 := {}
	for i in n:
		var q: PackedVector3Array = pts[i]
		var a := Vector3(INF, INF, INF)
		var b := -a
		var c := Vector3.ZERO
		for p in q:
			a = a.min(p); b = b.max(p); c += p
		c /= maxf(q.size(), 1)
		var p1: Array[Plane] = []
		var p2: Array[Plane] = []
		var reach := Vector3.ZERO                # how far pass 2 reaches out along each axis
		for face in pieces[i]["f"]:
			var poly: Array = face[0]
			var nrm := Vector3.ZERO
			var fc := Vector3.ZERO
			for k in poly.size():
				var u: Vector3 = q[poly[k]]
				var w: Vector3 = q[poly[(k + 1) % poly.size()]]
				nrm += Vector3((u.y - w.y) * (u.z + w.z), (u.z - w.z) * (u.x + w.x), (u.x - w.x) * (u.y + w.y))
				fc += u
			fc /= poly.size()
			if nrm.length_squared() < 1e-12:
				continue
			nrm = nrm.normalized()
			if nrm.dot(fc - c) < 0.0:
				nrm = -nrm
			var out := int(face[1]) == 0
			var skin := int(face[1]) != 2               # outside and room side: the map's skins lie near them
			p1.append(Plane(nrm, nrm.dot(fc) + (OUT_EPS if skin else EPS)))
			p2.append(Plane(nrm, nrm.dot(fc) + (REACH_M if out else EPS)))
			if out:
				reach = reach.max(nrm.abs() * REACH_M)
		pl1.append(p1)
		pl2.append(p2)
		fl1.append(p1.map(func(q: Plane): return Plane(-q.normal, -q.d)))
		fl2.append(p2.map(func(q: Plane): return Plane(-q.normal, -q.d)))
		lo1[i] = a - Vector3.ONE * OUT_EPS
		hi1[i] = b + Vector3.ONE * OUT_EPS
		lo2[i] = a - reach - Vector3.ONE * EPS
		hi2[i] = b + reach + Vector3.ONE * EPS
		_grid_add(grid1, i, lo1[i], hi1[i], GRID_M)
		if reach != Vector3.ZERO:                 # only pieces with an outside face reach out
			_grid_add(grid2, i, lo2[i], hi2[i], GRID2_M)
	var real: Array = []
	real.resize(n)
	for i in n:
		real[i] = {}
	var t_set := Time.get_ticks_usec()
	var st := {"us_p1": 0, "us_p2": 0, "tris_in": 0, "parts": 0, "left_parts": 0, "area_in": 0.0, "area_reach": 0.0, "area_left": 0.0}
	var basis := M.basis
	var top := {}                                # Vector2i (TOP_M cells) -> highest map surface over it
	for si in surfs.size():
		var s: Dictionary = surfs[si]
		var V: PackedVector3Array = s["v"]
		var N: PackedVector3Array = s["n"]
		var T: PackedFloat32Array = s["t"]
		var UV: PackedVector2Array = s["uv"]
		var I: PackedInt32Array = s["idx"]
		var P := PackedVector3Array()
		P.resize(V.size())
		for k in V.size():
			P[k] = M * V[k]
		_raster_top(P, I, top)
		for k in range(0, I.size(), 3):
			var ia := I[k]; var ib := I[k + 1]; var ic := I[k + 2]
			var A := P[ia]; var B := P[ib]; var C := P[ic]
			var e0 := B - A
			var e1 := C - A
			var d00 := e0.dot(e0); var d01 := e0.dot(e1); var d11 := e1.dot(e1)
			var den := d00 * d11 - d01 * d01
			if absf(den) < 1e-14:
				continue
			st["tris_in"] += 1
			var tri := [ia, ib, ic, A, e0, e1, d00, d01, d11, den, N, T, UV, basis, si]
			var whole := PackedVector3Array([A, B, C])
			var bits0: Array = [whole]
			if maxf(maxf(e0.length_squared(), e1.length_squared()), (C - B).length_squared()) > DICE_M * DICE_M * 1.5:
				bits0 = _dice(whole)                # a big face goes in local bits, or its fragments meet
			var rest: Array = []                    # every piece along it (quadratic on long roofs and plinths)
			var u0 := Time.get_ticks_usec()
			for b0 in bits0:
				rest.append_array(_pass([_frag(b0)], pl1, fl1, lo1, hi1, grid1, GRID_M, real, tri, st, "area_in"))
			var u1 := Time.get_ticks_usec()
			st["us_p1"] += u1 - u0
			var rest2: Array = []
			for fr in rest:                         # beyond the skin: gables, pitched roofs, eaves
				rest2.append_array(_pass([fr], pl2, fl2, lo2, hi2, grid2, GRID2_M, real, tri, st, "area_reach"))
			rest = rest2
			var u2 := Time.get_ticks_usec()
			st["us_p2"] += u2 - u1
			for fr in rest:                         # outside every reach: dice, nearest piece
				for bit in _dice(fr[0]):
					var ctr := Vector3.ZERO
					for p in bit:
						ctr += p
					ctr /= bit.size()
					var i := _nearest(ctr, grid1, lo1, hi1, n)
					if i >= 0:
						st["left_parts"] += 1
						_emit(real[i], bit, tri, st, "area_left")
	st["us_setup"] = t_set - t0
	var u3 := Time.get_ticks_usec()
	var x: Array = []
	x.resize(n)
	var ceil_y := PackedFloat32Array()
	ceil_y.resize(n)
	var xr: Array = []
	xr.resize(n)
	var inside := _has_inside(surfs, M)                 # the map models its own interior (damaged buildings)
	st["map_inside"] = inside
	for i in n:
		ceil_y[i] = _ceiling(pts[i], top)
		var faces := _inner_faces(pieces[i], pts[i], x_rows, ceil_y[i], real[i], inside)
		x[i] = faces[0]
		xr[i] = faces[1]
		for si in real[i]:                               # the back of the map's own skin, from inside
			if surfs[si].get("opaque", true):
				_skin_backs(xr[i], real[i][si], x_rows)
	st["us_x"] = Time.get_ticks_usec() - u3
	st["ms"] = snappedf((Time.get_ticks_usec() - t0) / 1000.0, 0.1)
	for k in ["area_in", "area_reach", "area_left"]:
		st[k] = snappedf(st[k], 0.01)
	return {"real": real, "x": x, "xr": xr, "ceil": ceil_y, "stats": st}


## The map building's roofline: every non-vertical map triangle sampled every ~TOP_M / 2, each
## TOP_M cell keeping the highest point over it. New faces never rise above it (the pieces are a
## footprint skeleton: straight walls and a flat roof slab where the map has eaves and pitches).
static func _raster_top(P: PackedVector3Array, I: PackedInt32Array, top: Dictionary) -> void:
	for k in range(0, I.size(), 3):
		var A := P[I[k]]
		var e0 := P[I[k + 1]] - A
		var e1 := P[I[k + 2]] - A
		var fn := e0.cross(e1)
		if fn.length_squared() < 1e-10 or absf(fn.normalized().y) < 0.15:
			continue                                     # walls don't make a roofline
		var m := clampi(ceili(maxf(e0.length(), e1.length()) / (TOP_M * 0.5)), 1, 60)
		for a in m + 1:
			for b in m + 1 - a:
				var q := A + e0 * (float(a) / m) + e1 * (float(b) / m)
				var c := Vector2i(floori(q.x / TOP_M), floori(q.z / TOP_M))
				if q.y > float(top.get(c, -INF)):
					top[c] = q.y


## The lowest roofline over a piece's footprint (inset), or INF where the map has nothing over it.
static func _ceiling(q: PackedVector3Array, top: Dictionary) -> float:
	var a := Vector3(INF, INF, INF)
	var b := -a
	for p in q:
		a = a.min(p); b = b.max(p)
	var lo := Vector2i(floori((a.x + 0.1) / TOP_M), floori((a.z + 0.1) / TOP_M))
	var hi := Vector2i(floori((b.x - 0.1) / TOP_M), floori((b.z - 0.1) / TOP_M))
	var c := INF
	for x in range(lo.x, maxi(hi.x, lo.x) + 1):
		for z in range(lo.y, maxi(hi.y, lo.y) + 1):
			if top.has(Vector2i(x, z)):
				c = minf(c, float(top[Vector2i(x, z)]))
	return c - 0.03 if c < INF else INF


static func _grid_add(grid: Dictionary, i: int, a: Vector3, b: Vector3, gm: float) -> void:
	var g0 := Vector3i((a / gm).floor())
	var g1 := Vector3i((b / gm).floor())
	for gx in range(g0.x, g1.x + 1):
		for gy in range(g0.y, g1.y + 1):
			for gz in range(g0.z, g1.z + 1):
				var key := Vector3i(gx, gy, gz)
				if not grid.has(key):
					grid[key] = PackedInt32Array()
				grid[key].append(i)


static func _frag(poly: PackedVector3Array) -> Array:
	var a := poly[0]
	var b := poly[0]
	for p in poly:
		a = a.min(p); b = b.max(p)
	return [poly, a, b]


## Split fragments by the pieces' hulls: each part inside a hull is emitted to that piece; what is
## outside all of them is returned.
static func _pass(frags: Array, planes: Array, flips: Array, lo: PackedVector3Array, hi: PackedVector3Array,
		grid: Dictionary, gm: float, real: Array, tri: Array, st: Dictionary, key: String) -> Array:
	var flo: Vector3 = frags[0][1]
	var fhi: Vector3 = frags[0][2]
	for f in frags:
		flo = flo.min(f[1]); fhi = fhi.max(f[2])
	var cand := {}
	var g0 := Vector3i((flo / gm).floor())
	var g1 := Vector3i((fhi / gm).floor())
	for gx in range(g0.x, g1.x + 1):
		for gy in range(g0.y, g1.y + 1):
			for gz in range(g0.z, g1.z + 1):
				for i in grid.get(Vector3i(gx, gy, gz), PackedInt32Array()):
					if not cand.has(i) and lo[i].x <= fhi.x and hi[i].x >= flo.x and lo[i].y <= fhi.y \
							and hi[i].y >= flo.y and lo[i].z <= fhi.z and hi[i].z >= flo.z:
						cand[i] = true
	var rest := frags
	for i in cand:
		var li := lo[i]
		var hj := hi[i]
		var keep: Array = []
		for fr in rest:
			var a: Vector3 = fr[1]
			var b: Vector3 = fr[2]
			if a.x > hj.x or b.x < li.x or a.y > hj.y or b.y < li.y or a.z > hj.z or b.z < li.z:
				keep.append(fr)
				continue
			var inside: PackedVector3Array = fr[0]
			for k in planes[i].size():
				var o := Geometry3D.clip_polygon(inside, flips[i][k])
				if o.size() < 3:
					continue                              # wholly behind this face
				var ins := Geometry3D.clip_polygon(inside, planes[i][k])
				if ins.size() < 3:
					keep.append(_frag(inside))            # (the rest of it) wholly outside the piece
					inside = ins
					break
				var ao := _area2(o)
				if ao > AREA_MIN:
					if ao + _area2(ins) > _area2(inside) * 1.0005 + AREA_MIN:
						inside = ins                      # it lies on the plane: both sides kept it; once only
						continue
					keep.append(_frag(o))
				inside = ins
			if inside.size() >= 3:
				_emit(real[i], inside, tri, st, key)
		rest = keep
		if rest.is_empty():
			break
	return rest


static func _emit(dst: Dictionary, poly: PackedVector3Array, tri: Array, st: Dictionary, area_key: String) -> void:
	var a2 := _area2(poly)
	if a2 <= AREA_MIN:
		return
	st[area_key] += a2 * 0.5
	st["parts"] += 1
	var si: int = tri[14]
	if not dst.has(si):
		dst[si] = _bucket()
	var bk: Array = dst[si]
	var ia: int = tri[0]; var ib: int = tri[1]; var ic: int = tri[2]
	var A: Vector3 = tri[3]; var e0: Vector3 = tri[4]; var e1: Vector3 = tri[5]
	var d00: float = tri[6]; var d01: float = tri[7]; var d11: float = tri[8]; var den: float = tri[9]
	var N: PackedVector3Array = tri[10]; var T: PackedFloat32Array = tri[11]; var UV: PackedVector2Array = tri[12]
	var basis: Basis = tri[13]
	var vn := PackedVector3Array(); var vt := PackedFloat32Array(); var vu := PackedVector2Array()
	vn.resize(poly.size()); vt.resize(poly.size() * 4); vu.resize(poly.size())
	for k in poly.size():
		var e2 := poly[k] - A
		var d20 := e2.dot(e0)
		var d21 := e2.dot(e1)
		var bv := (d11 * d20 - d01 * d21) / den
		var bw := (d00 * d21 - d01 * d20) / den
		var bu := 1.0 - bv - bw
		vn[k] = (basis * (N[ia] * bu + N[ib] * bv + N[ic] * bw)).normalized()
		var tg := basis * (Vector3(T[ia * 4], T[ia * 4 + 1], T[ia * 4 + 2]) * bu
				+ Vector3(T[ib * 4], T[ib * 4 + 1], T[ib * 4 + 2]) * bv
				+ Vector3(T[ic * 4], T[ic * 4 + 1], T[ic * 4 + 2]) * bw)
		tg = (tg - vn[k] * vn[k].dot(tg)).normalized()
		vt[k * 4] = tg.x; vt[k * 4 + 1] = tg.y; vt[k * 4 + 2] = tg.z; vt[k * 4 + 3] = T[ia * 4 + 3]
		vu[k] = UV[ia] * bu + UV[ib] * bv + UV[ic] * bw
	for k in range(1, poly.size() - 1):                       # fan, winding kept
		for m in [0, k, k + 1]:
			bk[0].append(poly[m]); bk[1].append(vn[m]); bk[3].append(vu[m])
			bk[2].append(vt[m * 4]); bk[2].append(vt[m * 4 + 1]); bk[2].append(vt[m * 4 + 2]); bk[2].append(vt[m * 4 + 3])


## A convex polygon split on the DICE_M grid along x, y and z.
static func _dice(poly: PackedVector3Array) -> Array:
	var bits: Array = [poly]
	for ax in [Vector3.RIGHT, Vector3.UP, Vector3.BACK]:
		var nxt: Array = []
		for b in bits:
			var mn := INF
			var mx := -INF
			for p in b:
				mn = minf(mn, p.dot(ax)); mx = maxf(mx, p.dot(ax))
			var cur: PackedVector3Array = b
			var g := (floorf(mn / DICE_M) + 1.0) * DICE_M
			while g < mx and cur.size() >= 3:
				var below := Geometry3D.clip_polygon(cur, Plane(ax, g))
				var above := Geometry3D.clip_polygon(cur, Plane(-ax, -g))
				if below.size() >= 3 and above.size() >= 3 and _area2(below) + _area2(above) > _area2(cur) * 1.0005 + AREA_MIN:
					break                                # on the grid plane itself: keep it whole
				if below.size() >= 3:
					nxt.append(below)
				cur = above
				g += DICE_M
			if cur.size() >= 3:
				nxt.append(cur)
		bits = nxt
	return bits.filter(func(x): return _area2(x) > AREA_MIN)


static func _nearest(p: Vector3, grid: Dictionary, lo: PackedVector3Array, hi: PackedVector3Array, n: int) -> int:
	var c := Vector3i((p / GRID_M).floor())
	var best := -1
	var bd := INF
	for r in range(0, 6):
		for gx in range(c.x - r, c.x + r + 1):
			for gy in range(c.y - r, c.y + r + 1):
				for gz in range(c.z - r, c.z + r + 1):
					if maxi(maxi(absi(gx - c.x), absi(gy - c.y)), absi(gz - c.z)) != r:
						continue
					for i in grid.get(Vector3i(gx, gy, gz), PackedInt32Array()):
						var q := p.clamp(lo[i], hi[i])
						var d := q.distance_squared_to(p)
						if d < bd:
							bd = d; best = i
		if best >= 0 and sqrt(bd) < r * GRID_M:
			return best
	if best < 0:
		for i in n:
			var d := p.clamp(lo[i], hi[i]).distance_squared_to(p)
			if d < bd:
				bd = d; best = i
	return best


## The piece's new faces on the atlas strips: [fracture faces, room-side faces], each [v, n, t, uv].
## x_rows: [room-side strip for walls, for slabs] (e.g. ["plaster_w", "conc_floor"]). A room-side
## face is left out where the map mesh already has its own inside there (`own`: the piece's share of
## the map mesh, {surface: [v, n, t, uv]}), so a map interior is never painted over.
static func _inner_faces(p: Dictionary, q: PackedVector3Array, x_rows: Array, ceil_y := INF, own := {},
		map_inside := false) -> Array:
	var bk := _bucket()
	var br := _bucket()
	var outer := false                                   # an outside wall: its outside face is the map's skin
	var c := Vector3.ZERO
	for v in q:
		c += v
	c /= maxf(q.size(), 1)
	var flat: bool = p["kind"] in ["slab", "roof"]
	for face in p["f"]:
		var tag := int(face[1])
		var poly := PackedVector3Array()
		for k in face[0]:
			poly.append(q[k])
		var nrm := Vector3.ZERO
		var fc := Vector3.ZERO
		for k in poly.size():
			var u := poly[k]
			var w := poly[(k + 1) % poly.size()]
			nrm += Vector3((u.y - w.y) * (u.z + w.z), (u.z - w.z) * (u.x + w.x), (u.x - w.x) * (u.y + w.y))
			fc += u
		fc /= poly.size()
		if nrm.length_squared() < 1e-12:
			continue
		nrm = nrm.normalized()
		if nrm.dot(fc - c) < 0.0:
			nrm = -nrm
			poly.reverse()
		var strip: String = CORE_STRIP.get(p["mat"], "conc_rough")
		if tag == 1 and (flat or not map_inside):          # a map that models its inside shows bare brick:
			strip = x_rows[1] if flat else x_rows[0]       # the bake's inner walls match it, not plaster
		if ceil_y < INF:
			poly = Geometry3D.clip_polygon(poly, Plane(Vector3.UP, ceil_y))   # nothing above the map's roofline
			if poly.size() < 3:
				continue
		if tag == 0:                                       # outside: the map's own skin. Only the walls the bake
			if int(p.get("wall", -1)) < 100:               # adds inside (wall >= 100) have an "outside" side the
				continue                                       # map doesn't draw; an outer wall's stays the map's, even
			if not own.is_empty() and _covered(poly, nrm, own, 1.0) >= 0.4:   # where the map has a window there
				continue
			face_bucket(br, poly, nrm, CORE_STRIP.get(p["mat"], "conc_rough") if map_inside else x_rows[0])
		elif tag == 1:
			if map_inside and not flat and int(p.get("wall", -1)) >= 0 and int(p.get("wall", -1)) < 100:
				continue                                       # an outer wall of a map that models its inside (its
				                                               # windows go through: a room face would plug them)
			if _covered(poly, nrm, own) < 0.4:
				face_bucket(br, poly, nrm, strip)
		else:
			face_bucket(bk, poly, nrm, strip)
	return [bk, br]


## The inner side of the map's single-sided shell: each opaque map triangle again, facing the other
## way, on the plaster strip (walls) or the floor strip (under roofs), mapped on world axes so
## neighbouring triangles line up. From outside they face away and are never drawn; from inside a
## broken building they are the walls and ceilings the map never modelled.
static func _skin_backs(dst: Array, bk: Array, x_rows: Array) -> void:
	var V: PackedVector3Array = bk[0]
	var wall_row := float(STRIP.get(x_rows[0], 0))
	var flat_row := float(STRIP.get(x_rows[1], 9))
	var faces := {}                                      # where map faces lie (2 cm cells): a face already
	for k in range(0, V.size(), 3):                      # two-sided in the map (glass, doors) gets no back
		var fr0 := -(V[k + 1] - V[k]).cross(V[k + 2] - V[k])
		if fr0.length_squared() < 1e-12:
			continue
		var key := Vector3i(((V[k] + V[k + 1] + V[k + 2]) / 3.0 * 50.0).round())
		if not faces.has(key):
			faces[key] = []
		faces[key].append(fr0.normalized())
	for k in range(0, V.size(), 3):
		var a := V[k]
		var b := V[k + 1]
		var c := V[k + 2]
		var fr := -(b - a).cross(c - a)
		var l := fr.length()
		if l < 1e-6:
			continue
		var twin := false
		var nf := fr / l
		for other in faces.get(Vector3i(((a + b + c) / 3.0 * 50.0).round()), []):
			if (other as Vector3).dot(nf) < -0.9:
				twin = true
		if twin:
			continue
		var nb := -fr / l                                # the back's normal
		var U: Vector3
		var Vd: Vector3
		var row: float
		if absf(nb.y) > 0.7:
			U = Vector3.RIGHT
			Vd = Vector3.BACK
			row = flat_row
		else:
			U = Vector3.UP.cross(nb).normalized()
			Vd = Vector3.UP
			row = wall_row
		var lo := minf(minf(a.dot(Vd), b.dot(Vd)), c.dot(Vd))
		var hi := maxf(maxf(a.dot(Vd), b.dot(Vd)), c.dot(Vd))
		var base := floorf(lo / BAND_M) * BAND_M
		if hi - base > BAND_M:
			base = lo
		var sc := minf(1.0, BAND_M / maxf(hi - base, 1e-6))
		var w := (1.0 if nb.cross(U).dot(-Vd) > 0.0 else -1.0) * _TSIGN
		for p: Vector3 in [a, c, b]:                     # reversed: front on the inside
			var tv: float = (p.dot(Vd) - base) * sc
			dst[0].append(p); dst[1].append(nb)
			dst[3].append(Vector2(p.dot(U) / U_M, (row * ROW_PX + ROW_PX - PAD_PX - tv * PX_M) / ATLAS_H))
			dst[2].append(U.x); dst[2].append(U.y); dst[2].append(U.z); dst[2].append(w)


## Whether a piece's outside face is covered by the map's skin (an outer wall, not one the bake added).
static func _is_outer(p: Dictionary, q: PackedVector3Array, own: Dictionary) -> bool:
	if own.is_empty():
		return false
	var c := Vector3.ZERO
	for v in q:
		c += v
	c /= maxf(q.size(), 1)
	for face in p["f"]:
		if int(face[1]) != 0:
			continue
		var poly := PackedVector3Array()
		for k in face[0]:
			poly.append(q[k])
		var nrm := (poly[1] - poly[0]).cross(poly[2] - poly[0]).normalized()
		if nrm.dot(poly[0] - c) < 0.0:
			nrm = -nrm
		if _covered(poly, nrm, own, 1.0) >= 0.4:
			return true
	return false


## The map building models its inside (its damaged state: inner wall faces): inward-facing wall
## area at least a quarter of the outward-facing.
static func _has_inside(surfs: Array, M: Transform3D) -> bool:
	var inw := 0.0
	var outw := 0.0
	for s in surfs:
		var V: PackedVector3Array = s["v"]
		var I: PackedInt32Array = s["idx"]
		for k in range(0, I.size(), 3):
			var a := M * V[I[k]]
			var b := M * V[I[k + 1]]
			var c := M * V[I[k + 2]]
			var fn := -(b - a).cross(c - a)
			var l := fn.length()
			if l < 1e-6 or absf(fn.y) > 0.3 * l:
				continue
			var m := (a + b + c) / 3.0
			if fn.x * m.x + fn.z * m.z < 0.0:
				inw += l
			else:
				outw += l
	return inw > 0.25 * outw


## How much of a room-side face the map mesh already covers with its own inside: map triangles of
## this piece facing the same way within 15 cm of the face's plane, as a share of the face's area.
static func _covered(poly: PackedVector3Array, nrm: Vector3, own: Dictionary, band := 0.15) -> float:
	var area := _area2(poly) * 0.5
	if area < 1e-4 or own.is_empty():
		return 0.0
	var d0 := nrm.dot(poly[0])
	var got := 0.0
	for si in own:
		var V: PackedVector3Array = own[si][0]
		for k in range(0, V.size(), 3):
			var a := V[k]
			var fn := -(V[k + 1] - a).cross(V[k + 2] - a)        # Godot: clockwise front
			var l := fn.length()
			if l < 1e-8 or fn.dot(nrm) < 0.85 * l:
				continue
			if absf(nrm.dot((a + V[k + 1] + V[k + 2]) / 3.0) - d0) > band:
				continue
			got += l * 0.5
	return got / area


## One planar polygon (counter-clockwise seen from outside, normal `nrm`) into bucket `bk`, mapped
## onto atlas strip `strip` with its tangents.
static func face_bucket(bk: Array, poly: PackedVector3Array, nrm: Vector3, strip: String) -> void:
	if true:
		var row := float(STRIP.get(strip, 8))
		var U: Vector3
		if absf(nrm.y) > 0.7:
			U = Vector3.RIGHT if absf(nrm.x) < 0.7 else Vector3.BACK
			U = (U - nrm * nrm.dot(U)).normalized()
		else:
			U = Vector3.UP.cross(nrm).normalized()
		var Vd := nrm.cross(U)                              # in-plane, ~up on walls
		var vmin := INF
		var vmax := -INF
		for v in poly:
			vmin = minf(vmin, v.dot(Vd)); vmax = maxf(vmax, v.dot(Vd))
		var vs := minf(1.0, BAND_M / maxf(vmax - vmin, 1e-6))
		# uv.y falls as Vd rises (atlas rows run downwards), so the binormal is -Vd
		var w := 1.0 if nrm.cross(U).dot(-Vd) > 0.0 else -1.0
		w *= _TSIGN
		var uvs := PackedVector2Array()
		for v in poly:
			var tv := (v.dot(Vd) - vmin) * vs
			uvs.append(Vector2(v.dot(U) / U_M, (row * ROW_PX + ROW_PX - PAD_PX - tv * PX_M) / ATLAS_H))
		for k in range(1, poly.size() - 1):
			for m in [0, k + 1, k]:                            # clockwise seen from outside (Godot front)
				bk[0].append(poly[m]); bk[1].append(nrm); bk[3].append(uvs[m])
				bk[2].append(U.x); bk[2].append(U.y); bk[2].append(U.z); bk[2].append(w)


# --------------------------------------------------------------------------- debris shards
## Triangles [v, n, t, uv] (non-indexed) split by `plane`: [behind, in front], each [v, n, t, uv],
## attributes interpolated on the cut.
static func split_tris(bk: Array, plane: Plane) -> Array:
	var out := [_bucket(), _bucket()]
	var V: PackedVector3Array = bk[0]
	var N: PackedVector3Array = bk[1]
	var T: PackedFloat32Array = bk[2]
	var UV: PackedVector2Array = bk[3]
	var flip := Plane(-plane.normal, -plane.d)
	for k in range(0, V.size(), 3):
		var da := plane.distance_to(V[k]); var db := plane.distance_to(V[k + 1]); var dc := plane.distance_to(V[k + 2])
		if da <= 0.0 and db <= 0.0 and dc <= 0.0:
			_copy_tri(out[0], bk, k)
			continue
		if da >= 0.0 and db >= 0.0 and dc >= 0.0:
			_copy_tri(out[1], bk, k)
			continue
		var tri := PackedVector3Array([V[k], V[k + 1], V[k + 2]])
		var A := V[k]
		var e0 := V[k + 1] - A
		var e1 := V[k + 2] - A
		var d00 := e0.dot(e0); var d01 := e0.dot(e1); var d11 := e1.dot(e1)
		var den := d00 * d11 - d01 * d01
		if absf(den) < 1e-14:
			continue
		for side in 2:
			var poly := Geometry3D.clip_polygon(tri, plane if side == 0 else flip)
			if poly.size() < 3:
				continue
			var dst: Array = out[side]
			var vn := PackedVector3Array(); var vt := PackedFloat32Array(); var vu := PackedVector2Array()
			vn.resize(poly.size()); vt.resize(poly.size() * 4); vu.resize(poly.size())
			for m in poly.size():
				var e2 := poly[m] - A
				var d20 := e2.dot(e0)
				var d21 := e2.dot(e1)
				var bv := (d11 * d20 - d01 * d21) / den
				var bw := (d00 * d21 - d01 * d20) / den
				var bu := 1.0 - bv - bw
				vn[m] = (N[k] * bu + N[k + 1] * bv + N[k + 2] * bw).normalized()
				for c in 4:
					vt[m * 4 + c] = T[k * 4 + c] * bu + T[(k + 1) * 4 + c] * bv + T[(k + 2) * 4 + c] * bw
				vt[m * 4 + 3] = T[k * 4 + 3]
				vu[m] = UV[k] * bu + UV[k + 1] * bv + UV[k + 2] * bw
			for m in range(1, poly.size() - 1):
				for q in [0, m, m + 1]:
					dst[0].append(poly[q]); dst[1].append(vn[q]); dst[3].append(vu[q])
					for c in 4:
						dst[2].append(vt[q * 4 + c])
	return out


static func _copy_tri(dst: Array, bk: Array, k: int) -> void:
	for m in 3:
		dst[0].append(bk[0][k + m]); dst[1].append(bk[1][k + m]); dst[3].append(bk[3][k + m])
		for c in 4:
			dst[2].append(bk[2][(k + m) * 4 + c])


## A convex hull's points split by `plane`: [behind, in front], each with the hull's points on that
## side plus where the hull crosses the plane (extra inner points don't change a convex hull), and
## the cross-section (the cap) as a polygon counter-clockwise seen along +normal.
static func split_hull(q: PackedVector3Array, plane: Plane) -> Array:
	var back := PackedVector3Array()
	var front := PackedVector3Array()
	var cut := PackedVector3Array()
	var d := PackedFloat32Array()
	d.resize(q.size())
	for k in q.size():
		d[k] = plane.distance_to(q[k])
		if d[k] <= 0.0:
			back.append(q[k])
		if d[k] >= 0.0:
			front.append(q[k])
	for a in q.size():
		for b in range(a + 1, q.size()):
			if (d[a] < 0.0 and d[b] > 0.0) or (d[a] > 0.0 and d[b] < 0.0):
				var p := q[a].lerp(q[b], d[a] / (d[a] - d[b]))
				cut.append(p)
	back.append_array(cut)
	front.append_array(cut)
	var cap := PackedVector3Array()
	if cut.size() >= 3:
		var n := plane.normal
		var U := (Vector3.UP if absf(n.y) < 0.9 else Vector3.RIGHT).cross(n).normalized()
		var W := n.cross(U)
		var flat := PackedVector2Array()
		for p in cut:
			flat.append(Vector2(p.dot(U), p.dot(W)))
		var hull := Geometry2D.convex_hull(flat)            # counter-clockwise, first point repeated
		var o := plane.normal * plane.d
		for k in hull.size() - 1:
			var p2: Vector2 = hull[k]
			cap.append(o + U * (p2.x - o.dot(U)) + W * (p2.y - o.dot(W)) + U * o.dot(U) + W * o.dot(W))
		if cap.size() >= 3 and (cap[1] - cap[0]).cross(cap[2] - cap[0]).dot(n) < 0.0:
			cap.reverse()
	return [back, front, cap]


## Godot's tangent-sign convention relative to cross(N, T) . binormal (checked against SurfaceTool
## in tests/check_mesh_cut.gd).
const _TSIGN := -1.0
