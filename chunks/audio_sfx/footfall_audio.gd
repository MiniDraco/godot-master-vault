class_name ImmThump
extends RefCounted
## Footfall sound, synthesised once per class at load (no audio assets yet):
## a pitched-down sub thump, a short low-passed impact burst, an inharmonic
## metal clank and, a beat later, a servo hiss as the leg takes the load.
## Heavier classes are lower and longer. Played on the same gait event as the
## camera dip (immersion.gd), with the volume from the step's impact.

const RATE := 22050
## f0 = thump pitch (Hz), len (s), clank = metal partials level, hiss = servo level
const VOICES := {
	"suit": {"f0": 78.0, "len": 0.35, "decay": 14.0, "clank": 0.35, "hiss": 0.10, "db": -9.0},
	"loader": {"f0": 62.0, "len": 0.45, "decay": 11.0, "clank": 0.45, "hiss": 0.18, "db": -8.0},
	"small": {"f0": 50.0, "len": 0.7, "decay": 7.5, "clank": 0.3, "hiss": 0.16, "db": -4.0},
	"mid": {"f0": 38.0, "len": 1.0, "decay": 5.0, "clank": 0.22, "hiss": 0.14, "db": -2.0},
	"giant": {"f0": 27.0, "len": 1.5, "decay": 3.2, "clank": 0.16, "hiss": 0.12, "db": 0.0},
}


static func make(kind: String) -> AudioStreamWAV:
	var P: Dictionary = VOICES.get(kind, VOICES["small"])
	var n := int(P["len"] * RATE)
	var f0: float = P["f0"]
	var rng := RandomNumberGenerator.new()
	rng.seed = hash(kind)
	var buf := PackedFloat32Array()
	buf.resize(n)
	var ph := 0.0
	var lp := 0.0
	var lp2 := 0.0
	var peak := 0.0
	var partials := [3.1, 5.37, 8.9, 13.2]
	for i in n:
		var t := float(i) / RATE
		var f := f0 * (1.0 + 1.2 * exp(-t * 22.0))                 # the thump falls in pitch
		ph += TAU * f / RATE
		var env := exp(-t * P["decay"]) * minf(1.0, t * 600.0)
		var s := sin(ph) * env
		var w := rng.randf_range(-1.0, 1.0)
		lp += 0.08 * (w - lp)                                       # dark impact burst
		s += lp * 3.0 * exp(-t * 45.0)
		for k in partials.size():
			s += sin(TAU * f0 * 2.7 * partials[k] * t) * exp(-t * (18.0 + k * 9.0)) * P["clank"] / (k + 1)
		lp2 += 0.35 * (w - lp2)                                     # servo: bright noise, delayed swell
		var hiss_env := smoothstep(0.06, 0.12, t) * exp(-maxf(t - 0.12, 0.0) * 9.0)
		s += (w - lp2) * hiss_env * P["hiss"]
		buf[i] = s
		peak = maxf(peak, absf(s))
	var bytes := PackedByteArray()
	bytes.resize(n * 2)
	for i in n:
		bytes.encode_s16(i * 2, int(clampf(buf[i] / maxf(peak, 1e-4) * 0.9, -1.0, 1.0) * 32767.0))
	var wav := AudioStreamWAV.new()
	wav.format = AudioStreamWAV.FORMAT_16_BITS
	wav.mix_rate = RATE
	wav.stereo = false
	wav.data = bytes
	return wav


static func db(kind: String) -> float:
	return VOICES.get(kind, VOICES["small"])["db"]
