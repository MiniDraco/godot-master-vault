class_name SfxBank
extends Node
## Plays the built SFX set (audio/godot/sfx) from its manifest.json, and owns the mix.
##
##   var sfx := SfxBank.new(); add_child(sfx)            # loads res://sfx/manifest.json
##   sfx.play("autocannon_shot", muzzle.global_position)  # near/far picked by listener distance
##   sfx.play_footfall("mid", "concrete", impact, foot_pos)
##   var p := sfx.start_loop("drill_run_loop", tool_pos); ...; sfx.stop_loop(p)
##   var amb := sfx.start_loop_2d("amb_wind_loop", -6.0)  # non-positional bed
##
## One-shots go through an AudioStreamRandomizer (no immediate repeats, pitch
## and volume jitter from the spec). Loops use the stream's own loop and
## loop_offset (also written into each .ogg.import).
##
## Mix (audio/README.md, "Mixing"):
## - Buses: setup_buses() builds the tree in BUSES. Everything except UI and Music sits
##   under SFX, so the settings SFX slider covers all of it. Weapons and Impacts sit under
##   Combat, the ducking key.
## - Ducking: a sidechain compressor keyed on Combat on Ambience, Footfalls, Vehicles,
##   Infantry and World, so gunfire pushes the beds and steps down. A hard limiter on Master.
## - Priority: at most max_voices one-shots at once and max_voices per sound (manifest);
##   when full, a new sound steals the oldest lower-priority one or is dropped.
##   Priority comes from the manifest, else the bus (BUS_PRIORITY). Loops are never stolen.
## - Distance: inverse-distance with the sound's unit_size, an air-absorption high-shelf,
##   and a cull past max_distance (the sound would be silent anyway).
## - Occlusion: when occlusion_mask is set (the hosts' terrain and building layers), a ray
##   from the listener to the source; if blocked, the sound is muffled (OCCLUDED_*).
##   One-shots test once at start, loops every OCCLUSION_RECHECK_S.

const KIND_TO_MASS := {"suit": "suit", "loader": "suit", "small": "small", "mid": "mid", "giant": "mid"}
## Until a giant set exists, giants reuse mid footfalls pitched down.
const KIND_PITCH := {"loader": 0.92, "giant": 0.72}

## [bus, sends to]. Order matters: parents first.
const BUSES := [
	["SFX", "Master"], ["UI", "Master"], ["Music", "Master"],
	["Ambience", "SFX"], ["Combat", "SFX"], ["Weapons", "Combat"], ["Impacts", "Combat"],
	["Mechs", "SFX"], ["Footfalls", "Mechs"], ["Vehicles", "SFX"], ["Infantry", "SFX"],
	["World", "SFX"], ["GarageVerb", "SFX"],
]
## Buses ducked by Combat: [threshold dB, ratio, release ms].
const DUCKED := {
	"Ambience": [-34.0, 8.0, 900.0],
	"Footfalls": [-30.0, 2.5, 350.0],
	"Vehicles": [-30.0, 3.0, 450.0],
	"Infantry": [-30.0, 2.5, 350.0],
	"World": [-30.0, 2.5, 450.0],
}
const BUS_PRIORITY := {"UI": 10, "Weapons": 8, "Impacts": 7, "Mechs": 6, "Footfalls": 5,
	"Vehicles": 5, "Infantry": 4, "World": 4, "SFX": 4, "Ambience": 2}
const OCCLUDED_CUTOFF_HZ := 700.0
const OCCLUDED_FILTER_DB := -36.0
const OCCLUDED_DB := -7.0
const OCCLUSION_RECHECK_S := 0.3

@export var manifest_path := "res://sfx/manifest.json"
@export var max_voices := 48
## Physics layers that block sound (terrain, buildings). 0 = no occlusion.
@export_flags_3d_physics var occlusion_mask := 0
## Bodies the occlusion ray ignores (the listener's own machine). The host keeps it current.
var occlusion_exclude: Array[RID] = []
## (pos, fallback) -> surface. play_footfall asks it when the caller passes the default "dirt".
var surface_resolver: Callable
var sounds := {}            # id -> manifest entry
var stats := {"culled": 0, "stolen": 0, "dropped": 0, "occluded": 0}
var _random := {}           # id -> AudioStreamRandomizer (one-shots)
var _streams := {}          # id -> Array[AudioStreamOggVorbis]
var _base := ""
var _voices: Array = []     # one-shots: [player, priority, id]
var _loops: Array = []      # positional loops, rechecked for occlusion
var _recheck := 0.0


func _init(path := "") -> void:
	if path != "":
		manifest_path = path


func _ready() -> void:
	setup_buses()
	if sounds.is_empty():
		load_manifest()


func load_manifest(path := "") -> bool:
	if path != "":
		manifest_path = path
	var f := FileAccess.open(manifest_path, FileAccess.READ)
	if f == null:
		push_error("SfxBank: cannot open %s" % manifest_path)
		return false
	setup_buses()
	var man: Dictionary = JSON.parse_string(f.get_as_text())
	_base = manifest_path.get_base_dir()
	sounds = man["sounds"]
	for id in sounds:
		var s: Dictionary = sounds[id]
		var arr: Array = []
		for i in s["files"].size():
			var st := load(_base.path_join(s["files"][i])) as AudioStreamOggVorbis
			if st == null:
				push_error("SfxBank: missing %s" % s["files"][i])
				continue
			st.loop = s["loop"]
			if s["loop"]:
				st.loop_offset = float(s["stats"][i].get("loop_offset", 0.0))
			arr.append(st)
		_streams[id] = arr
		if not s["loop"]:
			var r := AudioStreamRandomizer.new()
			r.playback_mode = AudioStreamRandomizer.PLAYBACK_RANDOM_NO_REPEATS if arr.size() > 2 else AudioStreamRandomizer.PLAYBACK_RANDOM
			r.random_pitch = 1.0 + float(s.get("pitch_jitter", 0.04))
			r.random_volume_offset_db = float(s.get("volume_jitter_db", 1.5))
			for st in arr:
				r.add_stream(-1, st)
			_random[id] = r
		_ensure_bus(s.get("bus", "SFX"))
	return true


func has(id: String) -> bool:
	return sounds.has(id)


## Positional one-shot. Returns the player (freed when it finishes), or null when the
## sound is unknown, past its max_distance, or lost the voice budget.
func play(id: String, pos: Vector3, volume_db := 0.0, pitch := 1.0, parent: Node = null) -> AudioStreamPlayer3D:
	id = _near_or_far(id, pos)
	if not _random.has(id):
		push_warning("SfxBank: no one-shot '%s'" % id)
		return null
	var s: Dictionary = sounds[id]
	var md := float(s.get("max_distance", 0.0))
	var lp = listener_pos()
	if md > 0.0 and lp != null and (lp as Vector3).distance_to(pos) > md:
		stats["culled"] += 1
		return null
	var pri := priority_of(id)
	if not _admit(id, pri):
		stats["dropped"] += 1
		return null
	var p := _player3d(id, parent)
	p.stream = _random[id]
	p.volume_db = volume_db
	p.pitch_scale = pitch
	p.global_position = pos
	p.finished.connect(p.queue_free)
	_set_occluded(p, _occluded(pos, parent))
	_voices.append([p, pri, id])
	p.play()
	return p


## Non-positional (cockpit, UI, the pilot's own suit).
func play_2d(id: String, volume_db := 0.0, pitch := 1.0) -> AudioStreamPlayer:
	if not _random.has(id):
		return null
	var pri := priority_of(id)
	if not _admit(id, pri):
		stats["dropped"] += 1
		return null
	var p := AudioStreamPlayer.new()
	p.stream = _random[id]
	p.bus = sounds[id].get("bus", "SFX")
	p.volume_db = volume_db
	p.pitch_scale = pitch
	if p.bus == "UI":                          # menus click while the game is paused
		p.process_mode = Node.PROCESS_MODE_ALWAYS
	add_child(p)
	p.finished.connect(p.queue_free)
	_voices.append([p, pri, id])
	p.play()
	return p


## Footfall for an immersion/ ImmWeight kind (suit, loader, small, mid, giant)
## on a surface (dirt, rock, concrete, metal). impact ~0.2..1.25 as immersion's
## footfall signal gives it.
func play_footfall(kind: String, surface: String, impact: float, pos: Vector3, parent: Node = null) -> AudioStreamPlayer3D:
	var mass: String = KIND_TO_MASS.get(kind, "mid")
	if surface == "dirt" and surface_resolver.is_valid():
		surface = surface_resolver.call(pos, "dirt")
	var id := "foot_%s_%s" % [mass, surface]
	if not has(id):
		id = "foot_%s_dirt" % mass
	var vol := linear_to_db(clampf(impact, 0.2, 1.25))
	return play(id, pos, vol, KIND_PITCH.get(kind, 1.0), parent)


## Looping sound (tool running, engine, fire). Stop with stop_loop(). With a parent the
## player follows it (pos is then the start position).
func start_loop(id: String, pos: Vector3, volume_db := 0.0, parent: Node = null) -> AudioStreamPlayer3D:
	var arr: Array = _streams.get(id, [])
	if arr.is_empty() or not sounds[id]["loop"]:
		push_warning("SfxBank: no loop '%s'" % id)
		return null
	var p := _player3d(id, parent)
	p.stream = arr[randi() % arr.size()]
	p.volume_db = volume_db
	p.global_position = pos
	p.set_meta("sfx_base_db", volume_db)
	p.set_meta("sfx_parent", parent)
	_set_occluded(p, _occluded(pos, parent))
	_loops.append(p)
	p.play(randf() * maxf(0.0, (p.stream as AudioStreamOggVorbis).get_length() - 0.1) if sounds[id].get("random_start", false) else 0.0)
	return p


## Non-positional loop (ambience beds, cockpit hum).
func start_loop_2d(id: String, volume_db := 0.0) -> AudioStreamPlayer:
	var arr: Array = _streams.get(id, [])
	if arr.is_empty() or not sounds[id]["loop"]:
		push_warning("SfxBank: no loop '%s'" % id)
		return null
	var p := AudioStreamPlayer.new()
	p.stream = arr[randi() % arr.size()]
	p.bus = sounds[id].get("bus", "SFX")
	p.volume_db = volume_db
	add_child(p)
	p.play(randf() * maxf(0.0, (p.stream as AudioStreamOggVorbis).get_length() - 0.1))
	return p


## Change a running loop's level (engine load, rain strength). Keeps occlusion applied.
func set_loop_db(p: Node, volume_db: float) -> void:
	if not is_instance_valid(p):
		return
	p.set_meta("sfx_base_db", volume_db)
	p.volume_db = volume_db + (OCCLUDED_DB if p.get_meta("sfx_occluded", false) else 0.0)


func stop_loop(p: Node, fade_s := 0.12) -> void:
	if not is_instance_valid(p) or p.is_queued_for_deletion():
		return
	_loops.erase(p)
	var tw := p.create_tween()
	tw.tween_property(p, "volume_db", -60.0, fade_s)
	tw.tween_callback(p.queue_free)


func priority_of(id: String) -> int:
	var s: Dictionary = sounds.get(id, {})
	if s.has("priority"):
		return int(s["priority"])
	return int(BUS_PRIORITY.get(s.get("bus", "SFX"), 4))


## The listener: the current 3D camera (or an AudioListener3D on it), else null.
func listener_pos() -> Variant:
	if not is_inside_tree():
		return null
	var cam := get_viewport().get_camera_3d()
	return cam.global_position if cam else null


func _process(delta: float) -> void:
	_recheck -= delta
	if _recheck > 0.0 or occlusion_mask == 0 or _loops.is_empty():
		return
	_recheck = OCCLUSION_RECHECK_S
	for p in _loops.duplicate():
		if not is_instance_valid(p):
			_loops.erase(p)
			continue
		var occ := _occluded(p.global_position, p.get_meta("sfx_parent") if p.has_meta("sfx_parent") else null)
		if occ != p.get_meta("sfx_occluded", false):
			_set_occluded(p, occ)


## Voice budget. True when a slot is free (stealing a lower-priority one-shot if needed).
func _admit(id: String, pri: int) -> bool:
	var live: Array = []
	var same: Array = []
	for v in _voices:
		if is_instance_valid(v[0]) and not v[0].is_queued_for_deletion() and v[0].playing:
			live.append(v)
			if v[2] == id:
				same.append(v)
	_voices = live
	var cap := int(sounds.get(id, {}).get("max_voices", 6))
	if same.size() >= cap:                     # this sound is everywhere: restart its oldest
		_steal(same[0])
		return true
	if _voices.size() < max_voices:
		return true
	var victim = null
	for v in _voices:                          # oldest first, so the first lowest wins
		if v[1] < pri and (victim == null or v[1] < victim[1]):
			victim = v
	if victim == null:
		return false
	_steal(victim)
	return true


func _steal(v: Array) -> void:
	_voices.erase(v)
	stats["stolen"] += 1
	var p: Node = v[0]
	var tw := p.create_tween()
	tw.tween_property(p, "volume_db", -60.0, 0.05)
	tw.tween_callback(p.queue_free)


func _occluded(pos: Vector3, parent: Node) -> bool:
	if occlusion_mask == 0 or not is_inside_tree():
		return false
	var lp = listener_pos()
	if lp == null or (lp as Vector3).distance_to(pos) < 2.0:
		return false
	var q := PhysicsRayQueryParameters3D.create(lp, pos, occlusion_mask)
	var ex: Array[RID] = occlusion_exclude.duplicate()
	if parent is CollisionObject3D:
		ex.append((parent as CollisionObject3D).get_rid())
	q.exclude = ex
	var hit := get_viewport().world_3d.direct_space_state.intersect_ray(q)
	# a hit right at the source is the surface it sits on, not a wall in between
	return not hit.is_empty() and (hit["position"] as Vector3).distance_to(pos) > 1.5


func _set_occluded(p: AudioStreamPlayer3D, occ: bool) -> void:
	var was: bool = p.get_meta("sfx_occluded", false)
	p.set_meta("sfx_occluded", occ)
	p.attenuation_filter_cutoff_hz = OCCLUDED_CUTOFF_HZ if occ else 5000.0
	p.attenuation_filter_db = OCCLUDED_FILTER_DB if occ else -18.0
	if occ != was:
		p.volume_db += OCCLUDED_DB if occ else -OCCLUDED_DB
	if occ:
		stats["occluded"] += 1


func _player3d(id: String, parent: Node) -> AudioStreamPlayer3D:
	var s: Dictionary = sounds[id]
	var p := AudioStreamPlayer3D.new()
	p.bus = s.get("bus", "SFX")
	p.unit_size = float(s.get("unit_size", 10.0))
	p.max_distance = float(s.get("max_distance", 0.0))
	p.attenuation_model = AudioStreamPlayer3D.ATTENUATION_INVERSE_DISTANCE
	p.attenuation_filter_cutoff_hz = 5000.0   # air absorption on distance
	p.attenuation_filter_db = -18.0
	p.max_polyphony = 4
	(parent if parent else self).add_child(p)
	return p


func _near_or_far(id: String, pos: Vector3) -> String:
	var s: Dictionary = sounds.get(id, {})
	var far = s.get("far")
	if far == null or not has(far):
		return id
	var lp = listener_pos()
	if lp != null and (lp as Vector3).distance_to(pos) >= float(s.get("far_from_m", 250.0)):
		return far
	return id


## Builds (or repairs) the bus tree, the Combat-keyed ducking and the Master limiter.
## Idempotent: safe to call from every bank and from the settings UI.
static func setup_buses() -> void:
	for b in BUSES:
		_ensure_bus(b[0], b[1])
	for bn in DUCKED:
		var i := AudioServer.get_bus_index(bn)
		if _find_effect(i, "AudioEffectCompressor") >= 0:
			continue
		var c := AudioEffectCompressor.new()
		c.threshold = DUCKED[bn][0]
		c.ratio = DUCKED[bn][1]
		c.attack_us = 2000.0
		c.release_ms = DUCKED[bn][2]
		c.gain = 0.0
		c.sidechain = &"Combat"
		AudioServer.add_bus_effect(i, c)
	var gv := AudioServer.get_bus_index("GarageVerb")
	if _find_effect(gv, "AudioEffectReverb") < 0:
		var r := AudioEffectReverb.new()       # hangar: big, fairly bright, wet only
		r.room_size = 0.75
		r.damping = 0.35
		r.spread = 0.8
		r.hipass = 0.15
		r.dry = 0.0
		r.wet = 0.5
		r.predelay_msec = 35.0
		AudioServer.add_bus_effect(gv, r)
	var m := AudioServer.get_bus_index("Master")
	if _find_effect(m, "AudioEffectHardLimiter") < 0:
		var lim := AudioEffectHardLimiter.new()
		lim.ceiling_db = -0.5
		AudioServer.add_bus_effect(m, lim)


static func _find_effect(bus: int, cls: String) -> int:
	for e in AudioServer.get_bus_effect_count(bus):
		if AudioServer.get_bus_effect(bus, e).get_class() == cls:
			return e
	return -1


static func _ensure_bus(bus_name: String, send := "") -> void:
	if send == "":
		for b in BUSES:
			if b[0] == bus_name:
				send = b[1]
		if send == "":
			send = "SFX" if bus_name != "SFX" else "Master"
	var i := AudioServer.get_bus_index(bus_name)
	if i == -1:
		AudioServer.add_bus()
		i = AudioServer.bus_count - 1
		AudioServer.set_bus_name(i, bus_name)
	AudioServer.set_bus_send(i, send)
