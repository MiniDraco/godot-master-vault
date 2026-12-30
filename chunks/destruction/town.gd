class_name DestructionTown
extends Node3D
## Every standing map building made destructible without paying for it up front
## (DESIGN.md §2.7). A building starts as the map's own merged mesh plus proxy boxes (its outer
## walls with their real door and window openings, the plinth and the roof) on L_WORLD. When a
## machine comes within PREPARE_M its pieces are prepared on a WorkerThreadPool thread; when a
## round, a walker or a vehicle hits it, it goes live: the map mesh hides, the proxy goes, and a
## Building takes its place, already prepared. Live buildings that are still untouched retire
## back to their proxy once every machine is RETIRE_M away; damaged ones stay (damage persists).
##
## Looks (destruction/SWAP.md): the prepare also cuts the map's own mesh into the pieces (MeshCut,
## read from the building's GLB), and the map mesh stays on screen after going live until the first
## piece goes, so the swap shows nothing; the chunks then carry the map's triangles and materials.
## The worker publishes the physics data first ("ready": it can go live) and the cut after it, so a
## round on a building nobody was near waits no longer than it did before; a building that went
## live without its art keeps the map mesh up until the art arrives (Building.attach_look).
##
## Hidden health (destruction/HEALTH.md): every building's health is the share of its mass still
## standing (1.0 while untouched), plus repair work; the player never sees it, the 4X does. Under
## `collapse_at` the building comes down (Building.collapse) and counts as destroyed. repair(id, x)
## ticks health back up; at full the building resets to the intact map mesh, rubble and all.
##   signals: building_health(id, h) on any change; building_damaged(id, h) when damage lowers it;
##            building_collapsed(id); building_repaired(id)
##   calls:   health(id), is_destroyed(id), damaged_near(pos, r), repair(id, amount), collapse(id)
##
## Host contract (`host`): `stage` (Node3D), `buildings` (Dictionary id -> Building), and the
## Building `world` callbacks (spawn_debris, event, ...). The host's ray and contact code calls
## touch() or replay_when_live() when it meets a body with meta "town_proxy".

signal building_health(id: String, health: float)
signal building_damaged(id: String, health: float)
signal building_collapsed(id: String)
signal building_repaired(id: String)

const PREPARE_M := 70.0
const DROP_M := 140.0
const RETIRE_M := 150.0
const SECTION_M := 10.0
const CELL_M := 64.0
const MAX_TASKS := 2
const MAX_ARTS := 2                # art cuts at a time (low priority: physics prepares go first)
const SCAN_S := 0.25

var host: Node
var recs := {}                     # id -> record (see _add)
var grid := {}                     # Vector2i -> [ids]
var anchors: Array = []            # Node3D: machines and the pilot
var stats := {"buildings": 0, "proxy_boxes": 0, "prepared": 0, "went_live": 0, "retired": 0, "live": 0,
		"live_peak": 0, "prepare_ms_max": 0.0, "live_ms_max": 0.0, "urgent_waits": 0, "sync_prepares": 0,
		"setup_ms": 0.0, "tick_us_avg": 0.0, "tick_us_max": 0.0, "active": 0}
var _mutex := Mutex.new()
var _tasks := 0
var _arts := 0
var _scan := 0.0
var _rng := RandomNumberGenerator.new()
var _replay: Array = []            # [physics frame queued, Callable]
var _active := {}                  # ids not resting as a plain proxy: the only ones a tick looks at
var _tick_us := 0.0                # this node's own cost per physics tick (stats tick_us_avg / max)
var _ticks := 0
const MIN_LIVE_MS := 5000          # a building just made live is not retired again straight away
## Optional sound hook, (id: String, pos: Vector3) -> void, e.g. `func(id, p): sfx.play(id, p)` with
## audio/'s SfxBank. Ids as audio/ names them: "wall_collapse" (a section goes, or a ram breaks
## masonry or timber), "building_collapse" (a building first drops below the collapsed line,
## integrity 0.6), "metal_impact_heavy" (a ram breaks cladding or steel).
var sound: Callable
## Map town node name -> GLB path, for maps loaded at runtime (GLTFDocument). Otherwise the GLB is
## the instanced scene's own file (the town node's scene_file_path).
var glb_paths := {}
## false: the old look, the plain vertex-colour pieces replace the map mesh on going live (A/B shots).
var cut_map_mesh := true
var _data_root := "res://modules/destruction/data/"
## Health under this brings the whole building down (destroyed until repaired).
var collapse_at := 0.45
var sound_log: Array = []          # [t, id] of what was asked for (tests read this)
const SECTION_PIECES := 6          # this many pieces gone between scans is "a section"
const SOUND_GAP_MS := 1500         # per building, so a cascade is one sound, not twenty


## Find every indexed building under `map_buildings` (the map's Buildings node) and give it a
## proxy. `data_root` is where town_index.json and town/ live.
func setup(map_buildings: Node3D, host_: Node, data_root := "res://modules/destruction/data/") -> void:
	var t0 := Time.get_ticks_msec()
	host = host_
	_data_root = data_root
	if "--destruction-old-look" in OS.get_cmdline_user_args():
		cut_map_mesh = false                          # A/B: the old look (plain pieces on going live)
	_rng.seed = 7
	var idx: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(data_root + "town_index.json"))
	var rows := {}
	for r in idx["buildings"]:
		rows[r["id"]] = r
	var nodes := {}
	_collect(map_buildings, rows, nodes)
	for id in nodes:
		_add(id, rows[id], nodes[id], data_root)
	stats["buildings"] = recs.size()
	stats["setup_ms"] = Time.get_ticks_msec() - t0


func _collect(n: Node, rows: Dictionary, out: Dictionary) -> void:
	for c in n.get_children():
		if rows.has(String(c.name)) and c is Node3D:
			out[String(c.name)] = c
		elif c.get_child_count() > 0 and not (c is MeshInstance3D):
			_collect(c, rows, out)


func _add(id: String, row: Dictionary, node: Node3D, data_root: String) -> void:
	var file: String = data_root + "town/" + String(row["file"]).get_file()   # (no res:// literal: game/ sync rewrites those)
	var xf := Transform3D(Basis(Vector3.UP, -deg_to_rad(float(row["map_rot_deg"]))), node.global_position)
	var body := StaticBody3D.new()
	body.name = id + "_proxy"
	body.collision_layer = DRules.L_WORLD
	body.collision_mask = 0
	body.set_meta("town_proxy", self)
	body.set_meta("proxy_id", id)
	for p in row["proxy"]:
		var cs := CollisionShape3D.new()
		var bx := BoxShape3D.new()
		bx.size = Vector3(p[3], p[4], p[5]) * 2.0
		cs.shape = bx
		cs.transform = Transform3D(Basis(Vector3.UP, float(p[6])), Vector3(p[0], p[1], p[2]))
		body.add_child(cs)
	add_child(body)
	body.global_transform = xf
	stats["proxy_boxes"] += row["proxy"].size()
	recs[id] = {"id": id, "row": row, "file": file, "node": node, "xf": xf, "proxy": body, "state": "proxy",
			"prep": {}, "building": null, "pending": [], "urgent": false, "damaged": row.get("state") == "damaged"}
	var k := _cell(xf.origin)
	if not grid.has(k):
		grid[k] = []
	grid[k].append(id)


func _cell(p: Vector3) -> Vector2i:
	return Vector2i(floori(p.x / CELL_M), floori(p.z / CELL_M))


func ids_near(p: Vector3, r: float) -> Array:
	var out: Array = []
	var c := _cell(p)
	var k := ceili(r / CELL_M)
	for dx in range(-k, k + 1):
		for dz in range(-k, k + 1):
			for id in grid.get(c + Vector2i(dx, dz), []):
				var o: Vector3 = recs[id]["xf"].origin
				if Vector2(o.x - p.x, o.z - p.z).length() - float(recs[id]["row"]["radius_m"]) < r:
					out.append(id)
	return out


# --------------------------------------------------------------------------- activation
## A machine ran into, or is about to run into, this building: make it live as soon as it can.
func touch(id: String) -> void:
	var r: Dictionary = recs.get(id, {})
	if r.is_empty() or r["state"] == "live":
		return
	r["urgent"] = true
	_active[id] = true
	if r["state"] == "proxy":
		_prepare(r)


## A round hit the proxy: replay it (a Callable) once the building is live.
func replay_when_live(id: String, replay: Callable) -> void:
	var r: Dictionary = recs.get(id, {})
	if r.is_empty():
		return
	if r["state"] == "live":
		replay.call()
		return
	r["pending"].append(replay)
	touch(id)


# --------------------------------------------------------------------------- hidden health
## 0..1: the share of the building still standing plus repair work so far. 1.0 while untouched.
func health(id: String) -> float:
	var r: Dictionary = recs.get(id, {})
	if r.is_empty() or r["state"] != "live" or not is_instance_valid(r["building"]):
		return 1.0
	var b: Building = r["building"]
	return clampf((0.0 if b.collapsed else b.standing()) + float(r.get("repair", 0.0)), 0.0, 1.0)


func is_destroyed(id: String) -> bool:
	var r: Dictionary = recs.get(id, {})
	return not r.is_empty() and r["state"] == "live" and is_instance_valid(r["building"]) and (r["building"] as Building).collapsed


## Buildings under full health within r of pos, nearest first (what a repair truck looks for).
func damaged_near(pos: Vector3, r: float) -> Array:
	var out: Array = []
	for id in ids_near(pos, r):
		if recs[id]["state"] == "live" and health(id) < 0.999:
			out.append(id)
	out.sort_custom(func(a, b): return recs[a]["xf"].origin.distance_to(pos) < recs[b]["xf"].origin.distance_to(pos))
	return out


## Repair work on a damaged or destroyed building: `amount` of health (0..1). Returns the new
## health; at full the building resets to the intact map mesh (building_repaired).
func repair(id: String, amount: float) -> float:
	var r: Dictionary = recs.get(id, {})
	if r.is_empty() or r["state"] != "live" or amount <= 0.0:
		return health(id)
	r["repair"] = float(r.get("repair", 0.0)) + amount
	var h := health(id)
	if h >= 0.999:
		_restore(r)
		return 1.0
	r["last_h"] = h
	building_health.emit(id, h)
	return h


## Bring a building down now (the war layer, scripted beats); live first if it has to be.
func collapse(id: String) -> void:
	var b := make_live(id)
	if b and not b.collapsed:
		b.collapse()
		_health_check(recs[id])


## The building is whole again: its pieces, debris and rubble go, the map mesh and proxy come back.
func _restore(r: Dictionary) -> void:
	var b: Building = r["building"]
	if host.has_method("forget"):
		host.forget(b)
	host.buildings.erase(b.id)
	b.queue_free()
	var node: Node3D = r["node"]
	node.visible = true
	if node is GeometryInstance3D:
		RenderingServer.instance_set_visible((node as GeometryInstance3D).get_instance(), true)
	r["proxy"].process_mode = Node.PROCESS_MODE_INHERIT
	r["proxy"].collision_layer = DRules.L_WORLD
	r["building"] = null
	r["state"] = "proxy"
	r["prep"] = {}
	for k in ["repair", "last_h", "heard", "collapsed", "sound_at", "look", "look_wait", "phys"]:
		r.erase(k)
	r["damaged"] = false                              # repaired: no longer the map's cracked state
	if not r.has("task") and not r.has("art"):
		_active.erase(r["id"])
	stats["repaired"] = int(stats.get("repaired", 0)) + 1
	stats["live"] -= 1
	building_repaired.emit(r["id"])
	building_health.emit(r["id"], 1.0)


## Per scan for a live building: report health changes; under collapse_at, bring it down.
func _health_check(r: Dictionary) -> void:
	var b: Building = r["building"]
	var h := health(r["id"])
	var was := float(r.get("last_h", 1.0))
	if not b.collapsed and h < collapse_at:
		b.collapse()
		h = health(r["id"])
		building_collapsed.emit(r["id"])
		stats["collapsed"] = int(stats.get("collapsed", 0)) + 1
	if absf(h - was) > 1e-4:
		r["last_h"] = h
		building_health.emit(r["id"], h)
		if h < was:
			building_damaged.emit(r["id"], h)


# --------------------------------------------------------------------------- streaming (worldmap chunks)
## A building's damage, to keep while its chunk is unloaded: {gone: [piece], hp_frac: {piece: 0..1},
## collapsed, repair}; {} if it was never touched.
func damage_of(id: String) -> Dictionary:
	var r: Dictionary = recs.get(id, {})
	if r.is_empty() or r["state"] != "live" or not is_instance_valid(r["building"]):
		return r.get("restore", {}).duplicate(true) if not r.is_empty() else {}
	var b: Building = r["building"]
	var gone: Array = []
	var frac := {}
	for i in b.n:
		if not b.alive[i]:
			gone.append(i)
		elif b.hp[i] < b.hp_max[i] - 1e-3:
			frac[i] = snappedf(b.hp[i] / b.hp_max[i], 0.001)
	if gone.is_empty() and frac.is_empty() and not b.collapsed:
		return {}
	return {"gone": gone, "hp_frac": frac, "collapsed": b.collapsed, "repair": float(r.get("repair", 0.0))}


## Take a building out of the town (its chunk unloads): pieces, debris, rubble and proxy go. Returns
## damage_of(id) to hand back to restore_damage() when it loads again.
func remove_building(id: String) -> Dictionary:
	var r: Dictionary = recs.get(id, {})
	if r.is_empty():
		return {}
	var snap := damage_of(id)
	for k in ["task", "art"]:
		if r.has(k):
			WorkerThreadPool.wait_for_task_completion(r[k])
			r.erase(k)
			if k == "task":
				_tasks -= 1
			else:
				_arts -= 1
	if r["state"] == "live" and is_instance_valid(r["building"]):
		var b: Building = r["building"]
		if host.has_method("forget"):
			host.forget(b)
		host.buildings.erase(b.id)
		b.queue_free()
		stats["live"] -= 1
		var node: Node3D = r["node"]
		if is_instance_valid(node) and node is GeometryInstance3D:
			RenderingServer.instance_set_visible((node as GeometryInstance3D).get_instance(), node.is_visible_in_tree())
	(r["proxy"] as Node).queue_free()
	var k := _cell(r["xf"].origin)
	if grid.has(k):
		grid[k].erase(id)
	_active.erase(id)
	recs.erase(id)
	stats["buildings"] = recs.size()
	return snap


## Put a building (back) into the town: as a proxy over its map node, like setup() does.
func add_building(id: String, row: Dictionary, node: Node3D) -> void:
	if recs.has(id):
		return
	_add(id, row, node, _data_root)
	stats["buildings"] = recs.size()


## Bring a building back live with the damage it had (damage_of), with no debris and no dust: it
## prepares on the workers like any other and goes live as soon as it can (a collapsed one as its
## heap of rubble). Until then its proxy stands in.
func restore_damage(id: String, gone: Array, hp_frac: Dictionary, collapsed: bool, repair: float) -> void:
	var r: Dictionary = recs.get(id, {})
	if r.is_empty() or (gone.is_empty() and hp_frac.is_empty() and not collapsed):
		return
	r["restore"] = {"gone": gone, "hp_frac": hp_frac, "collapsed": collapsed, "repair": repair}
	if r["state"] == "live":
		return                                        # (already live: leave it as it is)
	touch(id)


func is_live(id: String) -> bool:
	return recs.has(id) and recs[id]["state"] == "live"


func building(id: String) -> Building:
	return recs[id]["building"] if recs.has(id) else null


## Quitting (or freeing the town) while a prepare still runs on a worker thread would free this
## node, and the mutex and stats the task writes into, under the task: wait for them first.
func _exit_tree() -> void:
	for id in _active.keys():
		var r: Dictionary = recs[id]
		for k in ["task", "art"]:
			if r.has(k):
				WorkerThreadPool.wait_for_task_completion(r[k])
				r.erase(k)
		if r["state"] == "preparing":
			r["state"] = "ready"
	_tasks = 0
	_arts = 0


## Where the worker reads the map mesh from: {glb, node, M}, or {} (then the pieces keep the plain
## vertex-colour look). Main thread: it reads the node's transform.
func _mesh_src(r: Dictionary) -> Dictionary:
	var node: Node3D = r["node"]
	if not cut_map_mesh or not (node is MeshInstance3D) or not is_instance_valid(node):
		return {}
	var parent := node.get_parent()
	var glb: String = glb_paths.get(r["id"], glb_paths.get(String(parent.name), parent.scene_file_path))
	if glb == "" or not glb.to_lower().ends_with(".glb"):
		return {}
	var xf: Transform3D = r["xf"]
	return {"glb": glb, "node": String(node.name), "M": xf.affine_inverse() * node.global_transform}


## Make a building live right now, preparing on this thread if it has to (tests and set pieces).
func make_live(id: String) -> Building:
	var r: Dictionary = recs[id]
	if r["state"] == "live":
		return r["building"]
	if r.has("task"):
		WorkerThreadPool.wait_for_task_completion(r["task"])
		r.erase("task")
		_tasks -= 1
		r["state"] = "ready"
	if r["state"] != "ready":
		r["src"] = _mesh_src(r)
		r["prep"] = Building.prepare(r["file"], SECTION_M)
		stats["sync_prepares"] += 1
		r["state"] = "ready"
	if r.has("art"):                                 # so it goes live finished, art and all
		WorkerThreadPool.wait_for_task_completion(r["art"])
		r.erase("art")
		_arts -= 1
	elif not r.has("look"):
		var src: Dictionary = r.get("src", {})
		r["look"] = Building.prepare_look(r["prep"], src) if not src.is_empty() else {}
	r.erase("art_P")
	_go_live(r)
	return r["building"]


func _prepare(r: Dictionary) -> void:
	if r["state"] != "proxy" or r.has("task") or r.has("art"):
		return
	_active[r["id"]] = true
	r["state"] = "preparing"
	var file: String = r["file"]
	r["src"] = _mesh_src(r)
	for k in ["look", "phys", "art_P"]:
		r.erase(k)
	_tasks += 1
	r["task"] = WorkerThreadPool.add_task(func():      # high priority: going live waits on this, not on art
		var t0 := Time.get_ticks_usec()
		var P := Building.prepare(file, SECTION_M)
		_mutex.lock()
		r["prep"] = P
		r["art_P"] = P
		r["phys"] = true                              # it can go live from here on
		stats["prepare_ms_max"] = maxf(stats["prepare_ms_max"], (Time.get_ticks_usec() - t0) / 1000.0)
		_mutex.unlock(), true, "prepare " + String(r["id"]))


## The art (MeshCut) for a prepared building, on a low-priority worker task, MAX_ARTS at a time.
func _start_art(r: Dictionary) -> void:
	var P: Dictionary = r["art_P"]
	var src: Dictionary = r["src"]
	_arts += 1
	r["art"] = WorkerThreadPool.add_task(func():
		var t1 := Time.get_ticks_usec()
		var L := Building.prepare_look(P, src)
		_mutex.lock()
		r["look"] = L
		stats["look_ms_max"] = maxf(float(stats.get("look_ms_max", 0.0)), (Time.get_ticks_usec() - t1) / 1000.0)
		_mutex.unlock(), false, "art " + String(r["id"]))


func _go_live(r: Dictionary) -> void:
	var t0 := Time.get_ticks_usec()
	var hp := {}
	if r["damaged"]:                                  # the map says damaged: crack 15 % (as the lot)
		var g := RandomNumberGenerator.new()
		g.seed = hash(String(r["id"])) + 1
		var P: Dictionary = r["prep"]
		for i in int(P["n"]):
			if g.randf() < 0.15:
				hp[str(i)] = g.randf_range(0.5, 0.9)
	_mutex.lock()
	var L = r.get("look", null)                       # the art, if the worker has finished it
	_mutex.unlock()
	var look := {"cover": r["node"]}
	if L != null:
		look["look"] = L
	elif not (r.get("src", {}) as Dictionary).is_empty():
		look["pending"] = true                        # still to cut: attached in _tick when it lands
		r["look_wait"] = true
	var gone: Array = []
	var rs: Dictionary = r.get("restore", {})           # streamed back in with its damage (restore_damage)
	if not rs.is_empty():
		gone = rs.get("gone", [])
		for k in rs.get("hp_frac", {}):
			hp[str(k)] = float(rs["hp_frac"][k])
	var b := Building.new()
	host.stage.add_child(b)
	b.setup_prepared(r["prep"], host, Vector3.ZERO, gone, hp, look)  # (a plain look hides the map mesh itself)
	b.id = r["id"]                                    # the record's id: two copies of one kit stay apart
	b.name = r["id"]
	b.global_transform = r["xf"]
	host.buildings[b.id] = b
	if not rs.is_empty():
		if rs.get("collapsed", false):
			b.restore_collapsed()
		r["repair"] = float(rs.get("repair", 0.0))
		r["last_h"] = health(r["id"])
		r.erase("restore")
	r.erase("look")
	r["proxy"].collision_layer = 0                    # kept (not freed) so a retire can bring it back
	r["proxy"].process_mode = Node.PROCESS_MODE_DISABLED
	r["building"] = b
	r["state"] = "live"
	_active[r["id"]] = true
	r["prep"] = {}
	r["urgent"] = false
	stats["went_live"] += 1
	stats["live"] += 1
	stats["live_peak"] = maxi(stats["live_peak"], stats["live"])
	stats["live_ms_max"] = maxf(stats["live_ms_max"], (Time.get_ticks_usec() - t0) / 1000.0)
	host.event("building_live", {"id": r["id"], "material": r["row"]["material"], "pieces": b.n})
	r["live_at"] = Time.get_ticks_msec()
	for c in r["pending"]:                            # the new colliders are queryable after a physics
		_replay.append([Engine.get_physics_frames(), c])   # step, so the rounds wait one tick
	r["pending"] = []


func _retire(r: Dictionary) -> void:
	var b: Building = r["building"]
	host.buildings.erase(b.id)
	b.queue_free()
	(r["node"] as Node3D).visible = true
	r["proxy"].process_mode = Node.PROCESS_MODE_INHERIT
	r["proxy"].collision_layer = DRules.L_WORLD
	r["building"] = null
	r["state"] = "proxy"
	r.erase("look_wait")
	if not r.has("task") and not r.has("art"):
		_active.erase(r["id"])
	stats["retired"] += 1
	stats["live"] -= 1


func _sound(id: String, pos: Vector3) -> void:
	sound_log.append([snappedf(_t, 0.01), id])
	if sound_log.size() > 200:
		sound_log.pop_front()
	if sound.is_valid():
		sound.call(id, pos)


## Per scan, for each live building: a burst of pieces since the last scan is a section going;
## first time under the collapsed line (integrity 0.6, Ledger's states) is the building coming down.
func _listen(r: Dictionary) -> void:
	var b: Building = r["building"]
	var gone := b.removed_log.size()
	var was: int = r.get("heard", 0)
	r["heard"] = gone
	if gone == was:
		return
	var now := Time.get_ticks_msec()
	var at := b.world_centre(int(b.removed_log[gone - 1][0]))
	if not r.get("collapsed", false) and b.alive_mass() < 0.6 * b.total_mass:
		r["collapsed"] = true
		r["sound_at"] = now
		_sound("building_collapse", b.global_position)
	elif gone - was >= SECTION_PIECES and now - int(r.get("sound_at", -100000)) > SOUND_GAP_MS:
		r["sound_at"] = now
		_sound("wall_collapse", at)


func _untouched(r: Dictionary) -> bool:
	var b: Building = r["building"]
	return b.removed_log.is_empty() and b.solve_due < 0.0 and Time.get_ticks_msec() - int(r.get("live_at", 0)) > MIN_LIVE_MS


# --------------------------------------------------------------------------- per tick
func _physics_process(delta: float) -> void:
	var t0 := Time.get_ticks_usec()
	_tick(delta)
	var us := float(Time.get_ticks_usec() - t0)
	_ticks += 1
	_tick_us += us
	stats["tick_us_avg"] = snappedf(_tick_us / _ticks, 0.1)
	stats["tick_us_max"] = maxf(stats["tick_us_max"], us)
	stats["active"] = _active.size()


func _tick(delta: float) -> void:
	if not _replay.is_empty():
		var now := Engine.get_physics_frames()
		var due := _replay.filter(func(e): return e[0] < now)
		_replay = _replay.filter(func(e): return e[0] >= now)
		for e in due:
			e[1].call()
	# finished worker tasks become "ready"; urgent ones go live this tick, others wait for a hit
	var went := 0
	for id in _active.keys():
		var r: Dictionary = recs[id]
		if r.has("task") and WorkerThreadPool.is_task_completed(r["task"]):
			WorkerThreadPool.wait_for_task_completion(r["task"])
			r.erase("task")
			_tasks -= 1
		if r.has("art") and WorkerThreadPool.is_task_completed(r["art"]):
			WorkerThreadPool.wait_for_task_completion(r["art"])
			r.erase("art")
			r.erase("art_P")
			_arts -= 1
		if r["state"] == "preparing":
			_mutex.lock()
			var ph: bool = r.get("phys", false)
			_mutex.unlock()
			if ph:
				r["state"] = "ready"
				stats["prepared"] += 1
		if r.has("art_P") and not r.has("art") and not r.has("task") and not r.has("look") and _arts < MAX_ARTS:
			if (r.get("src", {}) as Dictionary).is_empty():
				r["look"] = {}
				r.erase("art_P")
			else:
				_start_art(r)
		if r.get("look_wait", false) and not r.has("art") and r.has("look"):   # the art for a building already live
			r.erase("look_wait")
			if r["state"] == "live" and is_instance_valid(r["building"]):
				(r["building"] as Building).attach_look(r.get("look", {}))
				stats["late_looks"] = int(stats.get("late_looks", 0)) + 1
			r.erase("look")
		if r["urgent"] and r["state"] == "ready" and went < 2:
			_go_live(r)
			went += 1
		elif r["urgent"] and r["state"] == "preparing":
			stats["urgent_waits"] += 1
	_scan -= delta
	if _scan > 0.0:
		return
	_scan = SCAN_S
	var pos: Array = anchors.filter(func(a): return is_instance_valid(a)).map(func(a): return (a as Node3D).global_position)
	var want := {}
	for p in pos:
		for id in ids_near(p, PREPARE_M):
			want[id] = true
	for id in want:
		if recs[id]["state"] == "proxy" and _tasks < MAX_TASKS:
			_prepare(recs[id])
	for id in _active.keys():
		var r: Dictionary = recs[id]
		if r["state"] == "live":
			_listen(r)
			_health_check(r)
		if want.has(id) or r["urgent"]:
			continue
		var far := pos.all(func(p): return Vector2(r["xf"].origin.x - p.x, r["xf"].origin.z - p.z).length() > DROP_M)
		if r["state"] == "ready" and far and not r.has("task") and not r.has("art"):
			r["prep"] = {}
			r.erase("look")
			r.erase("art_P")
			r["state"] = "proxy"
			_active.erase(id)
		elif r["state"] == "live" and _untouched(r):
			if pos.all(func(p): return Vector2(r["xf"].origin.x - p.x, r["xf"].origin.z - p.z).length() > RETIRE_M):
				_retire(r)


## A building to drive or walk into, for tests and scripted beats: of one of `materials` (and
## `archetypes`, if given), within r of `near` and further than min_d, still a proxy, with `clear`
## metres of open, walkable ground in front of one long wall: no other building on the approach
## line, nothing steeper than ~24 deg across a 2.4 m wide run-in (`ground` is a Callable x, z ->
## height; the slice's walkers have no step-up), and the ground at
## the wall within 1 m of the building's floor. `reject` (start, face) -> bool drops approaches the
## caller knows are blocked by something else (trees). Returns
## {id, start, face, dir (start -> building), d} or {}.
func find_target(near: Vector3, r: float, materials: Array, clear: float, ground: Callable,
		archetypes: Array = [], min_d := 0.0, exclude: Array = [], reject := Callable()) -> Dictionary:
	var best := {}
	for id in ids_near(near, r):
		var rec: Dictionary = recs[id]
		var row: Dictionary = rec["row"]
		if row["material"] not in materials or (not archetypes.is_empty() and row["archetype"] not in archetypes):
			continue
		if rec["state"] == "live" or id in exclude or row["archetype"] == "garage":
			continue
		var xf: Transform3D = rec["xf"]
		var half := 0.0                                  # the footprint's half depth (local z)
		for p in row["proxy"]:
			half = maxf(half, absf(float(p[2])) + float(p[5]))
		for sgn in [1.0, -1.0]:
			var dir: Vector3 = (xf.basis.z * sgn).normalized()     # footprints are long along local x
			var face: Vector3 = xf.origin + dir * half
			var start: Vector3 = face + dir * clear
			var ok := true
			for s in range(2, int(clear) + 6, 2):
				for other in ids_near(face + dir * s, 3.0):
					if other != id:
						ok = false
			if not ok or absf(float(ground.call(face.x, face.z)) - xf.origin.y) > 1.0:
				continue                                  # the ground at the wall must be the building's floor
			var side: Vector3 = dir.cross(Vector3.UP).normalized()
			for off in [-1.2, 0.0, 1.2]:                  # and the run-in walkable, a machine's width wide:
				var q0: Vector3 = start + side * off       # under ~24 deg every half metre
				var prev := float(ground.call(q0.x, q0.z))
				for s in range(1, int(clear * 2) + 1):
					var p: Vector3 = q0 - dir * (s * 0.5)
					var hgt := float(ground.call(p.x, p.z))
					if absf(hgt - prev) > 0.22:
						ok = false
					prev = hgt
			if not ok or (reject.is_valid() and reject.call(start, face)):
				continue                                  # (the caller's own obstacles, e.g. tree trunks)
			var d := xf.origin.distance_to(near)
			if (best.is_empty() or d < best["d"]) and d > min_d:
				best = {"id": id, "start": start, "face": face, "dir": -dir, "d": d}
	return best


# --------------------------------------------------------------------------- machine bridges
## A walker after move_and_slide: any proxy it slid into goes live (its pieces then take the
## host's contact rule from the next tick on).
func walker_contact(body: CharacterBody3D) -> void:
	for k in body.get_slide_collision_count():
		var other := body.get_slide_collision(k).get_collider()
		if other and other.has_meta("town_proxy"):
			touch(other.get_meta("proxy_id"))


var _struck := {}                  # [body id, building id, piece] -> time of the last blow
var _t := 0.0

## A wheeled machine (VehicleBody3D / RigidBody3D) this tick, before the physics step
## (DESIGN.md §2.8). Returns {blow_kj, pieces, absorbed_kj, proxies} for this tick.
func ram(body: RigidBody3D, mass_t: float, driving: bool, delta: float) -> Dictionary:
	_t += delta
	var out := {"blow_kj": 0.0, "pieces": 0, "absorbed_kj": 0.0, "proxies": 0}
	var v := body.linear_velocity
	var speed := Vector2(v.x, v.z).length()
	if speed < 0.2 and not driving:
		return out
	var space := body.get_world_3d().direct_space_state
	var q := PhysicsShapeQueryParameters3D.new()
	q.collision_mask = DRules.L_WORLD
	q.exclude = [body.get_rid()]
	var hits := {}                                   # [Building, piece] -> true
	for cs in body.get_children():
		if not (cs is CollisionShape3D) or cs.disabled or cs.shape == null:
			continue
		q.shape = cs.shape
		q.transform = cs.global_transform.translated(v * DRules.RAM_LOOKAHEAD_S)
		for r in space.intersect_shape(q, 16):        # what it will reach soon: make it live
			if r["collider"].has_meta("town_proxy"):
				touch(r["collider"].get_meta("proxy_id"))
				out["proxies"] += 1
		q.transform = cs.global_transform.translated(v * delta * 1.5)
		for r in space.intersect_shape(q, 32):        # what it touches this tick
			var c: Object = r["collider"]
			if c.has_meta("building"):
				var b: Building = c.get_meta("building")
				var i := b.piece_of_shape(c, r["shape"])
				if i >= 0 and b.alive[i]:
					hits[[b, i]] = true
	if hits.is_empty():
		return out
	var fresh: Array = []
	var vn := 0.0
	for k in hits:
		var key := "%d:%s:%d" % [body.get_instance_id(), (k[0] as Building).id, k[1]]
		var to: Vector3 = (k[0] as Building).world_centre(k[1]) - body.global_position
		to.y = 0.0
		vn = maxf(vn, v.dot(to.normalized()))
		if _t - float(_struck.get(key, -100.0)) > DRules.RAM_RESTRIKE_S:
			_struck[key] = _t
			fresh.append(k)
	var used := 0.0
	var push := v.normalized() * maxf(speed, 1.0) * 1.5 + Vector3(0, 1.0, 0)
	if vn >= DRules.RAM_MIN_SPEED and not fresh.is_empty():
		# The blow goes through the weakest pieces first: each one it can break costs its hp; what
		# is left when the next piece is too strong is spread over the rest as damage, and the
		# vehicle stops against them (the solver does that; only broken pieces cost it speed).
		var blow := 0.5 * mass_t * vn * vn * DRules.RAM_IMPACT_K
		out["blow_kj"] = blow
		fresh.sort_custom(func(x, y): return (x[0] as Building).hp[x[1]] < (y[0] as Building).hp[y[1]])
		var left := blow
		var k := 0
		while k < fresh.size() and left >= (fresh[k][0] as Building).hp[fresh[k][1]]:
			var b: Building = fresh[k][0]
			var hp: float = b.hp[fresh[k][1]]
			left -= hp
			used += hp
			out["pieces"] += int(b.damage(fresh[k][1], hp + 0.01, "ram", push))
			k += 1
		if k < fresh.size() and left > 0.0:
			var share := left / (fresh.size() - k)
			for j in range(k, fresh.size()):
				(fresh[j][0] as Building).damage(fresh[j][1], share, "ram", push)
	if driving:
		var kj := mass_t * maxf(speed, 0.5) * DRules.RAM_PUSH_KJ_PER_T_MS * delta / hits.size()
		for k in hits:
			var b: Building = k[0]
			if b.alive[k[1]]:
				var before: float = b.hp[k[1]]
				if b.damage(k[1], kj, "ram", push):
					out["pieces"] += 1
					used += before
	out["absorbed_kj"] = used
	if used > 0.0 and speed > 0.1:                   # the energy spent comes off the vehicle's speed
		var v2 := maxf(0.0, speed * speed - 2.0 * used / mass_t)
		var f := sqrt(v2) / speed
		body.linear_velocity = Vector3(v.x * f, v.y, v.z * f)
	if out["pieces"] > 0:
		var metal := false
		for k in hits:
			if (k[0] as Building).mat_of[k[1]] in ["cladding", "steel", "roof_sheet"]:
				metal = true
		_sound("metal_impact_heavy" if metal else "wall_collapse", body.global_position + v.normalized() * 3.0)
	if out["pieces"] > 0 or out["blow_kj"] > 0.0:
		host.event("ram", {"who": String(body.name), "blow_kj": snappedf(out["blow_kj"], 0.1),
				"pieces": out["pieces"], "absorbed_kj": snappedf(used, 0.1), "v_in": snappedf(vn, 0.01)})
	return out


func summary() -> Dictionary:
	var s := stats.duplicate()
	var by := {}
	for id in recs:
		by[recs[id]["state"]] = int(by.get(recs[id]["state"], 0)) + 1
	s["states"] = by
	return s
