class_name ImmWeight
extends RefCounted
## Weight for one legged machine (controls/ Walker: suit, loader, mechs).
##
## Everything is driven by the machine's own gait phase (walker.gd gait()), so the dip, the
## sway, the arms and the thump can never drift from the legs. A footfall is the moment the
## phase flips foot; a machine that later gets real foot plants (IK, contact) can call
## `plant()` or emit `foot_planted` for the sound and the cockpit's impact needle.
##
## The motion is continuous (bob.gd ImmGait): a smooth dip per step, lowest just after the
## plant, and a sway over the planted foot per two steps. Their size follows a smoothed stride
## envelope (speed / top), so a slow walk is a gentle sway, full throttle a heavy, long stride,
## and stopping eases to rest. Earlier versions kicked springs on each footfall, which dropped
## the view off a cliff every step (camera jerk ~10^4 m/s^3); nothing here is an impulse now.
##
## What it moves (all additive on top of the machine's own pose, reset by the
## machine's pose next tick, so nothing in controls/ changes):
## - the chassis (`model` node): vertical dip and lateral sway (gait), a pitch spring (nod
##   with the dip, squat on accel, dive on braking) and a roll spring (sway, bank in turns);
## - the arms: shoulder and elbow springs pulled down with each step and dragged by the
##   chassis's vertical acceleration (they hang, so they swing a little after the dip);
## - the pilot's head (returned to the camera): springs on the cockpit's vertical, fore-aft
##   and yaw acceleration, so the view lags the cockpit.
## Inertia (mechs): speed and torso twist are jerk-limited through
## the mech's own rate table (its P dictionary), so starts and stops ease in
## and out instead of ending in a linear-ramp snap. A machine that carries its own weight
## tunables (controls/ heft.json, the machine's `heft`) does its inertia itself, and then also
## sets the body response here: pitch on accel / braking, the lean into turns, how much it
## overshoots when it settles, the arms' lag, and the footfall kick (a nod and a short shudder
## of the head, a drop of the chassis), all scaled by stride.

signal footfall(side: int, impact: float)

## Per kind. mass_t sets the dip (0.05 m x (m / 8 t)^0.25 at full stride) and
## the pitch/roll; *_hz / *_z are spring frequency and damping; *_ramp_s is
## the time to full acceleration (jerk limit). `light` scales suit and loader.
const KINDS := {
	"suit": {"mass_t": 0.38, "light": 0.7, "body_hz": 3.6, "body_z": 0.5, "arm_deg": 1.2, "arm_hz": 3.2, "arm_z": 0.35,
		"head_hz": 3.0, "head_z": 0.7, "yaw_k": 0.0015, "acc_ramp_s": 0.0, "twist_ramp_s": 0.0, "pivot": 0.55},
	"loader": {"mass_t": 1.31, "light": 0.7, "body_hz": 3.0, "body_z": 0.55, "arm_deg": 0.8, "arm_hz": 2.6, "arm_z": 0.4,
		"head_hz": 2.6, "head_z": 0.65, "yaw_k": 0.002, "acc_ramp_s": 0.0, "twist_ramp_s": 0.0, "pivot": 0.5},
	"small": {"mass_t": 8.0, "light": 1.0, "body_hz": 2.4, "body_z": 0.5, "arm_deg": 2.2, "arm_hz": 2.2, "arm_z": 0.28,
		"head_hz": 2.2, "head_z": 0.55, "yaw_k": 0.0025, "acc_ramp_s": 0.35, "twist_ramp_s": 0.25, "pivot": 0.55},
	"mid": {"mass_t": 70.0, "light": 1.0, "body_hz": 1.6, "body_z": 0.55, "arm_deg": 3.0, "arm_hz": 1.5, "arm_z": 0.3,
		"head_hz": 1.6, "head_z": 0.55, "yaw_k": 0.004, "acc_ramp_s": 0.6, "twist_ramp_s": 0.45, "pivot": 0.55},
	"giant": {"mass_t": 800.0, "light": 1.0, "body_hz": 1.0, "body_z": 0.6, "arm_deg": 3.5, "arm_hz": 1.0, "arm_z": 0.3,
		"head_hz": 1.1, "head_z": 0.55, "yaw_k": 0.006, "acc_ramp_s": 1.0, "twist_ramp_s": 0.8, "pivot": 0.55},
}

## Gait shape per kind: `dip_k` x dip_m = vertical peak-to-peak at full stride, `lat_k` x dip_m
## = lateral peak-to-peak, `sharp` = how hard the plant is at full stride (ImmGait.dip),
## `env_s` = how quickly the stride envelope follows speed (heavier = slower to build and settle).
const GAIT := {
	"suit": {"dip_k": 1.6, "lat_k": 0.9, "sharp": 1.2, "env_s": 0.25},
	"loader": {"dip_k": 1.5, "lat_k": 0.7, "sharp": 1.3, "env_s": 0.35},
	"small": {"dip_k": 1.5, "lat_k": 0.5, "sharp": 1.3, "env_s": 0.35},
	"mid": {"dip_k": 1.5, "lat_k": 0.4, "sharp": 1.5, "env_s": 0.5},
	"giant": {"dip_k": 1.4, "lat_k": 0.3, "sharp": 1.7, "env_s": 0.7},
}

var m: Node                     # the Walker
var kind := ""
var prof: Dictionary
var dip_m := 0.0                # peak chassis dip at full stride
var pitch_deg := 0.0            # nod per plant at full stride
var roll_deg := 0.0             # sway per plant at full stride
var body_y: ImmSpring
var body_pitch: ImmSpring
var body_roll: ImmSpring
var arm := {}                   # side -> ImmSpring (shoulder pitch, deg, + = down)
var elbow := {}
var arm_yaw: ImmSpring
var head_y: ImmSpring
var head_z: ImmSpring
var head_yaw: ImmSpring
var head_pitch: ImmSpring
var model_rest := Transform3D()
var pivot_y := 1.0
var footfalls := 0
var last_impact := 0.0
var max_dip := 0.0
var inertia := true
var active := false
var t := 0.0
var record := false
var trace: Array = []
var _sign := 0
var _phase := 0.0
var _speed := 0.0
var _accel := 0.0
var _vyaw := 0.0
var _yaw_rate := 0.0
var _yaw_acc := 0.0
var _P0 = null                  # the mech's own rate table (restored on exit)
var _twist := 0.0
var _ext_plants: Array = []      # [side, strength] from plant()
var _plant_this_tick := 0
var gait: Dictionary
var body_x: ImmSpring            # lateral sway (m), tracks the gait target
var env: ImmGait.Ease            # stride envelope 0..1.3
var _sharp: ImmGait.Ease
var gait_env := 0.0
var ground := ImmGait.Ground.new()
var ground_off := 0.0            # smoothed ground height - the body's (m), in the chassis and the view
var heft := {}                   # the machine's weight tunables (empty = the defaults above)
var hb := {}                     # heft "body"
var _kick_t := 9.0               # s since the last footfall kick
var _kick_e := 0.0
var _head_yaw0 := 0.0            # legs' heading last tick (roll in turns)
var _leg_rate := 0.0
var kick_pitch := 0.0            # this tick's kick on the head (deg), for the camera and stats
var kick_roll := 0.0
# secondary motion of a mech's arms and torso (heft "arms"; empty = none). All visual: the mech solves
# and fires from its own pose before this runs, and re-poses every joint from rest next tick.
var ah := {}
var recoil := {}                 # side -> [hand, elbow, shoulder] springs (deg, + = barrel down)
var arm_roll := {}               # side -> spring (deg): the shoulders' sideways swing
var torso_yaw_s: ImmSpring       # yaw / pitch added to the torso (deg): counter-twist, recoil, idle
var torso_pitch_s: ImmSpring
var _leg_acc := 0.0
var _idle_w := 0.0               # 0 moving .. 1 standing (micro-motion fade)
var _seed := 0.0


static func kind_of(machine: Node) -> String:
	var f := String(machine.get_script().resource_path.get_file()) if machine.get_script() else ""
	match f:
		"mech.gd": return str(machine.get("cls"))
		"suit.gd": return "suit"
		"loader.gd": return "loader"
	return ""


func _init(machine: Node, k: String) -> void:
	m = machine
	kind = k
	prof = KINDS[k]
	var mass: float = prof["mass_t"]
	dip_m = 0.05 * pow(mass / 8.0, 0.25) * prof["light"]
	pitch_deg = 0.75 * pow(mass / 8.0, 0.12) * prof["light"]
	roll_deg = 0.7 * pow(mass / 8.0, 0.08) * prof["light"]
	gait = GAIT[k]
	var hf = m.get("heft")
	heft = hf if hf is Dictionary else {}
	hb = heft.get("body", {})
	ah = heft.get("arms", {})
	# the chassis tracks the gait target through a stiff, well-damped spring: it rounds the
	# corners off and lags a little (the settle), and gives the arms and head an acceleration
	body_y = ImmSpring.new(prof["body_hz"] * 2.5, 0.75)
	body_x = ImmSpring.new(prof["body_hz"] * 1.5, 0.75)
	env = ImmGait.Ease.new(gait["env_s"])
	_sharp = ImmGait.Ease.new(gait["env_s"])
	body_pitch = ImmSpring.new(prof["body_hz"] * 0.8, float(hb.get("settle_z", prof["body_z"] + 0.1)))
	body_roll = ImmSpring.new(prof["body_hz"] * 0.6, float(hb.get("settle_z", prof["body_z"] + 0.1)) + 0.1)
	for s in ["L", "R"]:
		arm[s] = ImmSpring.new(prof["arm_hz"], prof["arm_z"])
		elbow[s] = ImmSpring.new(prof["arm_hz"] * 0.8, prof["arm_z"] * 0.8)
	arm_yaw = ImmSpring.new(prof["arm_hz"] * 0.7, 0.45)
	if not ah.is_empty():
		# heavier, looser arms: they lag the turns and stops and swing past where they settle
		var hz := float(ah.get("lag_hz", prof["arm_hz"]))
		var z := float(ah.get("lag_z", prof["arm_z"]))
		var rhz := float(ah.get("recoil_hz", 7.0))
		for s in ["L", "R"]:
			arm[s] = ImmSpring.new(hz, z)
			elbow[s] = ImmSpring.new(hz * 0.8, z * 0.9)
			arm_roll[s] = ImmSpring.new(hz * 0.85, z)
			recoil[s] = [ImmSpring.new(rhz, 0.3), ImmSpring.new(rhz * 0.55, 0.35), ImmSpring.new(rhz * 0.32, 0.4)]
		arm_yaw = ImmSpring.new(hz * 0.7, z + 0.1)
		torso_yaw_s = ImmSpring.new(float(ah.get("torso_hz", 2.0)), 0.45)
		torso_pitch_s = ImmSpring.new(float(ah.get("torso_hz", 2.0)), 0.45)
		_seed = float(m.get_instance_id() % 997) * 0.37
	head_y = ImmSpring.new(prof["head_hz"], prof["head_z"])
	head_z = ImmSpring.new(prof["head_hz"] * 0.8, prof["head_z"])
	head_yaw = ImmSpring.new(prof["head_hz"] * 0.9, 0.6)
	head_pitch = ImmSpring.new(prof["head_hz"], prof["head_z"])
	model_rest = m.model.transform
	pivot_y = m.size.y * prof["pivot"]
	_phase = m.gait_phase
	_sign = 1 if sin(_phase) >= 0 else -1
	_vyaw = view_yaw()
	_head_yaw0 = float(m.heading)
	_speed = speed()
	if m.has_signal("foot_planted"):
		m.foot_planted.connect(plant)


## External foot plant (side -1/+1, strength 0..1). Replaces the gait-phase
## detector from the first call on.
func plant(side: int, strength := 1.0) -> void:
	_ext_plants.append([side, strength])


# ---- machine adapters (read-only on controls/) -----------------------------
func speed() -> float:
	if m.has_method("drive_speed"):
		return m.drive_speed()                                       # without the stride surge
	if kind in ["small", "mid", "giant"]:
		return m.speed
	return Vector2(m.velocity.x, m.velocity.z).length() * signf(m.velocity.dot(m.fwd()) + 0.001)


func top() -> float:
	match kind:
		"suit": return m.walk_speed
		"loader": return 1.16
	return float(_P0["top"] if _P0 != null else m.P["top"])


func view_yaw() -> float:
	match kind:
		"suit": return m.yaw
		"loader": return m.heading + m._yaw_off
	return m.heading + deg_to_rad(m.torso_yaw)


## The walker's own "amt > 0.2" gate on footfalls, per machine.
func _stride_amt(v: float) -> float:
	match kind:
		"suit": return absf(v) / m.walk_speed
		"loader": return absf(v)
	return absf(v) / 2.0


# ---- per tick -------------------------------------------------------------
## Called after the machine's tick. `drive` false = just let everything settle to rest.
func update(dt: float, drive: bool) -> void:
	t += dt
	_plant_this_tick = 0
	var v := speed()
	var accel := (v - _speed) / maxf(dt, 1e-4)
	_accel = lerpf(_accel, accel, clampf(dt * 12.0, 0, 1))        # light smoothing for the pitch drive
	_speed = v
	var hdg: float = m.heading
	_leg_rate = lerpf(_leg_rate, wrapf(hdg - _head_yaw0, -PI, PI) / maxf(dt, 1e-4), clampf(dt * 15.0, 0, 1))
	_head_yaw0 = hdg
	var vy := view_yaw()
	var rate := wrapf(vy - _vyaw, -PI, PI) / maxf(dt, 1e-4)
	_vyaw = vy
	var yaw_acc := (rate - _yaw_rate) / maxf(dt, 1e-4)
	_yaw_rate = rate
	_yaw_acc = lerpf(_yaw_acc, yaw_acc, clampf(dt * 15.0, 0, 1))
	var sf := clampf(absf(v) / maxf(top(), 0.1), 0.0, 1.3)          # stride fraction
	# footfalls (sound, cockpit needle, stats): the gait phase flipping foot, gated like walker.gait()
	var plants: Array = []
	if m.has_signal("foot_planted") or not _ext_plants.is_empty():
		plants = _ext_plants.duplicate()
		_ext_plants.clear()
	else:
		var sgn := 1 if sin(m.gait_phase) >= 0 else -1
		if sgn != _sign and m.gait_phase != _phase and _stride_amt(v) > 0.2:
			plants.append([sgn, 1.0])
		_sign = sgn
	_phase = m.gait_phase
	if not drive:
		plants.clear()
	for p in plants:
		_footfall(p[0], p[1], sf)
	# the gait: a smooth function of the phase, sized by the eased stride envelope
	ground_off = ground.step(m.global_position.y, dt) if active else 0.0
	if not active:
		ground.reset()
	var e := env.step(sf if drive else 0.0, dt)
	gait_env = e
	var amp := pow(e, 1.3)                                         # gentle at low throttle
	var sharp := _sharp.step(lerpf(0.5, float(gait["sharp"]), clampf(sf, 0.0, 1.0)), dt)
	var th: float = m.gait_phase
	var d := ImmGait.dip(th, sharp)                                # 0-mean, p2p 1, + = down
	var sw := ImmGait.sway(th)
	var y_t: float = -dip_m * float(gait["dip_k"]) * amp * d
	var x_t: float = dip_m * float(gait["lat_k"]) * 0.5 * amp * sw
	# continuous drives: nod with the dip, squat/dive on accel, sway + bank in turns
	var acc_max := 3.0
	if _P0 != null:
		acc_max = _P0["acc"]
	elif kind in ["small", "mid", "giant"]:
		acc_max = m.P["acc"]
	var pitch_t: float
	var roll_t: float
	var a_n := 0.0
	if hb.is_empty():
		pitch_t = (clampf(_accel / acc_max, -1.5, 1.5) * pitch_deg * 1.6 if drive else 0.0) - pitch_deg * 0.8 * amp * d
		var lat := rate * v                                        # m/s^2 sideways
		roll_t = (clampf(lat * 0.08, -1.5, 1.5) * prof["light"] if drive else 0.0) - roll_deg * 0.35 * amp * sw
	else:
		# squat back on accel, dive on braking (each against its own limit), lean into the legs' turn
		var speeding := _accel * v >= 0.0
		var lim: float = acc_max if speeding and not heft.has("acc") else float(heft.get("acc", acc_max))
		if not speeding:
			lim = float(heft.get("brake", lim))
		a_n = clampf(_accel / maxf(lim, 0.1), -1.3, 1.3)
		pitch_t = (a_n * float(hb.get("pitch_acc_deg" if a_n > 0.0 else "pitch_brk_deg", 1.0)) if drive else 0.0) 			- pitch_deg * 0.8 * amp * d
		var turn_max := deg_to_rad(_turn_max())
		var lat_n := clampf(_leg_rate * v / maxf(turn_max * top(), 0.1), -1.3, 1.3)
		roll_t = (lat_n * float(hb.get("roll_turn_deg", 1.0)) if drive else 0.0) - roll_deg * 0.35 * amp * sw
	# footfall kick: a short smooth pulse (no step in position), sized by stride
	_kick_t += dt
	var ks := maxf(float(heft.get("kick_s", 0.2)), 0.05)
	var pulse := pow(sin(PI * _kick_t / ks), 2.0) if _kick_t < ks else 0.0
	var shud := exp(-_kick_t / (ks * 0.45)) * sin(TAU * 9.0 * _kick_t) if _kick_t < ks * 2.0 else 0.0
	kick_pitch = -float(heft.get("kick_deg", 0.0)) * _kick_e * pulse + float(heft.get("shudder_deg", 0.0)) * _kick_e * shud
	kick_roll = float(heft.get("shudder_deg", 0.0)) * _kick_e * shud * 0.6 * (1.0 if _sign > 0 else -1.0)
	y_t -= float(heft.get("kick_cm", 0.0)) * 0.01 * _kick_e * pulse
	body_y.step(dt, 0.0, y_t)
	body_x.step(dt, 0.0, x_t)
	body_pitch.step(dt, 0.0, pitch_t)
	body_roll.step(dt, 0.0, roll_t)
	for s in ["L", "R"]:
		# hanging arms: pulled down with each step (the planted side a little more), and an
		# upward chassis acceleration swings them down and back
		var lead := 1.0 + 0.15 * sw * (1.0 if s == "L" else -1.0)
		var arm_t: float = float(ah.get("walk_drop_deg", prof["arm_deg"])) * 0.6 * amp * maxf(d + 0.3, 0.0) * lead 			+ (a_n * float(hb.get("arm_acc_deg", 0.0)) * 0.5 if drive else 0.0)    # arms lag the surge / the stop
		arm_t += float(_idle_arm.get(s, 0.0))
		var couple: float = body_y.a * 0.05 * prof["arm_deg"] / 2.2
		arm[s].step(dt, couple * arm[s].w * arm[s].w, arm_t)
		elbow[s].step(dt, 0.0, arm_t * 0.75)
	var yk: float = prof["yaw_k"]
	if ah.is_empty():
		arm_yaw.step(dt, -clampf(rad_to_deg(_yaw_acc) * yk * 1.5, -3.0, 3.0) * arm_yaw.w * arm_yaw.w)
	else:
		_secondary(dt, drive, amp, sw)
	# head: seat-suspended mass, lags the cockpit's motion
	head_y.step(dt, -body_y.a * 0.35)
	head_z.step(dt, clampf(_accel, -6, 6) * 0.006 * head_z.w * head_z.w)
	head_yaw.step(dt, -clampf(_yaw_acc * yk, -0.04, 0.04) * head_yaw.w * head_yaw.w)
	head_pitch.step(dt, 0.0, -pitch_deg * 0.3 * amp * d)
	max_dip = maxf(max_dip, -body_y.x)
	if drive and inertia:
		_shape_inertia(dt)
	if record:
		trace.append({"t": snappedf(t, 0.001), "speed": snappedf(v, 0.001), "body_y": body_y.x, "pitch": body_pitch.x,
			"roll": body_roll.x, "arm_L": arm["L"].x, "arm_R": arm["R"].x, "head_y": head_y.x, "head_z": head_z.x,
			"head_yaw": head_yaw.x, "yaw_rate": rate, "foot": _plant_this_tick, "env": e,
			"twist": float(m.get("torso_yaw")) if m.get("torso_yaw") != null else 0.0,
			"aim": float(m.get("aim_yaw")) if m.get("aim_yaw") != null else 0.0})


## Arms and torso (heft "arms"): the arms trail the legs' turn and the torso's twist and swing past
## where they settle; the shoulders swing sideways with the stride and the torso counter-twists;
## each round kicks the hand and the kick travels up the elbow to the shoulder (springs that follow
## the one below them, so it arrives later and softer) and into the torso; standing still, slow
## hydraulic micro-motion. Driven only while the machine is driven (drive); otherwise it settles.
func _secondary(dt: float, drive: bool, amp: float, sw: float) -> void:
	var leg_acc := (rad_to_deg(_leg_rate) - _leg_prev) / maxf(dt, 1e-4)
	_leg_prev = rad_to_deg(_leg_rate)
	_leg_acc = lerpf(_leg_acc, leg_acc, clampf(dt * 12.0, 0.0, 1.0))
	var k_turn := float(ah.get("turn_lag_k", 0.05))
	var yaw_t := -rad_to_deg(_leg_rate) * k_turn if drive else 0.0               # trail the turn
	# the view yaw (legs + torso twist) accelerating drags the arms behind it: they trail the torso
	var yaw_f := -clampf(rad_to_deg(_yaw_acc) * yk_arm(), -6.0, 6.0) * arm_yaw.w * arm_yaw.w
	_idle_w = move_toward(_idle_w, 1.0 if drive and gait_env < 0.08 else 0.0, dt / 1.2)
	var idle := float(ah.get("idle_deg", 0.0)) * _idle_w
	var f := float(ah.get("idle_hz", 0.35))
	var tt := t + _seed
	arm_yaw.step(dt, yaw_f, yaw_t + idle * 0.5 * _noise(tt * f, 0.0))
	var roll_k := float(ah.get("walk_roll_deg", 0.0))
	for s in ["L", "R"]:
		var sg := 1.0 if s == "L" else -1.0
		# shoulders: swing against the stride's sideways sway (a hanging mass), plus idle
		var roll_t := -roll_k * amp * sw + idle * 0.6 * _noise(tt * f * 1.11, 2.0 + sg)
		arm_roll[s].step(dt, -body_x.a * float(ah.get("sway_couple", 0.0)) * arm_roll[s].w * arm_roll[s].w, roll_t)
		# recoil: kick the hand; the elbow follows the hand, the shoulder the elbow
		var ch: Array = recoil[s]
		var tr := float(ah.get("recoil_travel", 0.6))
		(ch[0] as ImmSpring).step(dt, 0.0, 0.0)
		(ch[1] as ImmSpring).step(dt, 0.0, tr * (ch[0] as ImmSpring).x)
		(ch[2] as ImmSpring).step(dt, 0.0, tr * (ch[1] as ImmSpring).x)
		# idle on the shoulder pitch: used as the arm spring's target next tick (the main arm loop)
		_idle_arm[s] = idle * _noise(tt * f * 0.93, 4.0 + sg)
	var tw_t := float(ah.get("walk_torso_deg", 0.0)) * amp * sw + float(ah.get("idle_torso_deg", 0.0)) * _idle_w * _noise(tt * f * 0.8, 7.0)
	torso_yaw_s.step(dt, 0.0, tw_t)
	torso_pitch_s.step(dt, 0.0, float(ah.get("idle_torso_deg", 0.0)) * 0.5 * _idle_w * _noise(tt * f * 0.67, 9.0))
	if drive:
		_recoil_kicks()


var _leg_prev := 0.0
var _idle_arm := {}


func yk_arm() -> float:
	return float(prof["yaw_k"]) * 1.5 * float(ah.get("turn_yaw_k", 1.0))


## This tick's rounds (mech `fired`): arm guns kick their own arm chain and nudge the torso toward
## that side; missile pods and hip guns shove the torso and the shoulder on their side.
func _recoil_kicks() -> void:
	var fired = m.get("fired")
	if not fired is Array:
		return
	for f in fired:
		var s := str(f.get("side", "L"))
		if not recoil.has(s):
			continue
		var sg := 1.0 if s == "L" else -1.0
		var tq := float(ah.get("recoil_torso_deg", 0.0))
		if str(f.get("kind", "arm")) == "arm":
			(recoil[s][0] as ImmSpring).kick_peak(-float(ah.get("recoil_deg", 0.0)))
			torso_yaw_s.kick_peak(tq * 0.6 * sg)
			torso_pitch_s.kick_peak(-tq)
		else:
			(recoil[s][2] as ImmSpring).kick_peak(-float(ah.get("recoil_deg", 0.0)) * 0.4)
			torso_pitch_s.kick_peak(-float(ah.get("missile_torso_deg", tq)))
			torso_yaw_s.kick_peak(float(ah.get("missile_torso_deg", tq)) * 0.5 * sg)


## Smooth noise in about -1..1: three incommensurate sines (no per-tick randomness, so it is smooth).
static func _noise(x: float, ph: float) -> float:
	return (sin(TAU * x + ph) + 0.6 * sin(TAU * x * 1.73 + ph * 2.1 + 1.3) + 0.35 * sin(TAU * x * 2.91 + ph * 0.7 + 2.1)) / 1.6


## A footfall: sound, the cockpit's impact needle and the stats. It moves nothing by itself;
## the dip is already in the gait waveform, lowest just after this moment.
func _footfall(side: int, strength: float, sf: float) -> void:
	var e := clampf(0.3 + 0.7 * sf, 0.0, 1.25) * strength           # impact by speed (dip already sized by mass)
	_kick_t = 0.0
	_kick_e = e
	footfalls += 1
	last_impact = e
	_plant_this_tick = side
	footfall.emit(side, e)


## Jerk-limited speed and torso twist, through the mech's own rate table.
func _shape_inertia(dt: float) -> void:
	if not kind in ["small", "mid", "giant"] or not heft.is_empty():
		return                                                       # heft machines ease themselves
	if _P0 == null:
		_P0 = m.P
		m.P = m.P.duplicate()                                        # the class table is a const
	var P0: Dictionary = _P0
	# speed: accel ramps in over acc_ramp_s, and eases out as the error closes
	var amax: float = P0["acc"]
	var jerk: float = amax / maxf(prof["acc_ramp_s"], 0.05)
	var target: float = m.throttle * P0["top"]
	var err := absf(target - m.speed)
	var a_now := absf(_accel)
	var a_next := minf(a_now + jerk * dt, sqrt(2.0 * jerk * err))
	m.P["acc"] = amax if m.boost > 0.0 else clampf(a_next, amax * 0.06, amax)
	# torso twist (deg/s), same shape
	var tmax: float = P0["twist"]
	var tj: float = tmax / maxf(prof["twist_ramp_s"], 0.05)
	var terr := absf(m.aim_yaw - m.torso_yaw)
	_twist = minf(_twist + tj * dt, sqrt(2.0 * tj * terr))
	m.P["twist"] = clampf(_twist, tmax * 0.08, tmax)
	# the leg turn rate is left as controls/ tuned it: a spin-up there fought every steering
	# correction (the slice tour's mech swung wide into a wall and arrived facing off its
	# target). Turns carry their weight through the twist ease, the bank and the head lag.


## Chassis offset for the model node this tick (absolute, from rest).
func model_transform() -> Transform3D:
	var piv := Vector3(0, pivot_y, 0)
	var rot := Basis.from_euler(Vector3(deg_to_rad(body_pitch.x), 0.0, deg_to_rad(body_roll.x)))
	return Transform3D(rot, piv - rot * piv + Vector3(body_x.x, body_y.x + ground_off, 0)) * model_rest


## Additive arm pose on top of what the machine posed this tick. `posed` =
## the machine re-posed its arms this tick (it is being driven); otherwise
## the last pose it gave them is reused, so an idle machine's arms settle
## instead of drifting.
var _arm_base := {}


var _arm_last := {}


func pose_arms(posed: bool) -> void:
	var pairs := []
	for s in ["L", "R"]:
		var rc: Array = recoil.get(s, [])
		var sh: float = arm[s].x + ((rc[2] as ImmSpring).x if rc.size() == 3 else 0.0)
		var el: float = elbow[s].x + ((rc[1] as ImmSpring).x if rc.size() == 3 else 0.0)
		var rl: float = (arm_roll[s] as ImmSpring).x if arm_roll.has(s) else 0.0
		pairs.append(["upper_arm_" + s, Basis(Vector3.RIGHT, deg_to_rad(sh)) * Basis(Vector3.UP, deg_to_rad(arm_yaw.x)) * Basis(Vector3.BACK, deg_to_rad(rl))])
		pairs.append(["lower_arm_" + s, Basis(Vector3.RIGHT, deg_to_rad(el))])
		if rc.size() == 3:
			pairs.append(["hand_" + s, Basis(Vector3.RIGHT, deg_to_rad((rc[0] as ImmSpring).x))])
	if torso_yaw_s:
		pairs.append(["upper_torso", Basis(Vector3.UP, deg_to_rad(torso_yaw_s.x)) * Basis(Vector3.RIGHT, deg_to_rad(torso_pitch_s.x))])
	for pair in pairs:
		var n: Node3D = m.rig.nodes.get(pair[0])
		if n == null:
			continue
		# the machine's own pose this tick is the base; a joint it didn't re-pose still holds what
		# was applied last tick, so that is not taken as a new base (no drift)
		var cur: Basis = n.transform.basis
		if not _arm_base.has(pair[0]) or (posed and not cur.is_equal_approx(_arm_last.get(pair[0], Basis()))):
			_arm_base[pair[0]] = cur
		var b: Basis = (pair[1] as Basis) * (_arm_base[pair[0]] as Basis)
		n.transform.basis = b
		_arm_last[pair[0]] = b


## The pilot's head relative to the cockpit, camera-local (x right, y up, -z ahead).
func head_offset() -> Vector3:
	return Vector3(0, head_y.x, head_z.x)


func head_euler() -> Vector3:
	# the cockpit rides in the torso: its added yaw / pitch (counter-twist, recoil, idle) turn the view too
	var ty := deg_to_rad(torso_yaw_s.x) if torso_yaw_s else 0.0
	var tp := torso_pitch_s.x if torso_pitch_s else 0.0
	return Vector3(deg_to_rad(body_pitch.x + head_pitch.x + kick_pitch - tp), head_yaw.x + ty,deg_to_rad(body_roll.x + kick_roll))


## Top leg turn rate (deg/s), for the turn lean.
func _turn_max() -> float:
	match kind:
		"suit": return float(heft.get("turn_dps", 200.0))
		"loader": return float(heft.get("turn_dps", 35.0))
	return float(m.P["turn"])


## Hand the mech its own rate table back (on exit / when another machine is driven).
func release() -> void:
	if _P0 != null:
		m.P = _P0
		_P0 = null
	_twist = 0.0


func settled() -> bool:
	if torso_yaw_s:
		if not (torso_yaw_s.settled(1e-3) and torso_pitch_s.settled(1e-3) and arm_yaw.settled(1e-3)):
			return false
		for sd in recoil:
			if not (arm_roll[sd].settled(1e-3) and recoil[sd][0].settled(1e-3) and recoil[sd][1].settled(1e-3) and recoil[sd][2].settled(1e-3)):
				return false
	return body_y.settled() and body_x.settled() and body_pitch.settled(1e-3) and body_roll.settled(1e-3) \
		and arm["L"].settled(1e-3) and arm["R"].settled(1e-3) and elbow["L"].settled(1e-3) and elbow["R"].settled(1e-3)
