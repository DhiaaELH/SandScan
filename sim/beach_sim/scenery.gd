extends Node3D
## Realistic scenery AROUND the survey area: sky + sun, sea with surf and swash, a sand strip where the waves
## run up, dunes with beach grass, cliffs and green mountains, rocks, driftwood, a sand fence and seagulls,
## plus an FPS / memory readout and a laptop / desktop quality switch (key G).
##
## Rules from docs/SIM_SCENERY_BRIEF.md that this file keeps:
##  - The survey area (the real beach photos and litter, built by main.gd) is never covered: the ground
##    here stays below the photos inside the survey rectangle, and the waterline is SHORE_GAP metres in front
##    of it (the waves never reach the photos).
##  - Around the photos the sand shows a mirror image of the photo edge, fading into the normal sand, so
##    there is no visible seam. This is outside the survey rectangle: it does not change what is scored.
##  - Decorations (grass, rocks, driftwood, fence, birds) are on HUMAN_ONLY_LAYER: the AI camera never
##    renders them. Only the ground and the sea are on layer 1, so the AI picture is not empty at the edges.
##  - The AI camera has its own plain Environment (main.gd); the cinematic look here is for the chase camera.
##  - Its own random generator with a fixed seed: the global random state (litter layout) is untouched.
##  - Asset files are read from assets/ (CC0, see assets/CREDITS.md); assets/.gdignore keeps the editor
##    from importing them, they are loaded at run time like the beach photos.

const HUMAN_ONLY_LAYER := 2          # same value as in main.gd
const MAX_PHOTOS := 16               # survey photo tiles the edge blending can use
const SEA_LEVEL := -0.2
const UNDER_PHOTOS := -0.04          # ground height under the survey photos (photos are at y = 0)
const EDGE_H := -0.006               # ground height right at the photo edge
# the coastline: a straight beach SHORE_GAP m in front of the survey photos, curving out to sea at both
# ends (cliff headlands make a bay)
const SHORE_GAP := 4.5
const BAY_CENTER := 15.0
const BAY_HALF := 60.0
const BAY_CURVE := 0.004
const HEADLAND_MAX := 250.0
const SUN_AZIMUTH := Vector2(-0.85, 0.35)   # (x, z) direction towards the sun: from the left side of the beach, a little inland
const TERRAIN_BRIGHTNESS := 1.45     # shaded sand vs the unshaded photos (tuned by eye on screenshots)
# YOUR view only (never the AI camera): the survey photos have a grey-blue cast; nudge them towards sunny sand
const SAND_TARGET := Color(0.80, 0.69, 0.53)  # hue of warm dry sand
const WB_AMOUNT := 0.5               # 0 = photos as shot, 1 = full white balance to SAND_TARGET
const SAND_SAT := 1.18               # saturation of the sand

var W := 30.0
var D := 20.0
var quality := "laptop"
var assets := ""
var rng := RandomNumberGenerator.new()
var n_dune := FastNoiseLite.new()
var n_hill := FastNoiseLite.new()
var n_small := FastNoiseLite.new()
var n_mask := FastNoiseLite.new()
var n_mtn := FastNoiseLite.new()

var env: Environment
var sky: Sky
var sun: DirectionalLight3D
var grass_chunks: Array[MultiMeshInstance3D] = []
var grass_full := {}                 # MultiMesh -> instance count
var gulls := []                      # [{node, center, radius, speed, angle, height}]
var perf_label: Label
var perf_t := 0.0
var foam_tex: NoiseTexture2D
var photo_content := Vector4.ZERO    # where the real picture is inside the survey photos (x0, z0, x1, z1)
var photo_content_done := false
var look_wb := Vector3.ONE           # white balance gains for the sand look (linear)


func build(beach: Dictionary, photo_dir: String, photo_tiles: Array) -> void:
	W = float(beach["width_m"])
	D = float(beach["depth_m"])
	assets = ProjectSettings.globalize_path("res://assets")
	rng.seed = 20261205
	_setup_noise()
	quality = _pick_quality()
	var t0 := Time.get_ticks_msec()
	_build_sky_and_sun()
	foam_tex = _noise_tex(23, 0.03, 256, false)
	var photo_mean := _mean_color(Image.load_from_file(photo_dir.path_join("beach/" + str(beach["chunks"][0]["file"]))))
	_calc_white_balance(photo_mean)
	_build_terrain(photo_mean, photo_tiles)
	_build_lit_photos(photo_tiles)
	_build_sea()
	_build_grass()
	_build_fence()
	_build_rocks_and_driftwood()
	_build_gulls()
	_build_perf_hud()
	apply_quality()
	print("scenery built in %d ms (%s quality)" % [Time.get_ticks_msec() - t0, quality])


# ---------------------------------------------------------------------------------------- ground shape
func _setup_noise() -> void:
	n_dune.seed = 11
	n_dune.frequency = 0.022
	n_dune.fractal_octaves = 3
	n_hill.seed = 12
	n_hill.frequency = 0.004
	n_hill.fractal_octaves = 4
	n_small.seed = 13
	n_small.frequency = 0.15
	n_small.fractal_octaves = 2
	n_mask.seed = 14
	n_mask.frequency = 0.03
	n_mtn.seed = 15
	n_mtn.frequency = 0.0016
	n_mtn.fractal_type = FastNoiseLite.FRACTAL_RIDGED
	n_mtn.fractal_octaves = 5
	n_mtn.fractal_gain = 0.45


func shore_z(x: float) -> float:
	var d := maxf(absf(x - BAY_CENTER) - BAY_HALF, 0.0)
	return maxf(-SHORE_GAP - BAY_CURVE * d * d, -HEADLAND_MAX)


func _natural(x: float, z: float) -> float:
	var s := z - shore_z(x)          # metres from the waterline: < 0 sea, > 0 land
	if s < 0.0:
		return SEA_LEVEL + (sin(x * TAU / 11.0 + n_small.get_noise_2d(x * 0.1, 3.0) * 2.0) * 0.05) * smoothstep(-3.0, 0.0, s) + maxf(s * 0.06, -12.0) + n_small.get_noise_2d(x * 0.3, z * 0.3) * 0.2 * clampf(-s / 10.0, 0.0, 1.0)
	# beach: steeper where the waves run up, then gentle
	var h := SEA_LEVEL + 0.042 * minf(s, 6.0) + 0.015 * clampf(s - 6.0, 0.0, 40.0)
	h += (sin(x * TAU / 11.0 + n_small.get_noise_2d(x * 0.1, 3.0) * 2.0) * 0.05 + n_small.get_noise_2d(x * 0.4, 9.0) * 0.04) \
		* smoothstep(-1.0, 1.0, s) * (1.0 - smoothstep(2.5, 5.0, s))
	h += n_small.get_noise_2d(x, z) * 0.06 * smoothstep(5.0, 12.0, s)       # small bumps
	var ridge := 1.0 - absf(n_dune.get_noise_2d(x, z))                     # dune crests
	h += smoothstep(32.0, 46.0, s) * (ridge * ridge * 5.0 + 0.8)
	h += smoothstep(90.0, 250.0, s) * (n_hill.get_noise_2d(x, z) * 0.5 + 0.5) * 30.0
	# mountains in the background: ridged noise = sharp crests and eroded valleys
	var m := smoothstep(260.0, 700.0, s)
	if m > 0.0:
		var r := clampf(n_mtn.get_noise_2d(x, z) * 0.5 + 0.5, 0.0, 1.0)
		h += m * (pow(r, 1.6) * 380.0 + 30.0)
	# cliff headlands at both ends of the bay
	var head := smoothstep(BAY_HALF + 15.0, BAY_HALF + 90.0, absf(x - BAY_CENTER))
	if head > 0.0:
		var na := n_dune.get_noise_2d(x * 1.5, z * 1.5)
		var nb := n_small.get_noise_2d(x * 0.2, z * 0.2)
		h += head * smoothstep(0.0, 10.0 + 7.0 * na, s + 5.0 * nb) * (24.0 + n_hill.get_noise_2d(z * 3.0, x * 3.0) * 16.0 + na * 6.0)
	return h


func height(x: float, z: float) -> float:
	# below the photos inside the survey rectangle, flush with them at the edge, then the natural ground
	if x > 0.0 and x < W and z > 0.0 and z < D:
		return UNDER_PHOTOS
	var nat := _natural(x, z)
	var dx := maxf(maxf(-x, x - W), 0.0)
	var dz := maxf(maxf(-z, z - D), 0.0)
	var t := smoothstep(0.0, 8.0, sqrt(dx * dx + dz * dz))
	return lerpf(minf(nat, EDGE_H), nat, t)


func _in_survey(x: float, z: float, margin := 0.0) -> bool:
	return x > -margin and x < W + margin and z > -margin and z < D + margin


# ---------------------------------------------------------------------------------------- helpers
func _img(rel: String) -> Image:
	var path := assets.path_join(rel)
	if not FileAccess.file_exists(path):
		push_warning("scenery: missing " + path)
		return null
	return Image.load_from_file(path)


func _tex(rel: String) -> ImageTexture:
	var img := _img(rel)
	if img == null:
		return null
	img.generate_mipmaps()
	return ImageTexture.create_from_image(img)


func _mean_color(img: Image) -> Color:
	if img == null:
		return Color(0.75, 0.68, 0.55)
	var c := Vector3.ZERO
	var n := 0
	var sx: int = max(img.get_width() / 64, 1)
	var sy: int = max(img.get_height() / 64, 1)
	for y in range(0, img.get_height(), sy):
		for x in range(0, img.get_width(), sx):
			var p := img.get_pixel(x, y)
			c += Vector3(p.r, p.g, p.b)
			n += 1
	c /= float(max(n, 1))
	return Color(c.x, c.y, c.z)


func _axis(core_lo: float, core_hi: float, lo: float, hi: float, step: float, growth: float, max_step: float,
		exact: Array = []) -> PackedFloat32Array:
	# grid lines: fine spacing in the core, growing spacing (up to max_step) towards the far edges,
	# plus the exact lines asked for (the survey edges), so the ground meets the photos cleanly
	var a: Array[float] = []
	var st := step
	var x := core_lo
	while x > lo:
		st = minf(st * growth, max_step)
		x -= st
		a.append(maxf(x, lo))
	x = core_lo
	while x < core_hi:
		a.append(x)
		x += step
	st = step
	x = core_hi
	a.append(x)
	while x < hi:
		st = minf(st * growth, max_step)
		x += st
		a.append(minf(x, hi))
	var out: Array[float] = []
	for v in a:
		var near := false
		for e in exact:
			if absf(v - float(e)) < step * 0.3:
				near = true
		if not near:
			out.append(v)
	for e in exact:
		out.append(float(e))
	out.sort()
	return PackedFloat32Array(out)


func _grid_mesh(xs: PackedFloat32Array, zs: PackedFloat32Array, hfunc: Callable) -> ArrayMesh:
	var nx := xs.size()
	var nz := zs.size()
	var hs := PackedFloat32Array()
	hs.resize(nx * nz)
	for j in nz:
		for i in nx:
			hs[j * nx + i] = hfunc.call(xs[i], zs[j])
	var verts := PackedVector3Array()
	var norms := PackedVector3Array()
	verts.resize(nx * nz)
	norms.resize(nx * nz)
	for j in nz:
		for i in nx:
			var i0: int = max(i - 1, 0)
			var i1: int = min(i + 1, nx - 1)
			var j0: int = max(j - 1, 0)
			var j1: int = min(j + 1, nz - 1)
			var gx := (hs[j * nx + i1] - hs[j * nx + i0]) / (xs[i1] - xs[i0])
			var gz := (hs[j1 * nx + i] - hs[j0 * nx + i]) / (zs[j1] - zs[j0])
			verts[j * nx + i] = Vector3(xs[i], hs[j * nx + i], zs[j])
			norms[j * nx + i] = Vector3(-gx, 1.0, -gz).normalized()
	var idx := PackedInt32Array()
	idx.resize((nx - 1) * (nz - 1) * 6)
	var k := 0
	for j in nz - 1:
		for i in nx - 1:
			var a := j * nx + i
			var b := a + 1
			var c := a + nx
			var d := c + 1
			idx[k] = a; idx[k + 1] = b; idx[k + 2] = c
			idx[k + 3] = b; idx[k + 4] = d; idx[k + 5] = c
			k += 6
	var arr := []
	arr.resize(Mesh.ARRAY_MAX)
	arr[Mesh.ARRAY_VERTEX] = verts
	arr[Mesh.ARRAY_NORMAL] = norms
	arr[Mesh.ARRAY_INDEX] = idx
	var m := ArrayMesh.new()
	m.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
	return m


func _pick_quality() -> String:
	var a := OS.get_cmdline_user_args()
	if a.has("--quality") and a.find("--quality") + 1 < a.size():
		return a[a.find("--quality") + 1]
	var gpu := RenderingServer.get_video_adapter_name().to_lower()
	for weak in ["gtx 9", "gtx 10", "gtx 16", " mx", "intel", "radeon(tm) graphics", "vega"]:
		if gpu.contains(weak):
			return "laptop"
	return "desktop"


func _shader_mat(code: String) -> ShaderMaterial:
	var mat := ShaderMaterial.new()
	mat.shader = Shader.new()
	mat.shader.code = code
	return mat


# ---------------------------------------------------------------------------------------- sky + sun
const SKY_SHADER := """
shader_type sky;
uniform sampler2D pano : filter_linear, repeat_enable;
uniform float rot = 0.0;
uniform float energy = 1.0;
uniform vec3 haze : source_color = vec3(0.75, 0.82, 0.9);
void sky() {
	// near and below the horizon: haze (hides the land in the sky photo, our own coast is in 3D)
	float y = max(EYEDIR.y, 0.02);
	vec2 hz = normalize(EYEDIR.xz + vec2(1e-5));
	float r = sqrt(1.0 - y * y);
	float th = atan(hz.x * r, -hz.y * r) + rot;
	vec2 uv = vec2(fract(th / 6.2831853 + 0.5), acos(y) / 3.14159265);
	vec3 c = textureLod(pano, uv, 0.0).rgb * energy;
	c = mix(haze * energy, c, smoothstep(0.02, 0.16, EYEDIR.y));
	if (AT_CUBEMAP_PASS) {
		c = min(c, vec3(6.0));     // the sun itself comes from the DirectionalLight, not from the ambient light
	}
	COLOR = c;
}
"""


func _build_sky_and_sun() -> void:
	env = Environment.new()
	sky = Sky.new()
	var img := _img("sky/spiaggia_di_mondello_1k.hdr")
	var sun_dir := Vector3(SUN_AZIMUTH.x, 1.2, SUN_AZIMUTH.y).normalized()
	var horizon := Color(0.72, 0.8, 0.88)
	if img != null:
		img.convert(Image.FORMAT_RGBH)
		# find the sun in the photo (brightest pixel of the upper half) and turn the sky so it sits at SUN_AZIMUTH
		var best := -1.0
		var bp := Vector2i.ZERO
		for y in range(0, img.get_height() / 2, 2):
			for x in range(0, img.get_width(), 2):
				var p := img.get_pixel(x, y)
				var lum := p.r + p.g + p.b
				if lum > best:
					best = lum
					bp = Vector2i(x, y)
		var u := (bp.x + 0.5) / img.get_width()
		var v := (bp.y + 0.5) / img.get_height()
		var elev: float = clampf(PI / 2.0 - v * PI, deg_to_rad(25.0), deg_to_rad(70.0))
		var th_img := (u - 0.5) * TAU
		var az := SUN_AZIMUTH.normalized()
		var th_world := atan2(az.x, -az.y)
		sun_dir = Vector3(az.x * cos(elev), sin(elev), az.y * cos(elev))
		var c := Vector3.ZERO
		for i in 32:
			var p := img.get_pixel(i * img.get_width() / 32, int(img.get_height() * 0.47))
			c += Vector3(p.r, p.g, p.b) / 32.0
		horizon = Color(c.x, c.y, c.z)
		var mat := _shader_mat(SKY_SHADER)
		mat.set_shader_parameter("pano", ImageTexture.create_from_image(img))
		mat.set_shader_parameter("rot", th_img - th_world)
		mat.set_shader_parameter("energy", 1.0)
		sky.sky_material = mat
	else:
		var ps := ProceduralSkyMaterial.new()
		ps.sky_top_color = Color("3d7fd6")
		ps.sky_horizon_color = Color("b9d7f0")
		sky.sky_material = ps
	env.background_mode = Environment.BG_SKY
	env.sky = sky
	env.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	env.reflected_light_source = Environment.REFLECTION_SOURCE_SKY
	env.tonemap_mode = Environment.TONE_MAPPER_AGX
	env.tonemap_exposure = 1.25
	# haze: the far mountains fade into the sky colour, like on a warm summer day
	env.fog_enabled = true
	env.fog_light_color = horizon.lerp(Color(0.8, 0.86, 0.92), 0.4).clamp(Color(0, 0, 0), Color(1, 1, 1))
	if sky.sky_material is ShaderMaterial:
		(sky.sky_material as ShaderMaterial).set_shader_parameter("haze", env.fog_light_color)
	env.fog_density = 0.00055
	env.fog_aerial_perspective = 0.5
	env.fog_sky_affect = 0.0
	env.fog_sun_scatter = 0.18           # warm glow in the haze around the sun
	env.ssao_radius = 1.2
	env.ssao_intensity = 1.8
	env.ssao_detail = 0.6
	# bloom only on really bright things (sun glints on the sea, foam, nav lights, detection outlines)
	env.glow_hdr_threshold = 0.95
	env.glow_hdr_scale = 1.6
	env.glow_intensity = 0.55
	env.glow_strength = 1.0
	env.glow_bloom = 0.03
	env.glow_blend_mode = Environment.GLOW_BLEND_MODE_SCREEN
	# colour grading for the chase camera: AgX is accurate but flat, give it back some punch
	env.adjustment_enabled = true
	env.adjustment_contrast = 1.08
	env.adjustment_saturation = 1.12
	env.adjustment_brightness = 1.0
	# a mild warm grade (per-channel curves): sunny sand instead of grey, slightly cool deep shadows
	var curve := Gradient.new()
	curve.set_color(0, Color(0.0, 0.0, 0.012))
	curve.set_color(1, Color(1.0, 0.985, 0.93))
	curve.add_point(0.5, Color(0.525, 0.5, 0.465))
	var lut := GradientTexture1D.new()
	lut.gradient = curve
	lut.width = 256
	env.adjustment_color_correction = lut
	var we := WorldEnvironment.new()
	we.environment = env
	add_child(we)
	sun = DirectionalLight3D.new()
	sun.transform = Transform3D(Basis.looking_at(-sun_dir, Vector3.UP if absf(sun_dir.y) < 0.99 else Vector3.FORWARD), Vector3.ZERO)
	sun.light_energy = 1.6
	sun.light_color = Color(1.0, 0.95, 0.87)
	sun.shadow_enabled = true
	sun.shadow_blur = 1.5
	add_child(sun)


# ---------------------------------------------------------------------------------------- ground
const LOOK_GLSL := """
uniform vec3 wb = vec3(1.0);          // white balance of the photos (your view only)
uniform float sand_sat = 1.0;
uniform float bright = 1.45;          // lit albedo that looks like the unshaded photos in the sun
vec3 sand_look(vec3 c) {
	c *= wb;
	float l = dot(c, vec3(0.2126, 0.7152, 0.0722));
	return max(mix(vec3(l), c, sand_sat), vec3(0.0));
}
"""

# beach sand made of the survey photos (your view only). Shared by the terrain and the lit survey photos, so both
# sides of the survey edge compute exactly the same sand there: no seam and no mirror.
const SAND_GLSL := """
uniform sampler2D ps_a : source_color, filter_linear_mipmap, repeat_enable;
uniform sampler2D ps_b : source_color, filter_linear_mipmap, repeat_enable;
uniform vec2 ps_size = vec2(15.0, 10.0);
float hash(vec2 p) { return fract(sin(dot(p, vec2(127.1, 311.7))) * 43758.5453); }
float vnoise(vec2 p) {
	vec2 i = floor(p); vec2 f = fract(p); f = f * f * (3.0 - 2.0 * f);
	return mix(mix(hash(i), hash(i + vec2(1, 0)), f.x), mix(hash(i + vec2(0, 1)), hash(i + vec2(1, 1)), f.x), f.y);
}
// a photo repeated without visible seams: crossfade with a copy shifted by half a tile near the tile edges
vec3 seamless(sampler2D t, vec2 uv) {
	vec2 f = fract(uv);
	vec2 e = min(f, 1.0 - f);
	float w = smoothstep(0.02, 0.16, min(e.x, e.y));
	return mix(texture(t, uv + 0.5).rgb, texture(t, uv).rgb, w);
}
// two photos, the second turned and shifted, mixed in large patches
vec3 photo_sand(vec2 p) {
	vec3 a = seamless(ps_a, p / ps_size);
	vec2 q = mat2(vec2(0.8, 0.6), vec2(-0.6, 0.8)) * p + vec2(37.0, 11.0);
	vec3 b = seamless(ps_b, q / ps_size);
	return mix(a, b, smoothstep(0.3, 0.7, vnoise(p * 0.06)));
}
// lit albedo of that sand, with the same large brightness patches as the rest of the beach
vec3 photo_sand_albedo(vec2 p) {
	float macro = vnoise(p * 0.04) * 0.6 + vnoise(p * 0.15) * 0.4;
	return photo_sand(p) * bright * (0.93 + 0.14 * macro);
}
"""

const PHOTO_GLSL := LOOK_GLSL + """
uniform sampler2D photos[16] : source_color, filter_linear_mipmap_anisotropic;
uniform vec4 photo_rects[16];
uniform int n_photos = 0;
uniform vec4 content = vec4(0.0, 0.0, 30.0, 20.0);   // the part of the survey photos that is real picture (x0, z0, x1, z1)

// the survey photo, mirrored at the content edge (outside the photos the sand continues as a reflection)
vec3 photo_mirror(vec2 p, vec2 gx, vec2 gy) {
	vec2 lo = content.xy;
	vec2 hi = content.zw;
	vec2 q = vec2(p.x < lo.x ? 2.0 * lo.x - p.x : (p.x > hi.x ? 2.0 * hi.x - p.x : p.x),
		p.y < lo.y ? 2.0 * lo.y - p.y : (p.y > hi.y ? 2.0 * hi.y - p.y : p.y));
	q = clamp(q, lo + vec2(0.002), hi - vec2(0.002));
	vec3 ph = vec3(0.0);
	for (int i = 0; i < 16; i++) {
		if (i >= n_photos) { break; }
		vec4 r = photo_rects[i];
		if (q.x >= r.x && q.y >= r.y && q.x <= r.x + r.z && q.y <= r.y + r.w) {
			ph = textureGrad(photos[i], (q - r.xy) / r.zw, gx / r.zw, gy / r.zw).rgb;
		}
	}
	return ph;
}
"""

# YOUR view of the survey area: the same photos, lit by the sun (shadows of the drone, fence...) and graded like
# the sand around them. HUMAN_ONLY_LAYER: the AI camera keeps seeing main.gd's unshaded, true-colour photos.
const LIT_PHOTO_SHADER := """
shader_type spatial;
%s
uniform sampler2D photo : source_color, filter_linear_mipmap_anisotropic;
uniform vec4 content = vec4(0.0, 0.0, 30.0, 20.0);   // the real picture inside the photos (x0, z0, x1, z1)
varying vec3 wpos;
void vertex() { wpos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz; }
void fragment() {
	vec2 p = wpos.xz;
	vec3 c = texture(photo, UV).rgb * bright;
	// the last metre inside the survey edge fades, irregularly, into the beach sand around it (the black padding
	// of some tiles too). The AI camera never renders this: it sees main.gd's real, unshaded photos.
	float d_in = min(min(p.x - content.x, content.z - p.x), min(p.y - content.y, content.w - p.y));
	if (d_in < 2.0) {
		float k = smoothstep(0.0, 0.9 + 0.8 * vnoise(p * 0.35), d_in - 0.1 + 0.5 * (vnoise(p * 1.3) - 0.5));
		c = mix(photo_sand_albedo(p), c, k);
	}
	ALBEDO = sand_look(c);
	ROUGHNESS = 0.92;
	SPECULAR = 0.3;
}
"""

# YOUR view of the litter: the same cut-outs, lit and graded like the sand (the drone's shadow falls on them).
# The AI camera keeps main.gd's unshaded cut-outs.
const LIT_CUTOUT_SHADER := """
shader_type spatial;
render_mode cull_disabled;
%s
uniform sampler2D tex : source_color, filter_linear_mipmap_anisotropic;
void fragment() {
	vec4 c = texture(tex, UV);
	ALBEDO = sand_look(c.rgb) * bright;
	ALPHA = c.a;
	ALPHA_SCISSOR_THRESHOLD = 0.5;
	ROUGHNESS = 0.75;
	SPECULAR = 0.4;
}
"""

const TERRAIN_SHADER := """
shader_type spatial;
%s
uniform sampler2D foam_noise : hint_default_white, filter_linear_mipmap, repeat_enable;
uniform sampler2D sand_alb : source_color, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D sand_nor : hint_normal, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D sand_rough : hint_default_white, filter_linear_mipmap, repeat_enable;
uniform sampler2D rock_alb : source_color, filter_linear_mipmap, repeat_enable;
uniform vec2 survey = vec2(30.0, 20.0);
uniform vec3 tint = vec3(1.0);
uniform vec3 rock_tint = vec3(1.0);
uniform float tile = 3.0;
uniform float shore_gap; uniform float bay_center; uniform float bay_half; uniform float bay_curve; uniform float headland_max;
varying vec3 wpos;
varying vec3 wnrm;

float shore_z(float x) { float d = max(abs(x - bay_center) - bay_half, 0.0); return max(-shore_gap - bay_curve * d * d, -headland_max); }

void vertex() {
	wpos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	wnrm = NORMAL;
}

void fragment() {
	// the AI camera only renders layer 1; your camera renders layer 2 too. The AI keeps the original look.
	bool ai = (CAMERA_VISIBLE_LAYERS & 2u) == 0u;
	vec2 p = wpos.xz;
	vec2 uv = p / tile;
	float dist = length(VERTEX);
	vec2 dq = max(max(-p, p - survey), vec2(0.0));
	float d_out = length(dq);
	float s = wpos.z - shore_z(wpos.x);
	// sand: two scales of the same texture + large patches of colour (hides the tiling)
	vec3 a = mix(texture(sand_alb, uv).rgb, texture(sand_alb, uv * 0.21 + 0.37).rgb, 0.4);
	float macro = vnoise(p * 0.04) * 0.6 + vnoise(p * 0.15) * 0.4;
	vec3 alb = a * tint * (0.86 + 0.28 * macro);
	if (!ai) {
		// your view: around the survey area the beach is made of the survey photos themselves, fading slowly
		// (10-40 m, irregular) into the cleaner sand of the upper beach and the dunes. No sudden texture change.
		float near = (1.0 - smoothstep(10.0, 40.0, d_out + (vnoise(p * 0.05) - 0.5) * 16.0))
			* (1.0 - smoothstep(30.0, 42.0, s + (vnoise(p * 0.09) - 0.5) * 6.0));
		if (near > 0.001 && n_photos > 0) {
			alb = mix(alb, photo_sand_albedo(p), near);
		}
		alb = sand_look(alb);
	}
	vec3 unlit = vec3(0.0);            // light-independent colour (the mirrored survey photos, AI camera)
	float rough = texture(sand_rough, uv).r;
	float spec = 0.5;
	vec3 nmap = texture(sand_nor, uv).rgb;
	vec2 gx = dFdx(p);
	vec2 gy = dFdy(p);

	// 1) AI camera: next to the survey photos, the photo itself mirrored at the edge, fading out (unchanged)
	if (ai && d_out < 10.0 && n_photos > 0) {
		float k = 1.0 - smoothstep(0.0, 1.5 + 1.5 * vnoise(p * 0.3), d_out + 0.6 * vnoise(p * 1.7));
		unlit = photo_mirror(p, gx, gy) * k;
		alb *= 1.0 - k;
		spec *= 1.0 - k;
		nmap = mix(nmap, vec3(0.5, 0.5, 1.0), k);
	}
	// your view: next to the survey area the sand is matte and flat, like the lit photos it joins
	if (!ai) {
		float nf = 1.0 - smoothstep(3.0, 12.0, d_out);
		rough = mix(rough, 0.92, nf);
		spec = mix(spec, 0.3, nf);
		nmap = mix(nmap, vec3(0.5, 0.5, 1.0), nf);
	}

	// 2) wet sand close to the waterline, darker and shinier
	float wet = 1.0 - smoothstep(-0.5, 3.6 + vnoise(p * 0.5) * 0.6, s);
	alb *= mix(1.0, 0.62, wet);
	unlit *= mix(1.0, 0.7, wet);
	rough = mix(rough, 0.3, wet);

	// 3) swash: after each wave breaks, a thin sheet of water runs up the sand with a foamy edge, then slides back
	if (s > -0.6 && s < 3.8 && dist < 260.0) {
		float ph = fract(TIME * 0.16 + vnoise(vec2(wpos.x * 0.04, 1.3)) * 0.8);
		float runup = 2.1 + 1.0 * vnoise(vec2(wpos.x * 0.12, 7.1));
		float up = sin(clamp(ph / 0.32, 0.0, 1.0) * 1.5708);
		float front = runup * mix(up, 1.0 - smoothstep(0.32, 1.0, ph), step(0.32, ph));
		float f = front + (texture(foam_noise, vec2(wpos.x * 0.35, TIME * 0.02)).r - 0.5) * 0.6;
		float film = 1.0 - smoothstep(f - 0.15, f + 0.02, s);
		float lace = smoothstep(0.48, 0.66, texture(foam_noise, p * 2.1 + vec2(0.0, TIME * 0.04)).r * 0.55
			+ texture(foam_noise, p * 5.3 - vec2(TIME * 0.03, 0.0)).r * 0.45);
		float advancing = 1.0 - step(0.32, ph);
		float rim = smoothstep(f - 0.55, f - 0.05, s) * (1.0 - smoothstep(f - 0.05, f + 0.06, s));
		float foam = rim * mix(0.45, 1.0, advancing) * (0.55 + 0.45 * lace);
		foam += film * lace * 0.22;                       // foam left on the sheet as it slides back
		foam = clamp(foam, 0.0, 1.0) * (1.0 - smoothstep(150.0, 260.0, dist));
		// the water sheet: darker, a little sea-green, mirror-like
		alb = mix(alb, alb * vec3(0.72, 0.82, 0.84), film);
		unlit = mix(unlit, unlit * vec3(0.72, 0.82, 0.84), film);
		rough = mix(rough, 0.04, film);
		spec = mix(spec, 0.6, film);
		nmap = mix(nmap, vec3(0.5, 0.5, 1.0), film * 0.7);
		alb = mix(alb, vec3(0.92, 0.94, 0.94), foam);
		unlit *= 1.0 - foam;
		rough = mix(rough, 0.8, foam);
	}

	// 4) vegetation: green scrub on the hills and headlands, dry patches, dune tops a little green
	float veg = smoothstep(4.0, 14.0, wpos.y + (vnoise(p * 0.05) - 0.5) * 8.0);
	if (veg > 0.0) {
		float n1 = vnoise(p * 0.02);
		float n2 = vnoise(p * 0.11);
		vec3 green = mix(vec3(0.075, 0.14, 0.035), vec3(0.19, 0.25, 0.08), n1);
		green = mix(green, vec3(0.3, 0.27, 0.14), smoothstep(0.55, 0.8, n2) * 0.7);      // dry grass patches
		green *= 0.75 + 0.5 * vnoise(p * 0.6);
		alb = mix(alb, green, veg);
		rough = mix(rough, 0.9, veg);
		spec = mix(spec, 0.3, veg);
	}

	// 5) rock on steep slopes (cliffs, mountain crests)
	float rock = smoothstep(0.8, 0.58, wnrm.y);
	if (rock > 0.0) {
		vec3 bl = pow(abs(wnrm), vec3(4.0)); bl /= (bl.x + bl.y + bl.z);
		float sc = dist > 300.0 ? 0.02 : 0.12;
		vec3 r = texture(rock_alb, wpos.zy * sc).rgb * bl.x + texture(rock_alb, wpos.xz * sc).rgb * bl.y
			+ texture(rock_alb, wpos.xy * sc).rgb * bl.z;
		r *= rock_tint * (0.8 + 0.4 * vnoise(wpos.xy * 0.05 + wpos.zy * 0.05));
		alb = mix(alb, r, rock);
		rough = mix(rough, 0.85, rock);
		unlit *= 1.0 - rock;
	}

	ALBEDO = alb;
	EMISSION = unlit;
	ROUGHNESS = rough;
	SPECULAR = spec;
	NORMAL_MAP = nmap;
	NORMAL_MAP_DEPTH = 0.8;
}
"""


func _shore_params(mat: ShaderMaterial) -> void:
	mat.set_shader_parameter("shore_gap", SHORE_GAP)
	mat.set_shader_parameter("bay_center", BAY_CENTER)
	mat.set_shader_parameter("bay_half", BAY_HALF)
	mat.set_shader_parameter("bay_curve", BAY_CURVE)
	mat.set_shader_parameter("headland_max", HEADLAND_MAX)


func _build_terrain(photo_mean: Color, photo_tiles: Array) -> void:
	var step := 1.0 if quality == "desktop" else 1.4
	var cap := 10.0 if quality == "desktop" else 14.0
	var xs := _axis(-60.0, 90.0, -1600.0, 1630.0, step, 1.07, cap, [0.0, W])
	var zs := _axis(-25.0, 60.0, -340.0, 2300.0, step, 1.07, cap, [0.0, D])
	var mi := MeshInstance3D.new()
	mi.mesh = _grid_mesh(xs, zs, height)
	var mat := _shader_mat(TERRAIN_SHADER % (PHOTO_GLSL + SAND_GLSL))
	var alb_img := _img("sand/coast_sand_01_diff_1k.jpg")
	var tint := Vector3.ONE * TERRAIN_BRIGHTNESS
	if alb_img != null:
		var sm := _mean_color(alb_img)
		# match the shaded sand to the average colour of the real beach photos
		tint = Vector3(photo_mean.r / maxf(sm.r, 0.05), photo_mean.g / maxf(sm.g, 0.05), photo_mean.b / maxf(sm.b, 0.05)) * TERRAIN_BRIGHTNESS
		alb_img.generate_mipmaps()
		mat.set_shader_parameter("sand_alb", ImageTexture.create_from_image(alb_img))
	mat.set_shader_parameter("sand_nor", _tex("sand/coast_sand_01_nor_gl_1k.jpg"))
	mat.set_shader_parameter("sand_rough", _tex("sand/coast_sand_01_rough_1k.jpg"))
	mat.set_shader_parameter("rock_alb", _tex("rocks/textures/boulder_01_diff_1k.jpg"))
	mat.set_shader_parameter("tint", tint)
	mat.set_shader_parameter("rock_tint", Vector3(1.2, 1.0, 0.82))
	_set_photo_params(mat, photo_tiles)
	_look_params(mat)
	_sand_params(mat, photo_tiles)
	mat.set_shader_parameter("survey", Vector2(W, D))
	mat.set_shader_parameter("foam_noise", foam_tex)
	_shore_params(mat)
	mi.material_override = mat
	add_child(mi)


func _dark_line(img: Image, i: int, row: bool) -> bool:
	# true when a pixel row (or column) of the photo is black padding
	var n := img.get_width() if row else img.get_height()
	var s := 0.0
	for k in 48:
		var j := int((k + 0.5) * n / 48.0)
		var c := img.get_pixel(j, i) if row else img.get_pixel(i, j)
		s += maxf(c.r, maxf(c.g, c.b))
	return s / 48.0 < 0.05


func _set_photo_params(mat: ShaderMaterial, photo_tiles: Array) -> void:
	# the survey photos (the same textures main.gd shows: no extra memory) for the seamless edge
	if not photo_content_done:
		photo_content_done = true
		# some photo tiles have a few cm of black padding at the outer edge: find where the real picture ends
		var lo := Vector2(0, 0)
		var hi := Vector2(W, D)
		for t in photo_tiles:
			var r: Rect2 = t["rect"]
			var img: Image = (t["tex"] as Texture2D).get_image()
			if img == null:
				continue
			var w := img.get_width()
			var h := img.get_height()
			var mx := r.size.x / w
			var mz := r.size.y / h
			var n := 0
			if r.end.x >= W - 0.01:
				while n < w / 8 and _dark_line(img, w - 1 - n, false):
					n += 1
				hi.x = minf(hi.x, r.end.x - n * mx)
			n = 0
			if r.end.y >= D - 0.01:
				while n < h / 8 and _dark_line(img, h - 1 - n, true):
					n += 1
				hi.y = minf(hi.y, r.end.y - n * mz)
			n = 0
			if r.position.x <= 0.01:
				while n < w / 8 and _dark_line(img, n, false):
					n += 1
				lo.x = maxf(lo.x, r.position.x + n * mx)
			n = 0
			if r.position.y <= 0.01:
				while n < h / 8 and _dark_line(img, n, true):
					n += 1
				lo.y = maxf(lo.y, r.position.y + n * mz)
		photo_content = Vector4(lo.x, lo.y, hi.x, hi.y)
		print("survey photo content: x %.3f..%.3f m, z %.3f..%.3f m (black padding outside)" % [lo.x, hi.x, lo.y, hi.y])
	var texs := []
	var rects := PackedVector4Array()
	for t in photo_tiles:
		if texs.size() >= MAX_PHOTOS:
			push_warning("scenery: more than %d photo tiles, the edge blending uses the first %d" % [MAX_PHOTOS, MAX_PHOTOS])
			break
		var r: Rect2 = t["rect"]
		texs.append(t["tex"])
		rects.append(Vector4(r.position.x, r.position.y, r.size.x, r.size.y))
	while rects.size() < MAX_PHOTOS:
		rects.append(Vector4.ZERO)
	mat.set_shader_parameter("photos", texs)
	mat.set_shader_parameter("photo_rects", rects)
	mat.set_shader_parameter("n_photos", texs.size())
	mat.set_shader_parameter("content", photo_content)


func _calc_white_balance(photo_mean: Color) -> void:
	# gains (linear light) that turn the photos' average colour towards warm sand, keeping its brightness
	var m := photo_mean.srgb_to_linear()
	var t := SAND_TARGET.srgb_to_linear()
	var lm := maxf(0.2126 * m.r + 0.7152 * m.g + 0.0722 * m.b, 0.001)
	var lt := maxf(0.2126 * t.r + 0.7152 * t.g + 0.0722 * t.b, 0.001)
	var g := Vector3((t.r / lt) / maxf(m.r / lm, 0.01), (t.g / lt) / maxf(m.g / lm, 0.01), (t.b / lt) / maxf(m.b / lm, 0.01))
	look_wb = Vector3.ONE.lerp(g, WB_AMOUNT)
	print("sand look: photo mean %s -> white balance %s" % [photo_mean.to_html(false), look_wb])


func _look_params(mat: ShaderMaterial) -> void:
	mat.set_shader_parameter("wb", look_wb)
	mat.set_shader_parameter("sand_sat", SAND_SAT)
	mat.set_shader_parameter("bright", TERRAIN_BRIGHTNESS)


func _sand_params(mat: ShaderMaterial, photo_tiles: Array) -> void:
	if photo_tiles.is_empty():
		return
	mat.set_shader_parameter("ps_a", photo_tiles[0]["tex"])
	mat.set_shader_parameter("ps_b", photo_tiles[mini(3, photo_tiles.size() - 1)]["tex"])
	mat.set_shader_parameter("ps_size", (photo_tiles[0]["rect"] as Rect2).size)


var cutout_shader: Shader


func lit_cutout_material(tex: Texture2D) -> ShaderMaterial:
	# one shader for every litter cut-out (compiled once), one material per picture
	if cutout_shader == null:
		cutout_shader = Shader.new()
		cutout_shader.code = LIT_CUTOUT_SHADER % LOOK_GLSL
	var m := ShaderMaterial.new()
	m.shader = cutout_shader
	m.set_shader_parameter("tex", tex)
	_look_params(m)
	return m


func _build_lit_photos(photo_tiles: Array) -> void:
	for t in photo_tiles:
		var r: Rect2 = t["rect"]
		var mat := _shader_mat(LIT_PHOTO_SHADER % (LOOK_GLSL + SAND_GLSL))
		mat.set_shader_parameter("photo", t["tex"])
		mat.set_shader_parameter("content", photo_content)
		_look_params(mat)
		_sand_params(mat, photo_tiles)
		var mi := MeshInstance3D.new()
		var pm := PlaneMesh.new()
		pm.size = r.size
		mi.mesh = pm
		mi.material_override = mat
		mi.position = Vector3(r.position.x + r.size.x / 2.0, 0.0, r.position.y + r.size.y / 2.0)
		mi.layers = HUMAN_ONLY_LAYER
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		add_child(mi)


# ---------------------------------------------------------------------------------------- sea
const WATER_SHADER := """
shader_type spatial;
render_mode blend_mix, depth_draw_always, cull_back, specular_schlick_ggx;
uniform vec3 deep_col : source_color = vec3(0.01, 0.075, 0.22);
uniform vec3 mid_col : source_color = vec3(0.01, 0.27, 0.42);
uniform vec3 shallow_col : source_color = vec3(0.07, 0.6, 0.56);
uniform vec3 foam_col : source_color = vec3(0.93, 0.95, 0.95);
uniform sampler2D nmap_a : hint_normal, filter_linear_mipmap, repeat_enable;
uniform sampler2D nmap_b : hint_normal, filter_linear_mipmap, repeat_enable;
uniform sampler2D foam_noise : hint_default_white, filter_linear_mipmap, repeat_enable;
uniform sampler2D depth_tex : hint_depth_texture, filter_nearest;
uniform float shore_gap; uniform float bay_center; uniform float bay_half; uniform float bay_curve; uniform float headland_max;
varying vec3 wpos;
varying float shore_s;
varying float crest;

float shore_z(float x) { float d = max(abs(x - bay_center) - bay_half, 0.0); return max(-shore_gap - bay_curve * d * d, -headland_max); }

void wave(vec2 p, vec2 dir, float wl, float a, float spd, float t, inout float h, inout vec2 g) {
	float k = 6.2831853 / wl;
	float f = k * (dot(dir, p) - spd * t);
	h += a * sin(f);
	g += a * k * cos(f) * dir;
}

void vertex() {
	vec3 w = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	float s = w.z - shore_z(w.x);
	vec3 cam = INV_VIEW_MATRIX[3].xyz;
	// calm right at the beach, no small waves far away (too few vertices there)
	float fade = smoothstep(0.0, 14.0, -s) * (1.0 - smoothstep(120.0, 350.0, distance(w.xz, cam.xz)));
	float h = 0.0;
	vec2 g = vec2(0.0);
	// swell rolling in towards the beach (+z)
	wave(w.xz, normalize(vec2(0.15, 1.0)), 9.0, 0.10, 2.2, TIME, h, g);
	wave(w.xz, normalize(vec2(-0.35, 1.0)), 5.3, 0.05, 1.7, TIME, h, g);
	wave(w.xz, normalize(vec2(0.6, 1.0)), 3.1, 0.03, 1.3, TIME, h, g);
	wave(w.xz, normalize(vec2(-0.8, 0.6)), 1.7, 0.012, 1.0, TIME, h, g);
	VERTEX.y += h * fade;
	g *= fade;
	NORMAL = normalize(vec3(-g.x, 1.0, -g.y));
	wpos = w + vec3(0.0, h * fade, 0.0);
	shore_s = s;
	crest = h * fade;
}

void fragment() {
	vec2 uv = wpos.xz;
	vec3 n1 = texture(nmap_a, uv * 0.045 + vec2(0.010, 0.022) * TIME).rgb;
	vec3 n2 = texture(nmap_b, uv * 0.13 + vec2(-0.017, 0.013) * TIME).rgb;
	NORMAL_MAP = (n1 + n2) * 0.5;
	float dist = length(VERTEX);
	NORMAL_MAP_DEPTH = mix(0.9, 0.3, smoothstep(30.0, 400.0, dist));

	// how much water is between this point and the ground below (from the depth buffer)
	float raw = texture(depth_tex, SCREEN_UV).r;
	vec4 v = INV_PROJECTION_MATRIX * vec4(SCREEN_UV * 2.0 - 1.0, raw, 1.0);
	v.xyz /= v.w;
	vec3 bottom = (INV_VIEW_MATRIX * vec4(v.xyz, 1.0)).xyz;
	float depth = max(wpos.y - bottom.y, 0.0);
	float thick = max(length(v.xyz) - dist, 0.0);

	// turquoise over the sand, then blue, then deep navy far out
	vec3 col = mix(shallow_col, mid_col, 1.0 - exp(-depth * 0.6));
	col = mix(col, deep_col, smoothstep(2.0, 9.0, depth) * 0.85 + smoothstep(150.0, 900.0, dist) * 0.15);
	col += vec3(0.02, 0.07, 0.06) * clamp(crest * 6.0, 0.0, 1.0);      // light through the wave crests
	float alpha = clamp(1.0 - exp(-thick * 1.1), 0.0, 1.0);
	alpha = max(alpha, smoothstep(250.0, 600.0, dist));

	// foam: where the water gets very shallow (waterline, around rocks) and where waves break near the beach
	float fn = texture(foam_noise, uv * 0.35 + vec2(0.0, TIME * 0.05)).r;
	float fn2 = texture(foam_noise, uv * 1.1 - vec2(TIME * 0.03, 0.0)).r;
	float contact = (1.0 - smoothstep(0.0, 0.07 + 0.14 * fn2, depth)) * smoothstep(0.25, 0.55, fn + 0.2);
	float s = shore_s;
	float band = smoothstep(-24.0, -4.0, s) * (1.0 - smoothstep(-0.8, 0.3, s));
	float phase = fract(s / 7.0 - TIME * 0.16 + fn * 0.25);
	float line = smoothstep(0.0, 0.05, phase) * (1.0 - smoothstep(0.05, 0.3, phase));
	float breaking = band * line * smoothstep(0.28, 0.6, fn2);
	// the white water a breaking wave leaves behind, slowly breaking up into lace
	float trail = band * smoothstep(0.05, 0.25, phase) * (1.0 - smoothstep(0.25, 0.75, phase));
	trail *= smoothstep(0.5, 0.72, fn2 * 0.6 + fn * 0.5) * smoothstep(-12.0, -2.0, s);
	float foam = clamp(max(max(contact, breaking), trail * 0.8), 0.0, 1.0);

	// at grazing angles the water is mostly a mirror of the sky: less body colour there
	float fres = pow(1.0 - clamp(dot(NORMAL, VIEW), 0.0, 1.0), 4.0);
	col *= 1.0 - 0.5 * fres;
	ALBEDO = mix(col, foam_col, foam);
	ROUGHNESS = mix(0.03, 0.85, foam);
	SPECULAR = 0.5;
	METALLIC = 0.0;
	ALPHA = max(alpha, foam * 0.95);
}
"""


func _noise_tex(seed_: int, freq: float, size: int, normal: bool) -> NoiseTexture2D:
	var n := FastNoiseLite.new()
	n.seed = seed_
	n.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	n.frequency = freq
	n.fractal_octaves = 4
	var t := NoiseTexture2D.new()
	t.width = size
	t.height = size
	t.seamless = true
	t.as_normal_map = normal
	t.bump_strength = 6.0
	t.generate_mipmaps = true
	t.noise = n
	return t


func _build_sea() -> void:
	var step := 0.75 if quality == "desktop" else 1.1
	var xs := _axis(-40.0, 70.0, -3000.0, 3030.0, step, 1.1, 200.0)
	# the waterline is always at z <= -SHORE_GAP: under the beach strip the ground hides the rest
	var zs := _axis(-30.0, 0.0, -3000.0, 0.0, step, 1.1, 200.0)
	var mesh := _grid_mesh(xs, zs, func(_x: float, _z: float) -> float: return SEA_LEVEL)
	var mi := MeshInstance3D.new()
	mi.mesh = mesh
	var mat := _shader_mat(WATER_SHADER)
	var sz := 512 if quality == "desktop" else 256
	mat.set_shader_parameter("nmap_a", _noise_tex(21, 0.02, sz, true))
	mat.set_shader_parameter("nmap_b", _noise_tex(22, 0.035, sz, true))
	mat.set_shader_parameter("foam_noise", foam_tex)
	_shore_params(mat)
	mi.material_override = mat
	mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	add_child(mi)


# ---------------------------------------------------------------------------------------- beach grass
const GRASS_SHADER := """
shader_type spatial;
render_mode cull_disabled;
uniform vec3 base_col : source_color = vec3(0.24, 0.38, 0.13);
uniform vec3 tip_col : source_color = vec3(0.78, 0.76, 0.45);
varying float tint;
void vertex() {
	vec3 w = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	float sway = sin(TIME * 1.7 + w.x * 0.35 + w.z * 0.22) * 0.6 + sin(TIME * 3.3 + w.x * 1.7 + w.z) * 0.25;
	float k = UV.y * UV.y;
	VERTEX.x += sway * 0.09 * k;
	VERTEX.z += sway * 0.05 * k;
	tint = INSTANCE_CUSTOM.r;
}
void fragment() {
	vec3 c = mix(base_col, tip_col, UV.y) * (0.75 + 0.5 * tint);
	ALBEDO = c;
	ROUGHNESS = 0.85;
	BACKLIGHT = c * 0.5;
	if (!FRONT_FACING) { NORMAL = -NORMAL; }
}
"""


func _tuft_mesh() -> ArrayMesh:
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	var r := RandomNumberGenerator.new()
	r.seed = 7
	for b in 22:
		var ang := r.randf() * TAU
		var lean := r.randf_range(0.15, 0.5)
		var hgt := r.randf_range(0.5, 1.1)
		var wid := r.randf_range(0.02, 0.034)
		var base := Vector3(r.randf_range(-0.18, 0.18), -0.03, r.randf_range(-0.18, 0.18))
		var out := Vector3(cos(ang), 0.0, sin(ang))
		var side := Vector3(-out.z, 0.0, out.x) * wid
		var mid := base + out * lean * 0.35 * hgt + Vector3(0, hgt * 0.55, 0)
		var tip := base + out * lean * hgt + Vector3(0, hgt, 0)
		var nrm := (out * 0.35 + Vector3.UP).normalized()
		var pts := [base - side, base + side, mid - side * 0.6, mid + side * 0.6, tip]
		var vs := [0.0, 0.0, 0.55, 0.55, 1.0]
		for tri in [[0, 2, 1], [1, 2, 3], [2, 4, 3]]:
			for i in tri:
				st.set_normal(nrm)
				st.set_uv(Vector2(0.5, vs[i]))
				st.add_vertex(pts[i])
	return st.commit()


func _build_grass() -> void:
	var mat := _shader_mat(GRASS_SHADER)
	var tuft := _tuft_mesh()
	tuft.surface_set_material(0, mat)
	var cell := 40.0
	var cells := {}                    # Vector2i -> Array[Transform3D]
	for i in 160000:
		var x := rng.randf_range(-170.0, 200.0)
		var s := rng.randf_range(26.0, 170.0)
		var z := shore_z(x) + s
		if _in_survey(x, z, 3.0):
			continue
		# dense on the dunes, sparse on the upper beach, in clumps
		var want := smoothstep(28.0, 40.0, s) * 0.97 + 0.03
		want *= smoothstep(-0.25, 0.3, n_mask.get_noise_2d(x, z))
		want *= 1.0 - smoothstep(120.0, 170.0, s)
		if rng.randf() > want:
			continue
		var y := height(x, z)
		var slope: float = absf(height(x + 0.5, z) - y) + absf(height(x, z + 0.5) - y)
		if slope > 0.45:
			continue
		var sc := rng.randf_range(0.7, 1.35)
		var b := Basis(Vector3.UP, rng.randf() * TAU).scaled(Vector3(sc, sc * rng.randf_range(0.8, 1.2), sc))
		var key := Vector2i(floori(x / cell), floori(z / cell))
		if not cells.has(key):
			cells[key] = []
		cells[key].append(Transform3D(b, Vector3(x, y, z)))
	for key in cells:
		var list: Array = cells[key]
		var mm := MultiMesh.new()
		mm.transform_format = MultiMesh.TRANSFORM_3D
		mm.use_custom_data = true
		mm.mesh = tuft
		mm.instance_count = list.size()
		for i in list.size():
			mm.set_instance_transform(i, list[i])
			mm.set_instance_custom_data(i, Color(rng.randf(), 0, 0, 0))
		var mmi := MultiMeshInstance3D.new()
		mmi.multimesh = mm
		mmi.layers = HUMAN_ONLY_LAYER
		mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		mmi.visibility_range_end_margin = 10.0
		mmi.visibility_range_fade_mode = GeometryInstance3D.VISIBILITY_RANGE_FADE_SELF
		add_child(mmi)
		grass_chunks.append(mmi)
		grass_full[mm] = list.size()


# ---------------------------------------------------------------------------------------- sand fence
func _build_fence() -> void:
	var wood := StandardMaterial3D.new()
	wood.albedo_texture = _tex("driftwood/textures/dead_tree_trunk_02_diff_1k.jpg")
	wood.uv1_triplanar = true
	wood.uv1_scale = Vector3(2, 2, 2)
	wood.albedo_color = Color(0.85, 0.8, 0.72)
	wood.roughness = 0.9
	wood.vertex_color_use_as_albedo = true
	var picket := BoxMesh.new()
	picket.size = Vector3(0.035, 1.0, 0.012)
	picket.material = wood
	var post := BoxMesh.new()
	post.size = Vector3(0.07, 1.35, 0.07)
	post.material = wood
	var wire := BoxMesh.new()
	wire.size = Vector3(1.0, 0.012, 0.012)
	var wire_mat := StandardMaterial3D.new()
	wire_mat.albedo_color = Color(0.25, 0.23, 0.2)
	wire_mat.metallic = 0.6
	wire.material = wire_mat
	var pk: Array[Transform3D] = []
	var ps: Array[Transform3D] = []
	var ws: Array[Transform3D] = []
	var x := -55.0
	while x < 85.0:
		var seg := rng.randf_range(6.0, 16.0)
		var x_end: float = minf(x + seg, 85.0)
		var s_line := 30.0 + rng.randf_range(-0.6, 0.6)
		var px := x
		while px < x_end:
			var z := shore_z(px) + s_line
			var y := height(px, z)
			var hs := rng.randf_range(0.8, 1.05)
			var b := Basis(Vector3.RIGHT, rng.randf_range(-0.07, 0.07)) * Basis(Vector3.FORWARD, rng.randf_range(-0.05, 0.05))
			if rng.randf() > 0.04:      # a few pickets are missing
				pk.append(Transform3D(b.scaled(Vector3(1, hs, 1)), Vector3(px, y + 0.5 * hs - 0.12, z)))
			if px == x or fmod(px - x, 2.5) < 0.12:
				ps.append(Transform3D(Basis(Vector3.UP, rng.randf() * 0.3), Vector3(px, y + 0.55, z + 0.03)))
			px += 0.12
		# two wires along the segment
		var za := shore_z(x) + s_line
		var zb := shore_z(x_end) + s_line
		var a := Vector3(x, height(x, za), za)
		var c := Vector3(x_end, height(x_end, zb), zb)
		for hgt: float in [0.25, 0.7]:
			var mid := (a + c) / 2.0 + Vector3(0, hgt - 0.1, 0.01)
			var dir := c - a
			var b2 := Basis(Vector3.UP, -atan2(dir.z, dir.x)) * Basis(Vector3.BACK, atan2(dir.y, Vector2(dir.x, dir.z).length()))
			ws.append(Transform3D(b2.scaled(Vector3(dir.length(), 1, 1)), mid))
		x = x_end + rng.randf_range(1.5, 4.0)   # gaps = paths through the dunes
	for pair in [[picket, pk], [post, ps], [wire, ws]]:
		var mm := MultiMesh.new()
		mm.transform_format = MultiMesh.TRANSFORM_3D
		mm.use_colors = true
		mm.mesh = pair[0]
		var list: Array = pair[1]
		mm.instance_count = list.size()
		for i in list.size():
			mm.set_instance_transform(i, list[i])
			var g := rng.randf_range(0.75, 1.0)
			mm.set_instance_color(i, Color(g, g * 0.97, g * 0.93))
		var mmi := MultiMeshInstance3D.new()
		mmi.multimesh = mm
		mmi.layers = HUMAN_ONLY_LAYER
		add_child(mmi)


# ---------------------------------------------------------------------------------------- rocks + driftwood
func _load_model(rel: String) -> Mesh:
	var path := assets.path_join(rel)
	if not FileAccess.file_exists(path):
		push_warning("scenery: missing " + path)
		return null
	var doc := GLTFDocument.new()
	var st := GLTFState.new()
	if doc.append_from_file(path, st) != OK or st.get_meshes().is_empty():
		push_warning("scenery: cannot read " + path)
		return null
	var im: ImporterMesh = st.get_meshes()[0].mesh
	im.generate_lods(60.0, 25.0, [])          # simpler versions for far away (the full rock is 66k triangles)
	return im.get_mesh()


func _place(mesh: Mesh, pos: Vector3, scale_: float, sink: float) -> void:
	var mi := MeshInstance3D.new()
	mi.mesh = mesh
	var b := Basis(Vector3.UP, rng.randf() * TAU) * Basis(Vector3.RIGHT, rng.randf_range(-0.25, 0.25))
	mi.transform = Transform3D(b.scaled(Vector3(scale_ * rng.randf_range(0.85, 1.15), scale_ * rng.randf_range(0.7, 1.1),
		scale_ * rng.randf_range(0.85, 1.15))), Vector3(pos.x, height(pos.x, pos.z) - sink * scale_, pos.z))
	mi.layers = HUMAN_ONLY_LAYER
	add_child(mi)


func _build_rocks_and_driftwood() -> void:
	var rock := _load_model("rocks/boulder_01.gltf")
	if rock != null:
		# two small rocky outcrops running from the beach into the sea, left and right of the survey beach
		for c in [Vector2(-34.0, -5.0), Vector2(64.0, -6.0)]:
			for i in 10:
				var p := Vector2(c.x + rng.randf_range(-3.5, 3.5), c.y + rng.randf_range(-9.0, 6.0))
				_place(rock, Vector3(p.x, 0, p.y), rng.randf_range(1.0, 3.4), 0.3)
		# boulders at the foot of the cliffs, and sea stacks a little offshore
		for side: float in [-1.0, 1.0]:
			for i in 10:
				var x := BAY_CENTER + side * rng.randf_range(BAY_HALF + 25.0, BAY_HALF + 200.0)
				var z := shore_z(x) + rng.randf_range(-6.0, 3.0)
				_place(rock, Vector3(x, 0, z), rng.randf_range(3.0, 7.0), 0.35)
			for i in 3:
				var x := BAY_CENTER + side * rng.randf_range(BAY_HALF + 40.0, BAY_HALF + 120.0)
				var z := shore_z(x) - rng.randf_range(15.0, 40.0)
				_place(rock, Vector3(x, 0, z), rng.randf_range(5.0, 9.0), 0.2)
		# a few in the dunes
		for i in 6:
			var x := rng.randf_range(-60.0, 90.0)
			var z := shore_z(x) + rng.randf_range(38.0, 75.0)
			_place(rock, Vector3(x, 0, z), rng.randf_range(0.8, 2.0), 0.45)
	var log_mesh := _load_model("driftwood/dead_tree_trunk_02.gltf")
	if log_mesh != null:
		for p in [Vector2(-14.0, 9.0), Vector2(44.0, 12.0), Vector2(-24.0, 17.0), Vector2(53.0, 2.0), Vector2(8.0, 26.0)]:
			_place(log_mesh, Vector3(p.x, 0, p.y), rng.randf_range(0.45, 0.7), 0.15)


# ---------------------------------------------------------------------------------------- seagulls
const GULL_SHADER := """
shader_type spatial;
render_mode cull_disabled;
instance uniform float phase = 0.0;
void vertex() {
	// wings flap: the further from the body, the more they move
	float w = abs(VERTEX.x);
	VERTEX.y += sin(TIME * 7.0 + phase) * w * w * 0.9;
}
void fragment() {
	// white body, grey wings with dark tips
	float w = UV.x;
	vec3 c = mix(vec3(0.95), vec3(0.62, 0.64, 0.67), smoothstep(0.08, 0.2, w));
	c = mix(c, vec3(0.08), smoothstep(0.8, 0.92, w));
	ALBEDO = c;
	ROUGHNESS = 0.8;
	if (!FRONT_FACING) { NORMAL = -NORMAL; }
}
"""


func _gull_mesh() -> ArrayMesh:
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	# looking down -Z; UV.x = distance along the wing (0 body .. 1 tip)
	var pts := {
		"nose": Vector3(0, 0, -0.32), "tail": Vector3(0, 0, 0.3), "bl": Vector3(-0.07, 0, 0.0), "br": Vector3(0.07, 0, 0.0),
		"lf": Vector3(-0.06, 0, -0.08), "lb": Vector3(-0.06, 0, 0.08), "lm": Vector3(-0.42, 0.06, -0.02),
		"lt": Vector3(-0.78, -0.02, 0.1), "rf": Vector3(0.06, 0, -0.08), "rb": Vector3(0.06, 0, 0.08),
		"rm": Vector3(0.42, 0.06, -0.02), "rt": Vector3(0.78, -0.02, 0.1)}
	var tris := [["nose", "br", "bl"], ["bl", "br", "tail"], ["lf", "lm", "lb"], ["lm", "lt", "lb"],
		["rf", "rb", "rm"], ["rm", "rb", "rt"]]
	for t in tris:
		for k in t:
			var v: Vector3 = pts[k]
			st.set_normal(Vector3.UP)
			st.set_uv(Vector2(absf(v.x) / 0.78, 0))
			st.add_vertex(v)
	return st.commit()


func _build_gulls() -> void:
	var mesh := _gull_mesh()
	mesh.surface_set_material(0, _shader_mat(GULL_SHADER))
	for i in 7:
		var mi := MeshInstance3D.new()
		mi.mesh = mesh
		mi.layers = HUMAN_ONLY_LAYER
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		mi.set_instance_shader_parameter("phase", rng.randf() * TAU)
		add_child(mi)
		gulls.append({"node": mi, "center": Vector3(rng.randf_range(-20.0, 50.0), 0.0, rng.randf_range(-35.0, 10.0)),
			"radius": rng.randf_range(12.0, 35.0), "speed": rng.randf_range(0.2, 0.35) * (1.0 if rng.randf() < 0.5 else -1.0),
			"angle": rng.randf() * TAU, "height": rng.randf_range(12.0, 30.0)})


# ---------------------------------------------------------------------------------------- FPS readout + quality
func _build_perf_hud() -> void:
	var cl := CanvasLayer.new()
	add_child(cl)
	perf_label = Label.new()
	perf_label.add_theme_font_size_override("font_size", 15)
	perf_label.add_theme_color_override("font_color", Color.WHITE)
	perf_label.add_theme_color_override("font_shadow_color", Color(0, 0, 0, 0.9))
	perf_label.add_theme_constant_override("shadow_offset_x", 2)
	perf_label.add_theme_constant_override("shadow_offset_y", 2)
	perf_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	perf_label.anchor_left = 1.0
	perf_label.anchor_right = 1.0
	perf_label.anchor_top = 1.0
	perf_label.anchor_bottom = 1.0
	perf_label.offset_left = -520
	perf_label.offset_right = -16
	perf_label.offset_top = -52
	perf_label.offset_bottom = -8
	cl.add_child(perf_label)


func _process(delta: float) -> void:
	for g in gulls:
		g["angle"] += g["speed"] * delta
		var a: float = g["angle"]
		var c: Vector3 = g["center"]
		var r: float = g["radius"]
		var spd: float = g["speed"]
		var pos := Vector3(c.x + cos(a) * r, float(g["height"]) + sin(a * 2.3) * 1.5, c.z + sin(a) * r)
		var fwd := Vector3(-sin(a), 0.0, cos(a)) * signf(spd)
		var node: MeshInstance3D = g["node"]
		node.global_transform = Transform3D(Basis.looking_at(fwd, Vector3.UP) * Basis(Vector3.FORWARD, -0.35 * signf(spd)), pos)
	perf_t -= delta
	if perf_t > 0.0 or perf_label == null:
		return
	perf_t = 0.5
	perf_label.text = "%d FPS | Godot RAM %d MB | video memory %d MB\ngraphics: %s (G = switch laptop / desktop)" % [
		Engine.get_frames_per_second(), OS.get_static_memory_usage() / 1048576,
		Performance.get_monitor(Performance.RENDER_VIDEO_MEM_USED) / 1048576, quality.to_upper()]


func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and not event.echo and event.keycode == KEY_G:
		quality = "desktop" if quality == "laptop" else "laptop"
		apply_quality()


func apply_quality() -> void:
	# only the main window (chase camera) changes; the AI camera's own picture (SubViewport) never does
	var desk := quality == "desktop"
	var vp := get_viewport()
	vp.scaling_3d_mode = Viewport.SCALING_3D_MODE_BILINEAR if desk else Viewport.SCALING_3D_MODE_FSR
	vp.scaling_3d_scale = 1.0 if desk else 0.77
	vp.msaa_3d = Viewport.MSAA_4X if desk else Viewport.MSAA_DISABLED
	vp.screen_space_aa = Viewport.SCREEN_SPACE_AA_DISABLED if desk else Viewport.SCREEN_SPACE_AA_FXAA
	vp.mesh_lod_threshold = 1.0 if desk else 2.0
	env.ssao_enabled = desk
	env.glow_enabled = true              # cheap (small blurred copies of the screen); the laptop skips the widest ones
	for lvl in 7:
		env.set_glow_level(lvl, 1.0 if lvl in ([1, 2, 3, 4, 5] if desk else [1, 2, 3]) else 0.0)
	sky.radiance_size = Sky.RADIANCE_SIZE_256 if desk else Sky.RADIANCE_SIZE_128
	sun.directional_shadow_mode = DirectionalLight3D.SHADOW_PARALLEL_4_SPLITS if desk else DirectionalLight3D.SHADOW_PARALLEL_2_SPLITS
	sun.directional_shadow_max_distance = 150.0 if desk else 60.0
	RenderingServer.directional_shadow_atlas_set_size(4096 if desk else 2048, true)
	# soft shadow filtering: the laptop uses the cheapest soft filter (the survey photos receive shadows now)
	RenderingServer.directional_soft_shadow_filter_set_quality(
		RenderingServer.SHADOW_QUALITY_SOFT_LOW if desk else RenderingServer.SHADOW_QUALITY_SOFT_VERY_LOW)
	for mmi in grass_chunks:
		mmi.visibility_range_end = 170.0 if desk else 80.0
		var mm := mmi.multimesh
		mm.visible_instance_count = grass_full[mm] if desk else int(grass_full[mm] * 0.5)
