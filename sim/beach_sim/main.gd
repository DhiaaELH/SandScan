extends Node3D
## Beach litter drone simulation.
## Fly a drone over a virtual beach made from REAL drone photos (never-seen TEST split), the AI "brain"
## (tiny ESP32 model, emulated ESP32, real ESP32 over USB, or YOLO on the GPU) detects the litter live,
## and the simulation scores it automatically because it knows where every piece was placed.
##
## Start the brain server first:  python scripts/brain_server.py --brains "..."
## Keys: W/S/A/D move, R/F up/down, Q/E turn, 1-9 choose card, O next option of that card,
##       P autopilot survey on/off, Tab big AI view,
##       C camera survey/scenic, M markers on/off, N new beach, +/- autopilot speed, G graphics laptop/desktop,
##       H help, Esc quit
## Command line: -- --quality laptop|desktop (default: picked from the graphics card)
##               -- --beach jury   beach of never-seen GREENATHON test pictures (data/sim_assets_jury, for the final model)

const ASSETS_REL := "../../data/sim_assets/test"
const N_LITTER := 140
const CAM_FOV := 45.0            # degrees, square AI camera looking straight down
const AI_RES := 768              # pixels of the AI camera picture (sharp: tiles get SHRUNK to the model size, like in training)
const MATCH_RADIUS := 0.25       # metres: a detection this close to a real item counts as "found"
const VOTES_MIN := 2             # frames that must agree before a spot counts as litter
const HUMAN_ONLY_LAYER := 2     # markers + drone body: visible to us, invisible to the AI camera
const AI_ONLY_LAYER := 4        # the unshaded survey photos: only the AI camera renders them (you see a lit copy)
# display colours per class (outlines, labels): saturated and far apart, readable on light sand
const CLASS_COLORS := [Color("ffb340"), Color("c77dff"), Color("3ee07a"), Color("d6e2f0"),
	Color("ff5a36"), Color("3aa0ff"), Color("ff7eb6")]
const UI_PANEL := Color(0.055, 0.07, 0.095, 0.78)      # dark glass behind the HUD text
const UI_ACCENT := Color("4fe3ff")

var assets_dir := ""
var beach := {}                  # beach.json
var manifest := {}               # stickers list
var photo_tiles := []            # [{tex, rect}] the survey photos (scenery.gd blends the sand around them)
var litter := []                 # [{pos:Vector3, cls:int, name, seen, found, correct, node}]
var false_alarms := []           # [Vector3]
var candidates := []             # spots flagged by the AI, waiting for enough votes
var marker_root: Node3D
var litter_root: Node3D

var drone: Node3D
var rotors := []
var chase_cam: Camera3D
var ai_view: SubViewport
var ai_cam: Camera3D
var yaw := 0.0

# HUD
var hud: CanvasLayer
var ai_rect: TextureRect
var overlay: Control
var minimap: Control
var scenery: Node3D
var dbg: Control                 # debug panel (top left), F3 = full / compact
var dbg_full := true
var dbg_h := 120.0
var hist_resp := PackedFloat32Array()   # AI round trips, ms
var hist_ft := PackedFloat32Array()     # frame times, ms
var answer_t: Array[float] = []         # when the last answers arrived (answers per second)
var last_rtt := 0.0
# mouse camera: drag = orbit around what the camera looks at, wheel = zoom, middle click / double click = reset
var orbit_yaw := 0.0
var orbit_pitch := 0.0
var orbit_zoom := 1.0
var cam_snap := 0.0
var help_label: Label
var help_panel: PanelContainer
var ui_font: Font
var ui_bold: Font
var big_view := false
var show_markers := true
var cam_mode := 0                # 0 survey view (default), 1 scenic view; key C

# brain link
var tcp := StreamPeerTCP.new()
var brain_port := 5555           # command line: -- --port 5556
var connected := false
var waiting := false
var reply_len := -1
var brains := []                 # [{name, info, card, card_name}]
var brain_idx := 0
var card_ids := []               # cards in server order (keys 1..9); each card has 1+ options (key O)
var card_choice := {}            # card -> last chosen option index
var beach_seed := 0              # same seed = same litter layout (fair comparison between options)
var last_reply := {}
var capture_xform: Transform3D
var last_dets := []
var frames := 0

# what is DRAWN (display only; the score above still uses every detection of every answer)
const SHOW_MIN_SCORE := 0.35     # hide very unsure YOLO outlines on screen
const FADE_IN := 0.25
const FADE_OUT := 0.45
var shown := []                  # [{g: Vector3, poly: PackedVector3Array, cls, name, score, born, dead}]
var detect_mesh: MeshInstance3D  # the same outlines glowing on the beach (chase camera only)
var mark_mat: ShaderMaterial     # found / false-alarm markers on the beach (chase camera only)
var sent_t := 0.0

# autopilot
var autopilot := false
var waypoints: Array[Vector3] = []
var wp_i := 0
var ap_speed := 1.5

# demo mode (command line: -- --demo [--seconds 90] [--brain 2]): autopilot + screenshots, then quit
var demo := false
var demo_t := 0.0
var demo_len := 90.0
var demo_shot := 0
var film_big_at := -1.0          # -- --bigview-at T: big AI view from T seconds into the demo (video recording)
var film_script := ""            # -- --film-script pizero: a scripted flight for a video (see _film_step)
var film_t := -1.0
var film_done := {}
var film_alt := 5.0              # autopilot altitude (the film script flies the large grid detector higher)


func _ready() -> void:
	randomize()
	var rel := ASSETS_REL
	var ua := OS.get_cmdline_user_args()
	if ua.has("--beach") and ua.find("--beach") + 1 < ua.size():
		# -- --beach jury: the beach made of the GREENATHON test pictures the final model never saw
		rel = "../../data/sim_assets_%s/test" % ua[ua.find("--beach") + 1]
	assets_dir = ProjectSettings.globalize_path("res://").path_join(rel).simplify_path()
	beach = JSON.parse_string(FileAccess.get_file_as_string(assets_dir.path_join("beach/beach.json")))
	manifest = JSON.parse_string(FileAccess.get_file_as_string(assets_dir.path_join("manifest.json")))
	_build_beach()
	# sky, sun, sea, dunes, rocks... around the survey area (scenery.gd), + FPS readout and quality switch (G)
	scenery = preload("res://scenery.gd").new()
	add_child(scenery)
	scenery.build(beach, assets_dir, photo_tiles)
	scenery.perf_label.visible = false   # the debug panel shows it now
	_build_drone()
	_build_hud()
	beach_seed = randi()
	_fresh_beach()
	var a := OS.get_cmdline_user_args()
	if a.has("--port"):
		brain_port = int(a[a.find("--port") + 1])
	tcp.connect_to_host("127.0.0.1", brain_port)
	demo = a.has("--demo")
	if a.has("--film"):           # video recording: no keyboard help, no debug panel (its FPS and timings
		help_label.visible = false  # would show the slow frame-by-frame recording, not the real speed)
		dbg.visible = false
	if a.has("--film-script"):
		film_script = a[a.find("--film-script") + 1]
		help_label.visible = false
	if a.has("--bigview-at"):     # demo: switch to the big AI view after this many seconds
		film_big_at = float(a[a.find("--bigview-at") + 1])
	if a.has("--seconds"):
		demo_len = float(a[a.find("--seconds") + 1])
	if a.has("--brain"):
		brain_idx = int(a[a.find("--brain") + 1]) - 1


# ---------------------------------------------------------------------------------------- world
func _ai_environment() -> Environment:
	# The AI camera gets its OWN plain environment, whatever the chase camera's cinematic look is:
	# linear colours, no glow, fog, SSAO or colour grading. With the unshaded photos this means the AI
	# sees the sand and litter exactly as they were photographed.
	var env := Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color("b9d7f0")
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color("b9d7f0")
	env.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	env.tonemap_exposure = 1.0
	env.glow_enabled = false
	env.fog_enabled = false
	env.volumetric_fog_enabled = false
	env.ssao_enabled = false
	env.ssil_enabled = false
	env.ssr_enabled = false
	env.sdfgi_enabled = false
	env.adjustment_enabled = false
	return env


func _tex(path: String, mipmaps := true) -> ImageTexture:
	var img := Image.load_from_file(path)
	if img == null:
		push_error("cannot load " + path)
		return null
	if mipmaps:
		img.generate_mipmaps()
	return ImageTexture.create_from_image(img)


func _photo_material(tex: Texture2D, alpha := false) -> StandardMaterial3D:
	# unshaded = the camera sees the photo exactly as it was taken (no fake lighting on top)
	var m := StandardMaterial3D.new()
	m.albedo_texture = tex
	m.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	m.texture_filter = BaseMaterial3D.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS_ANISOTROPIC
	if alpha:
		m.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR
		m.alpha_scissor_threshold = 0.5
		m.cull_mode = BaseMaterial3D.CULL_DISABLED
	return m


func _build_beach() -> void:
	# the survey area: real photos, unshaded (the ground around it is in scenery.gd)
	for ch in beach["chunks"]:
		var tex := _tex(assets_dir.path_join("beach/" + ch["file"]))
		photo_tiles.append({"tex": tex, "rect": Rect2(ch["x_m"], ch["z_m"], ch["w_m"], ch["d_m"])})
		var mi := MeshInstance3D.new()
		var pm := PlaneMesh.new()
		pm.size = Vector2(ch["w_m"], ch["d_m"])
		mi.mesh = pm
		mi.material_override = _photo_material(tex)
		mi.position = Vector3(ch["x_m"] + ch["w_m"] / 2.0, 0.0, ch["z_m"] + ch["d_m"] / 2.0)
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		mi.layers = AI_ONLY_LAYER       # what the AI sees; scenery.gd shows you the same photos lit by the sun
		add_child(mi)


func _fresh_beach() -> void:
	# litter layout from beach_seed: the same seed rebuilds the same beach with a fresh score
	seed(beach_seed)
	_scatter_litter(N_LITTER)
	randomize()


func _scatter_litter(n: int) -> void:
	if litter_root:
		litter_root.queue_free()
	if marker_root:
		marker_root.queue_free()
	litter_root = Node3D.new()
	add_child(litter_root)
	marker_root = Node3D.new()
	add_child(marker_root)
	litter.clear()
	false_alarms.clear()
	candidates.clear()
	shown.clear()
	var items: Array = manifest["cutouts"].duplicate()
	items.shuffle()
	var placed := 0
	var W: float = beach["width_m"]
	var D: float = beach["depth_m"]
	for it in items:
		if placed >= n:
			break
		var pos := Vector3(randf_range(1.0, W - 1.0), 0.004 + placed * 0.00002, randf_range(1.5, D - 1.0))
		var ok := true
		for l in litter:   # keep items apart so each one is a separate target
			if (l["pos"] as Vector3).distance_to(pos) < 0.6:
				ok = false
				break
		if not ok:
			continue
		var tex := _tex(assets_dir.path_join(it["file"]))
		var mi := MeshInstance3D.new()
		var pm := PlaneMesh.new()
		pm.size = Vector2(it["w_m"], it["h_m"])
		mi.mesh = pm
		mi.material_override = _photo_material(tex, true)
		mi.position = pos
		mi.rotation.y = randf() * TAU
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		litter_root.add_child(mi)
		# you see a lit copy (sun, shadows, the sand's colour grade); the AI keeps this unshaded cut-out
		if scenery != null:
			mi.layers = AI_ONLY_LAYER
			var lit := MeshInstance3D.new()
			lit.mesh = pm
			lit.material_override = scenery.lit_cutout_material(tex)
			lit.transform = mi.transform
			lit.layers = HUMAN_ONLY_LAYER
			lit.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
			litter_root.add_child(lit)
		litter.append({"pos": Vector3(pos.x, 0, pos.z), "cls": int(it["cls"]), "name": it["name"],
			"radius": max(MATCH_RADIUS, 0.5 * max(float(it["w_m"]), float(it["h_m"])) + 0.1),
			"seen": false, "found": false, "correct": false, "marker": null})
		placed += 1


# ---------------------------------------------------------------------------------------- drone
func _mat(color: Color, metallic := 0.0, roughness := 0.5, coat := 0.0) -> StandardMaterial3D:
	var m := StandardMaterial3D.new()
	m.albedo_color = color
	m.metallic = metallic
	m.roughness = roughness
	if coat > 0.0:
		m.clearcoat_enabled = true
		m.clearcoat = coat
		m.clearcoat_roughness = 0.12
	return m


func _glow_mat(color: Color, energy: float) -> StandardMaterial3D:
	var m := _mat(color.darkened(0.3), 0.0, 0.3)
	m.emission_enabled = true
	m.emission = color
	m.emission_energy_multiplier = energy
	return m


func _part(mesh: Mesh, mat: Material, xf: Transform3D) -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	mi.mesh = mesh
	mi.material_override = mat
	mi.transform = xf
	drone.add_child(mi)
	return mi


func _sphere(r: float) -> SphereMesh:
	var s := SphereMesh.new()
	s.radius = r
	s.height = 2.0 * r
	s.radial_segments = 24
	s.rings = 12
	return s


func _cyl(r_top: float, r_bot: float, h: float, seg := 16) -> CylinderMesh:
	var c := CylinderMesh.new()
	c.top_radius = r_top
	c.bottom_radius = r_bot
	c.height = h
	c.radial_segments = seg
	c.rings = 1
	return c


func _beam(a: Vector3, b: Vector3) -> Transform3D:
	# transform that lays a Y-axis cylinder of height 1 from a to b
	var d := b - a
	var y := d.normalized()
	var x := y.cross(Vector3.UP if absf(y.y) < 0.99 else Vector3.RIGHT).normalized()
	var z := x.cross(y)
	return Transform3D(Basis(x, y * d.length(), z), (a + b) / 2.0)


const PROP_SHADER := """
shader_type spatial;
render_mode unshaded, blend_mix, cull_disabled, depth_draw_never, shadows_disabled;
// a spinning two-blade propeller seen as a motion-blurred disc
void fragment() {
	vec2 p = UV * 2.0 - 1.0;
	float r = length(p);
	float ang = atan(p.y, p.x) + TIME * 9.0;
	float blades = pow(abs(cos(ang)), 8.0);
	float a = (0.07 + 0.2 * blades) * smoothstep(1.0, 0.9, r) * smoothstep(0.12, 0.25, r);
	a += 0.18 * smoothstep(0.88, 0.95, r) * smoothstep(1.0, 0.95, r);      // blade tips: faint rim
	ALBEDO = vec3(0.06, 0.065, 0.075);
	ALPHA = a;
}
"""

func _build_drone() -> void:
	drone = Node3D.new()
	drone.position = Vector3(beach["width_m"] / 2.0, 5.0, beach["depth_m"] - 2.0)
	add_child(drone)
	# a small mapping quadcopter: glossy white shell, carbon arms, dark motors with an orange ring,
	# motion-blurred propellers, nav lights (green front, red back) and a camera gimbal under the nose
	var shell := _mat(Color("f2f4f7"), 0.0, 0.32, 0.6)
	var dark := _mat(Color("23262c"), 0.2, 0.45)
	var carbon := _mat(Color("15171b"), 0.35, 0.38)
	var metal := _mat(Color("3a3e45"), 0.85, 0.3)
	var accent := _mat(Color("ff7a1a"), 0.1, 0.35, 0.4)
	var glass := _mat(Color("05070c"), 0.0, 0.05, 1.0)
	_part(_sphere(0.5), shell, Transform3D(Basis.from_scale(Vector3(0.2, 0.075, 0.3)), Vector3(0, 0.012, 0)))
	_part(_sphere(0.5), dark, Transform3D(Basis.from_scale(Vector3(0.18, 0.06, 0.27)), Vector3(0, -0.012, 0)))
	_part(_sphere(0.5), dark, Transform3D(Basis.from_scale(Vector3(0.07, 0.03, 0.1)), Vector3(0, 0.045, 0.03)))  # top hatch
	_part(_cyl(0.004, 0.004, 1.0, 6), accent, _beam(Vector3(-0.098, 0.012, -0.02), Vector3(-0.098, 0.012, 0.09)))
	_part(_cyl(0.004, 0.004, 1.0, 6), accent, _beam(Vector3(0.098, 0.012, -0.02), Vector3(0.098, 0.012, 0.09)))
	var prop_mat := ShaderMaterial.new()
	prop_mat.shader = Shader.new()
	prop_mat.shader.code = PROP_SHADER
	var prop_mesh := PlaneMesh.new()
	prop_mesh.size = Vector2(0.24, 0.24)
	for sx in [-1.0, 1.0]:
		for sz in [-1.0, 1.0]:
			var m := Vector3(sx * 0.23, 0.0, sz * 0.23)
			_part(_cyl(0.011, 0.016, 1.0, 10), carbon, _beam(Vector3(sx * 0.05, 0.0, sz * 0.06), m))
			_part(_cyl(0.024, 0.026, 0.034), metal, Transform3D(Basis(), m + Vector3(0, 0.016, 0)))
			_part(_cyl(0.027, 0.027, 0.007), accent, Transform3D(Basis(), m + Vector3(0, 0.004, 0)))
			_part(_cyl(0.008, 0.008, 0.012, 8), dark, Transform3D(Basis(), m + Vector3(0, 0.038, 0)))   # prop hub
			var led_col := Color("2bff7a") if sz < 0.0 else Color("ff2a3a")
			_part(_sphere(0.008), _glow_mat(led_col, 6.0), Transform3D(Basis(), m + Vector3(0, -0.006, 0)))
			var prop := _part(prop_mesh, prop_mat, Transform3D(Basis(), m + Vector3(0, 0.043, 0)))
			prop.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
			rotors.append(prop)
			_part(_cyl(0.005, 0.005, 1.0, 6), carbon, _beam(Vector3(sx * 0.05, -0.02, sz * 0.07), Vector3(sx * 0.075, -0.085, sz * 0.07)))
		_part(_cyl(0.006, 0.006, 1.0, 8), carbon, _beam(Vector3(sx * 0.075, -0.085, -0.11), Vector3(sx * 0.075, -0.085, 0.11)))
	# gimbal + camera
	_part(_sphere(0.028), dark, Transform3D(Basis(), Vector3(0, -0.045, -0.105)))
	_part(_cyl(0.016, 0.016, 0.012, 16), glass, Transform3D(Basis(Vector3.RIGHT, PI / 2.0), Vector3(0, -0.047, -0.132)))
	_part(_sphere(0.006), _glow_mat(Color("4fe3ff"), 4.0), Transform3D(Basis(), Vector3(0, 0.05, 0.08)))   # status light
	for ch in drone.get_children():
		if ch is VisualInstance3D:
			ch.layers = HUMAN_ONLY_LAYER

	# AI camera: looks straight down, picture top = drone forward
	ai_view = SubViewport.new()
	ai_view.size = Vector2i(AI_RES, AI_RES)
	ai_view.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	add_child(ai_view)
	ai_cam = Camera3D.new()
	ai_cam.fov = CAM_FOV
	ai_cam.cull_mask = 1 | AI_ONLY_LAYER   # the AI only sees the beach photos, the litter and the ground (layer 1)
	ai_cam.environment = _ai_environment()
	ai_view.add_child(ai_cam)

	chase_cam = Camera3D.new()
	chase_cam.fov = 60
	chase_cam.current = true
	chase_cam.cull_mask = 0xFFFFF & ~AI_ONLY_LAYER
	add_child(chase_cam)


func _process(delta: float) -> void:
	if demo:
		_demo_step(delta)
	if film_script != "":
		_film_step(delta)
	_fly(delta)
	# AI camera follows the drone (its own viewport, so set the global transform directly)
	# (turn with the drone, then tilt 90 degrees down; no wobble: a gimbal keeps it level)
	ai_cam.global_transform = Transform3D(Basis(Vector3.UP, yaw) * Basis(Vector3.RIGHT, -PI / 2.0),
		drone.global_position + Vector3(0, -0.06, 0))
	# chase camera: C switches between the SURVEY view (looks down at the strip the AI is analysing, so the
	# detection outlines appear on the litter) and the SCENIC view (horizon, sea, mountains)
	var survey := cam_mode == 0
	var back := Basis(Vector3.UP, yaw) * (Vector3(0, 3.0, 5.5) if survey else Vector3(0, 2.2, 4.0))
	var look := Basis(Vector3.UP, yaw) * Vector3(0, 0, -2.5)
	var focus := Vector3(drone.global_position.x + look.x, 0.0, drone.global_position.z + look.z) if survey \
		else drone.global_position + Basis(Vector3.UP, yaw) * Vector3(0, -0.8, -4.0)
	var target := _orbit(focus, drone.global_position + back)
	cam_snap = maxf(cam_snap - delta, 0.0)        # follows the mouse quickly, the drone smoothly
	chase_cam.global_position = chase_cam.global_position.lerp(target, clampf(delta * (14.0 if cam_snap > 0.0 else 3.0), 0.0, 1.0))
	chase_cam.look_at(focus, Vector3.UP)
	hist_ft.append(delta * 1000.0)
	if hist_ft.size() > 120:
		hist_ft.remove_at(0)
	_brain_link()
	_update_detect_mesh()
	_update_hud()


func _orbit(focus: Vector3, base: Vector3) -> Vector3:
	# the mouse turns / tilts / zooms the camera around the point it looks at (no mouse input = the default view)
	var off := base - focus
	var r := maxf(off.length(), 0.001)
	var az := atan2(off.x, off.z) + orbit_yaw
	var el := clampf(asin(clampf(off.y / r, -1.0, 1.0)) + orbit_pitch, 0.06, 1.45)
	var pos := focus + Vector3(sin(az) * cos(el), sin(el), cos(az) * cos(el)) * r * orbit_zoom
	pos.y = maxf(pos.y, 0.35)
	return pos


func _reset_orbit() -> void:
	orbit_yaw = 0.0
	orbit_pitch = 0.0
	orbit_zoom = 1.0
	cam_snap = 0.6


func _fly(delta: float) -> void:
	var move := Vector3.ZERO
	var climb := 0.0
	# any flying key takes the controls back from the autopilot
	if autopilot and not demo:
		for key in [KEY_W, KEY_A, KEY_S, KEY_D, KEY_R, KEY_F, KEY_Q, KEY_E]:
			if Input.is_key_pressed(key):
				autopilot = false
				break
	if autopilot and wp_i < waypoints.size():
		var to := waypoints[wp_i] - drone.global_position
		if to.length() < 0.2:
			wp_i += 1
			if wp_i >= waypoints.size():
				autopilot = false
				_save_survey_report()
		elif _ap_hold():
			pass   # hover: the AI has not answered yet and the next picture would leave a gap
		else:
			var step: Vector3 = to.normalized() * min(ap_speed * delta, to.length())
			drone.global_position += step
			var want_yaw := atan2(-to.x, -to.z)
			yaw = lerp_angle(yaw, want_yaw, clamp(delta * 2.0, 0, 1))
		drone.rotation.y = yaw
		return
	var speed := 3.0 * (2.5 if Input.is_key_pressed(KEY_SHIFT) else 1.0)
	if Input.is_key_pressed(KEY_W): move.z -= 1
	if Input.is_key_pressed(KEY_S): move.z += 1
	if Input.is_key_pressed(KEY_A): move.x -= 1
	if Input.is_key_pressed(KEY_D): move.x += 1
	if Input.is_key_pressed(KEY_R): climb += 1
	if Input.is_key_pressed(KEY_F): climb -= 1
	if Input.is_key_pressed(KEY_Q): yaw += 1.2 * delta
	if Input.is_key_pressed(KEY_E): yaw -= 1.2 * delta
	drone.global_position += Basis(Vector3.UP, yaw) * move.normalized() * speed * delta
	drone.global_position.y = clamp(drone.global_position.y + climb * 1.5 * delta, 1.0, 25.0)
	drone.rotation = Vector3(move.z * 0.12, yaw, -move.x * 0.12)   # tilt like a real quadcopter


func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventMouseMotion:
		var mm := event as InputEventMouseMotion
		if mm.button_mask & (MOUSE_BUTTON_MASK_LEFT | MOUSE_BUTTON_MASK_RIGHT):
			orbit_yaw -= mm.relative.x * 0.006
			orbit_pitch = clampf(orbit_pitch + mm.relative.y * 0.005, -1.5, 1.5)
			cam_snap = 0.3
		return
	if event is InputEventMouseButton:
		var mb := event as InputEventMouseButton
		if not mb.pressed:
			return
		if mb.button_index == MOUSE_BUTTON_WHEEL_UP:
			orbit_zoom = maxf(orbit_zoom * 0.9, 0.3)
			cam_snap = 0.3
		elif mb.button_index == MOUSE_BUTTON_WHEEL_DOWN:
			orbit_zoom = minf(orbit_zoom * 1.1, 3.5)
			cam_snap = 0.3
		elif mb.button_index == MOUSE_BUTTON_MIDDLE or mb.double_click:
			_reset_orbit()
		return
	if not (event is InputEventKey and event.pressed and not event.echo):
		return
	var k: int = event.keycode
	# digits by key POSITION, so they also work on AZERTY keyboards (where 1..9 need Shift) and the numpad
	var digit := -1
	var pk: int = event.physical_keycode
	if pk >= KEY_1 and pk <= KEY_9:
		digit = pk - KEY_1
	elif k >= KEY_KP_1 and k <= KEY_KP_9:
		digit = k - KEY_KP_1
	elif k >= KEY_1 and k <= KEY_9:
		digit = k - KEY_1
	if digit >= 0:
		if digit < card_ids.size():
			var c: String = card_ids[digit]
			_select(card_choice.get(c, _options_of(c)[0]))
	elif k == KEY_O:
		if not brains.is_empty():
			var opts := _options_of(_card_of(brain_idx))
			_select(opts[(opts.find(brain_idx) + 1) % opts.size()])
	elif k == KEY_TAB:
		big_view = not big_view
		_layout_hud()
	elif k == KEY_C:
		cam_mode = 1 - cam_mode
	elif k == KEY_M:
		show_markers = not show_markers
		marker_root.visible = show_markers
	elif k == KEY_N:
		beach_seed = randi()
		_fresh_beach()
	elif k == KEY_P:
		if autopilot:
			autopilot = false
		else:
			_start_autopilot()
	elif k == KEY_EQUAL or k == KEY_KP_ADD:
		ap_speed = min(ap_speed + 0.5, 6.0)
	elif k == KEY_MINUS or k == KEY_KP_SUBTRACT:
		ap_speed = max(ap_speed - 0.5, 0.5)
	elif k == KEY_H:
		help_label.visible = not help_label.visible
	elif k == KEY_F3:
		dbg_full = not dbg_full
	elif k == KEY_ESCAPE:
		get_tree().quit()


func _start_autopilot() -> void:
	# "lawn-mower" survey at 5 m: parallel lanes that overlap a little, like a real mapping flight
	var alt := film_alt
	var footprint := 2.0 * alt * tan(deg_to_rad(CAM_FOV / 2.0))
	var lane := footprint * 0.85
	waypoints.clear()
	var W: float = beach["width_m"]
	var D: float = beach["depth_m"]
	var z := 1.0 + footprint / 2.0
	# start at the corner nearest to the drone (no long flight to the start, which is slow with chip cards)
	var left := drone.global_position.x < W / 2.0
	var lanes := []
	while z < D:
		lanes.append(z)
		z += lane
	if drone.global_position.z > D / 2.0:
		lanes.reverse()
	for lz in lanes:
		waypoints.append(Vector3(1.0 if left else W - 1.0, alt, lz))
		waypoints.append(Vector3(W - 1.0 if left else 1.0, alt, lz))
		left = not left
	wp_i = 0
	autopilot = true


func _ap_hold() -> bool:
	# Like a real mapping drone: keep flying while the AI works, but never move more than 40% of a
	# picture's width past the last picture before its answer is back. So every spot is in at least two
	# pictures (the voting needs 2). Fast cards never wait; slow cards (chips) take longer but see everything.
	if not (connected and waiting and sent_t > 0.0):
		return false
	var d := Vector2(ai_cam.global_position.x - capture_xform.origin.x,
		ai_cam.global_position.z - capture_xform.origin.z).length()
	return d > 0.4 * _footprint()


# ---------------------------------------------------------------------------------------- cards / options
func _card_of(i: int) -> String:
	return str(brains[i].get("card", brains[i]["name"]))


func _options_of(c: String) -> Array:
	var r := []
	for i in brains.size():
		if _card_of(i) == c:
			r.append(i)
	return r


func _rebuild_cards() -> void:
	card_ids.clear()
	for i in brains.size():
		if not card_ids.has(_card_of(i)):
			card_ids.append(_card_of(i))


func _select(i: int) -> void:
	# switch card/option; the same beach is rebuilt so every option starts with a fresh, comparable score
	if i == brain_idx or i < 0 or i >= brains.size():
		return
	brain_idx = i
	card_choice[_card_of(i)] = i
	last_reply = {}
	last_dets = []
	_fresh_beach()


# ---------------------------------------------------------------------------------------- brain link
func _footprint() -> float:
	return 2.0 * ai_cam.global_position.y * tan(deg_to_rad(CAM_FOV / 2.0))


func _brain_link() -> void:
	tcp.poll()
	var st := tcp.get_status()
	if st == StreamPeerTCP.STATUS_ERROR or st == StreamPeerTCP.STATUS_NONE:
		connected = false
		waiting = false
		if Engine.get_process_frames() % 120 == 0:
			tcp = StreamPeerTCP.new()
			tcp.connect_to_host("127.0.0.1", brain_port)
		return
	if st != StreamPeerTCP.STATUS_CONNECTED:
		return
	if not connected:
		connected = true
		_send({"cmd": "hello"}, PackedByteArray())
		waiting = true
		return
	if waiting:
		if reply_len < 0 and tcp.get_available_bytes() >= 4:
			reply_len = tcp.get_u32()
		if reply_len >= 0 and tcp.get_available_bytes() >= reply_len:
			var res := tcp.get_data(reply_len)
			reply_len = -1
			waiting = false
			var r = JSON.parse_string((res[1] as PackedByteArray).get_string_from_utf8())
			if r is Dictionary:
				if r.has("brains"):
					brains = r["brains"]
					brain_idx = clampi(brain_idx, 0, max(brains.size() - 1, 0))
					_rebuild_cards()
				else:
					last_reply = r
					last_dets = r.get("dets", [])
					last_rtt = (_now() - sent_t) * 1000.0
					hist_resp.append(last_rtt)
					if hist_resp.size() > 60:
						hist_resp.remove_at(0)
					answer_t.append(_now())
					while answer_t.size() > 0 and _now() - answer_t[0] > 10.0:
						answer_t.pop_front()
					_score(last_dets, capture_xform)
					_show_dets(last_dets, capture_xform)
					frames += 1
		return
	if brains.is_empty():
		return
	# send the next picture
	var img := ai_view.get_texture().get_image()
	img.convert(Image.FORMAT_RGB8)
	capture_xform = ai_cam.global_transform
	var hdr := {"cmd": "infer", "w": img.get_width(), "h": img.get_height(),
		"footprint_m": _footprint(), "brain": brains[brain_idx]["name"]}
	_send(hdr, img.get_data())
	waiting = true
	sent_t = _now()


func _send(hdr: Dictionary, payload: PackedByteArray) -> void:
	var h := JSON.stringify(hdr).to_utf8_buffer()
	tcp.put_u32(h.size())
	tcp.put_data(h)
	if payload.size() > 0:
		tcp.put_data(payload)


func _pixel_to_ground(u: float, v: float, xf: Transform3D) -> Vector3:
	var t := tan(deg_to_rad(CAM_FOV / 2.0))
	var dir := xf.basis * Vector3((2.0 * u - 1.0) * t, -(2.0 * v - 1.0) * t, -1.0)
	var s := -xf.origin.y / dir.y
	return xf.origin + dir * s


func _ground_to_pixel(p: Vector3, xf: Transform3D) -> Vector2:
	var c := xf.affine_inverse() * p
	if c.z >= 0:
		return Vector2(-1, -1)
	var t := tan(deg_to_rad(CAM_FOV / 2.0))
	return Vector2(0.5 + 0.5 * (c.x / -c.z) / t, 0.5 - 0.5 * (c.y / -c.z) / t)


func _in_view(p: Vector3, xf: Transform3D) -> bool:
	var uv := _ground_to_pixel(p, xf)
	return uv.x > 0.04 and uv.x < 0.96 and uv.y > 0.04 and uv.y < 0.96


func _score(dets: Array, xf: Transform3D) -> void:
	# Multi-frame voting, like real survey software: a spot becomes "litter" only when the AI flags it in
	# at least VOTES_MIN frames AND in at least half of the frames where that spot was in view.
	# The material is the majority vote over all those frames.
	for l in litter:
		if _in_view(l["pos"], xf):
			l["seen"] = true
	for cand in candidates:
		if _in_view(cand["pos"], xf):
			cand["views"] += 1
	for d in dets:
		var g := _pixel_to_ground(d["x"], d["y"], xf)
		g.y = 0
		if not _in_survey_area(g):
			continue
		var hit = null
		for cand in candidates:
			if (cand["pos"] as Vector3).distance_to(g) < 0.3:
				hit = cand
				break
		if hit == null:
			hit = {"pos": g, "votes": 0, "views": 1, "cls_votes": [0, 0, 0, 0, 0, 0, 0], "confirmed": false,
				"gt": null}
			candidates.append(hit)
		hit["votes"] += 1
		hit["cls_votes"][int(d["cls"])] += 1
		hit["pos"] = (hit["pos"] as Vector3).lerp(g, 1.0 / hit["votes"])
	for cand in candidates:
		if not cand["confirmed"] and cand["votes"] >= VOTES_MIN and cand["votes"] * 2 >= cand["views"]:
			_confirm(cand)
		elif cand["confirmed"] and cand["gt"] != null:      # material may change with more votes
			var l: Dictionary = cand["gt"]
			l["correct"] = _majority(cand) == l["cls"]
			_color_ring(l)


func _in_survey_area(g: Vector3) -> bool:
	# the beach rectangle (sand). Detections over the sea or outside the mapped beach are not scored.
	return g.x > 0.3 and g.x < float(beach["width_m"]) - 0.3 and g.z > 0.3 and g.z < float(beach["depth_m"]) - 0.3


func _majority(cand: Dictionary) -> int:
	var best := 0
	for c in range(7):
		if cand["cls_votes"][c] > cand["cls_votes"][best]:
			best = c
	return best


func _confirm(cand: Dictionary) -> void:
	cand["confirmed"] = true
	var best = null
	var bd := 1e9
	for l in litter:
		var dd := (l["pos"] as Vector3).distance_to(cand["pos"])
		if dd < float(l["radius"]) and dd < bd:      # anywhere on the item counts (big planks, bags...)
			bd = dd
			best = l
	if best != null and best["found"]:
		return                                        # second blob on an already-found item: not a false alarm
	if best != null:
		cand["gt"] = best
		best["found"] = true
		best["seen"] = true     # found at the picture edge: it was seen too (keeps recall <= 100 %)
		best["correct"] = _majority(cand) == best["cls"]
		_add_ring(best)
	else:
		var g: Vector3 = cand["pos"]
		false_alarms.append(g)
		var x := _marker(Vector3(g.x, 0.02, g.z), 0.34, 1.0)
		x.set_instance_shader_parameter("tint", Color("ff3048"))


const MARK_SHADER := """
shader_type spatial;
render_mode unshaded, blend_mix, cull_disabled, depth_draw_never, shadows_disabled, fog_disabled;
instance uniform vec4 tint : source_color = vec4(0.2, 1.0, 0.4, 1.0);
instance uniform float shape = 0.0;          // 0 = ring (litter found), 1 = cross (false alarm)
void fragment() {
	vec2 p = UV * 2.0 - 1.0;
	float r = length(p);
	float core;
	float edge;
	float fill = 0.0;
	if (shape < 0.5) {
		float d = abs(r - 0.8);
		core = 1.0 - smoothstep(0.045, 0.075, d);
		edge = 1.0 - smoothstep(0.075, 0.17, d);
		fill = (1.0 - smoothstep(0.6, 0.76, r)) * 0.13;
		// four ticks pointing inwards, like a target reticle
		vec2 q = abs(p);
		float tick = step(min(q.x, q.y), 0.035) * step(0.55, max(q.x, q.y)) * step(max(q.x, q.y), 0.75);
		core = max(core, tick);
	} else {
		vec2 q = abs(mat2(vec2(0.7071, 0.7071), vec2(-0.7071, 0.7071)) * p);
		float bar = min(q.x, q.y);
		float len = max(q.x, q.y);
		core = (1.0 - smoothstep(0.09, 0.14, bar)) * (1.0 - smoothstep(0.66, 0.72, len));
		edge = (1.0 - smoothstep(0.14, 0.3, bar)) * (1.0 - smoothstep(0.72, 0.9, len));
	}
	ALBEDO = mix(vec3(0.0), tint.rgb * 1.35, core);
	ALPHA = max(max(core, edge * 0.5), fill) * tint.a;
}
"""


func _marker(pos: Vector3, size: float, shape: float) -> MeshInstance3D:
	# a flat marker on the sand (chase camera only), popping in like a lock-on
	if mark_mat == null:
		mark_mat = ShaderMaterial.new()
		mark_mat.shader = Shader.new()
		mark_mat.shader.code = MARK_SHADER
		mark_mat.render_priority = 8
	var mi := MeshInstance3D.new()
	var pm := PlaneMesh.new()
	pm.size = Vector2(size, size)
	mi.mesh = pm
	mi.material_override = mark_mat
	mi.position = pos
	mi.layers = HUMAN_ONLY_LAYER
	mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	mi.set_instance_shader_parameter("shape", shape)
	mi.scale = Vector3.ONE * 1.8
	marker_root.add_child(mi)
	mi.create_tween().tween_property(mi, "scale", Vector3.ONE, 0.35).set_trans(Tween.TRANS_BACK).set_ease(Tween.EASE_OUT)
	return mi


func _add_ring(l: Dictionary) -> void:
	l["marker"] = _marker(l["pos"] + Vector3(0, 0.025, 0), 0.64, 0.0)
	_color_ring(l)


func _color_ring(l: Dictionary) -> void:
	(l["marker"] as MeshInstance3D).set_instance_shader_parameter("tint", Color("2bff88") if l["correct"] else Color("ffb020"))


# ---------------------------------------------------------------------------------------- HUD
func _sysfont(weight: int) -> SystemFont:
	var f := SystemFont.new()
	f.font_names = PackedStringArray(["Segoe UI", "Inter", "Roboto", "Noto Sans", "DejaVu Sans", "Arial", "sans-serif"])
	f.font_weight = weight
	f.subpixel_positioning = TextServer.SUBPIXEL_POSITIONING_AUTO
	return f


func _panel_style(bg: Color, radius := 10, pad := 12.0) -> StyleBoxFlat:
	var sb := StyleBoxFlat.new()
	sb.bg_color = bg
	sb.set_corner_radius_all(radius)
	sb.border_color = Color(1, 1, 1, 0.09)
	sb.set_border_width_all(1)
	sb.content_margin_left = pad
	sb.content_margin_right = pad
	sb.content_margin_top = pad * 0.75
	sb.content_margin_bottom = pad * 0.75
	sb.anti_aliasing = true
	return sb


func _panel(child: Control) -> PanelContainer:
	var p := PanelContainer.new()
	p.mouse_filter = Control.MOUSE_FILTER_IGNORE
	p.add_theme_stylebox_override("panel", _panel_style(UI_PANEL))
	p.add_child(child)
	hud.add_child(p)
	return p


func _build_hud() -> void:
	# one clean UI font for every label of the window (scenery.gd's FPS readout included)
	ui_font = _sysfont(400)
	ui_bold = _sysfont(650)
	var th := Theme.new()
	th.default_font = ui_font
	th.default_font_size = 15
	get_tree().root.theme = th
	hud = CanvasLayer.new()
	add_child(hud)
	ai_rect = TextureRect.new()
	ai_rect.texture = ai_view.get_texture()
	ai_rect.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	ai_rect.stretch_mode = TextureRect.STRETCH_SCALE
	hud.add_child(ai_rect)
	overlay = Control.new()
	overlay.mouse_filter = Control.MOUSE_FILTER_IGNORE
	overlay.clip_contents = true
	overlay.draw.connect(_draw_overlay)
	hud.add_child(overlay)
	minimap = Control.new()
	minimap.mouse_filter = Control.MOUSE_FILTER_IGNORE
	minimap.draw.connect(_draw_minimap)
	hud.add_child(minimap)
	dbg = Control.new()
	dbg.mouse_filter = Control.MOUSE_FILTER_IGNORE
	dbg.draw.connect(_draw_debug)
	hud.add_child(dbg)
	help_label = _label(13)
	help_label.add_theme_color_override("font_color", Color(0.85, 0.89, 0.94))
	help_label.text = "W/S/A/D move   R/F up/down   Q/E turn   Shift fast   |   Mouse: drag = turn camera, wheel = zoom, middle click = reset\n1-9 choose card   O next option of this card (same beach, fresh score)\nP autopilot on/off (or any flying key)   +/- autopilot speed\nTab big AI view   C camera survey/scenic   M markers   N new beach   G graphics laptop/desktop   F3 debug full/compact   H help   Esc quit"
	help_panel = _panel(help_label)
	# full screen / resized window: the HUD scales with the window (project stretch mode canvas_items) and is laid out again
	get_viewport().size_changed.connect(_layout_hud)
	help_label.visibility_changed.connect(func() -> void: help_panel.visible = help_label.visible)
	_layout_hud()


func _label(size: int) -> Label:
	var l := Label.new()
	l.add_theme_font_size_override("font_size", size)
	l.add_theme_color_override("font_color", Color(0.94, 0.96, 0.98))
	l.add_theme_color_override("font_shadow_color", Color(0, 0, 0, 0.45))
	l.add_theme_constant_override("shadow_offset_x", 1)
	l.add_theme_constant_override("shadow_offset_y", 1)
	l.add_theme_constant_override("line_spacing", 2)
	return l


func _layout_hud() -> void:
	var vs := get_viewport().get_visible_rect().size
	var s := 860.0 if big_view else 400.0
	ai_rect.position = Vector2(vs.x - s - 16, 16)
	ai_rect.size = Vector2(s, s)
	overlay.position = ai_rect.position
	overlay.size = ai_rect.size
	minimap.size = Vector2(340, 236)
	minimap.position = Vector2(16, vs.y - 252)
	dbg.position = Vector2(16, 16)
	help_panel.reset_size()
	help_panel.position = Vector2(372, vs.y - 16 - help_panel.size.y)


func _now() -> float:
	return Time.get_ticks_msec() / 1000.0


func _show_dets(dets: Array, xf: Transform3D) -> void:
	# Pin every detection of this answer to the BEACH (ground coordinates), so its outline stays on the
	# litter while the drone keeps flying during the next (slow) answer. The previous answer fades out.
	var now := _now()
	var keep := []
	for e in shown:
		if e["dead"] < 0.0:
			e["dead"] = now
		if now - float(e["dead"]) < FADE_OUT:
			keep.append(e)
	shown = keep
	for d in dets:
		var sc := float(d.get("score", -1.0))
		if sc >= 0.0 and sc < SHOW_MIN_SCORE:
			continue
		var g := _pixel_to_ground(d["x"], d["y"], xf)
		g.y = 0
		if not _in_survey_area(g):
			continue
		var poly := PackedVector3Array()
		for q in d.get("poly", []):
			var pg := _pixel_to_ground(float(q[0]), float(q[1]), xf)
			poly.append(Vector3(pg.x, 0, pg.z))
		shown.append({"g": g, "poly": poly, "cls": int(d["cls"]), "name": str(d["name"]), "score": sc,
			"born": now, "dead": -1.0})


func _alpha(e: Dictionary, now: float) -> float:
	var a := clampf((now - float(e["born"])) / FADE_IN, 0.0, 1.0)
	if e["dead"] >= 0.0:
		a *= clampf(1.0 - (now - float(e["dead"])) / FADE_OUT, 0.0, 1.0)
	return a


func _ring(center: Vector3, r: float, n: int = 28) -> PackedVector3Array:
	var pts := PackedVector3Array()
	for i in n:
		var t := TAU * i / n
		pts.append(center + Vector3(cos(t) * r, 0, sin(t) * r))
	return pts


const OUTLINE_SHADER := """
shader_type spatial;
render_mode unshaded, blend_mix, cull_disabled, depth_draw_never, shadows_disabled, fog_disabled;
// UV.y < -0.5: the see-through fill;  -0.5..0.5: the line on the sand (UV.x = across);  >= 1: the light curtain
uniform float boost = 1.6;
void fragment() {
	vec4 c = COLOR;
	vec3 col = c.rgb * boost;
	float a;
	if (UV.y < -0.5) {
		a = 0.13;
	} else if (UV.y < 0.5) {
		// bright core with a soft dark edge: readable on light sand, crisp from any distance
		float u = abs(UV.x * 2.0 - 1.0);
		float core = 1.0 - smoothstep(0.26, 0.4, u);
		float edge = 1.0 - smoothstep(0.4, 1.0, u);
		col = mix(vec3(0.0), col, core);
		a = max(core, edge * 0.5);
	} else {
		// a thin curtain of light rising from the outline, with a scan band sweeping up
		float t = clamp(UV.y - 1.0, 0.0, 1.0);
		float band = 1.0 - smoothstep(0.0, 0.08, abs(t - fract(TIME * 0.65)));
		a = (1.0 - t) * (1.0 - t) * 0.28 + band * (1.0 - t) * 0.4;
	}
	ALBEDO = col;
	ALPHA = clamp(a, 0.0, 1.0) * c.a;
}
"""
const LOCK_TIME := 0.35          # seconds of the lock-on animation of a new outline
const LINE_HALF := 0.03          # metres: half width of the outline on the sand
const CURTAIN := 0.12            # metres: height of the light curtain


func _lock(e: Dictionary, now: float) -> float:
	# 1 -> 0 over LOCK_TIME after a detection appears (ease out): outlines snap in from a little larger
	var t := clampf((now - float(e["born"])) / LOCK_TIME, 0.0, 1.0)
	return pow(1.0 - t, 3.0)


func _outline_pts(e: Dictionary, now: float) -> PackedVector3Array:
	var pv: PackedVector3Array = e["poly"]
	var pts: PackedVector3Array = pv if pv.size() >= 3 else _ring(e["g"], 0.17)
	var k := 1.0 + 0.35 * _lock(e, now)
	if k == 1.0:
		return pts
	var c: Vector3 = e["g"]
	var out := PackedVector3Array()
	out.resize(pts.size())
	for i in pts.size():
		out[i] = c + (pts[i] - c) * k
	return out


func _update_detect_mesh() -> void:
	# the same outlines glowing on the beach, for the chase camera (never seen by the AI camera)
	if detect_mesh == null:
		detect_mesh = MeshInstance3D.new()
		detect_mesh.mesh = ImmediateMesh.new()
		var m := ShaderMaterial.new()
		m.shader = Shader.new()
		m.shader.code = OUTLINE_SHADER
		m.render_priority = 10       # drawn after the (see-through) litter and beach photos, so never hidden by them
		detect_mesh.material_override = m
		detect_mesh.layers = HUMAN_ONLY_LAYER
		detect_mesh.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		add_child(detect_mesh)
	var im := detect_mesh.mesh as ImmediateMesh
	im.clear_surfaces()
	var now := _now()
	var started := false
	var lift := Vector3(0, 0.012, 0)
	var up := Vector3(0, CURTAIN, 0)
	for e in shown:
		var a := _alpha(e, now)
		if a <= 0.01:
			continue
		var pts := _outline_pts(e, now)
		var n := pts.size()
		if n < 3:
			continue
		if not started:
			im.surface_begin(Mesh.PRIMITIVE_TRIANGLES)
			started = true
		var col: Color = Color(CLASS_COLORS[e["cls"]], a).srgb_to_linear()
		col.a = a
		im.surface_set_color(col)
		# mitred offsets, so the corners of the line join cleanly
		var off := PackedVector3Array()
		off.resize(n)
		for i in n:
			var p_prev: Vector3 = pts[(i - 1 + n) % n]
			var p_next: Vector3 = pts[(i + 1) % n]
			var n0 := (pts[i] - p_prev).cross(Vector3.UP).normalized()
			var n1 := (p_next - pts[i]).cross(Vector3.UP).normalized()
			var mid := (n0 + n1).normalized()
			if mid == Vector3.ZERO:
				mid = n1
			off[i] = mid * (LINE_HALF / maxf(mid.dot(n1), 0.35))
		# see-through fill
		var flat := PackedVector2Array()
		for p in pts:
			flat.append(Vector2(p.x, p.z))
		var tris := Geometry2D.triangulate_polygon(flat)
		im.surface_set_uv(Vector2(0.5, -1.0))
		for t in tris:
			im.surface_add_vertex(pts[t] + lift * 0.8)
		for i in n:
			var j := (i + 1) % n
			var p0: Vector3 = pts[i] + lift
			var p1: Vector3 = pts[j] + lift
			# line on the sand
			for v in [[p0 - off[i], 0.0], [p0 + off[i], 1.0], [p1 + off[j], 1.0],
					[p0 - off[i], 0.0], [p1 + off[j], 1.0], [p1 - off[j], 0.0]]:
				im.surface_set_uv(Vector2(v[1], 0.0))
				im.surface_add_vertex(v[0])
			# light curtain
			for v in [[p0, 1.0], [p1, 1.0], [p1 + up, 2.0], [p0, 1.0], [p1 + up, 2.0], [p0 + up, 2.0]]:
				im.surface_set_uv(Vector2(0.5, v[1]))
				im.surface_add_vertex(v[0])
	if started:
		im.surface_end()


func _chip(rect: Rect2, bg: Color, radius := 5) -> void:
	var sb := StyleBoxFlat.new()
	sb.bg_color = bg
	sb.set_corner_radius_all(radius)
	sb.anti_aliasing = true
	overlay.draw_style_box(sb, rect)


func _vignette(s: Vector2) -> void:
	# darker edges, like a real camera feed: keeps the HUD readable and the centre in focus
	var w := s.x * 0.16
	var dark := Color(0, 0, 0, 0.32)
	var clear := Color(0, 0, 0, 0)
	var o := [Vector2.ZERO, Vector2(s.x, 0), s, Vector2(0, s.y)]
	var i := [Vector2(w, w), Vector2(s.x - w, w), s - Vector2(w, w), Vector2(w, s.y - w)]
	for k in 4:
		var k2 := (k + 1) % 4
		overlay.draw_polygon(PackedVector2Array([o[k], o[k2], i[k2], i[k]]),
			PackedColorArray([dark, dark, clear, clear]))


func _draw_overlay() -> void:
	# Professional detection view: outlines pinned to the beach, confidence chips, lock-on animation,
	# fade in/out, and a scan line while the AI works on the next picture.
	var s := overlay.size
	var now := _now()
	var xf := ai_cam.global_transform
	var n_vis := 0
	var chips: Array[Rect2] = []     # label chips already drawn: new ones move aside instead of overlapping
	_vignette(s)
	for e in shown:
		var a := _alpha(e, now)
		if a <= 0.01:
			continue
		var c: Color = CLASS_COLORS[e["cls"]]
		var poly: PackedVector3Array = e["poly"]
		var pts := PackedVector2Array()
		for q in _outline_pts(e, now):
			pts.append(_ground_to_pixel(q, xf) * s)
		var bb := Rect2(pts[0], Vector2.ZERO)
		for p in pts:
			bb = bb.expand(p)
		if not Rect2(Vector2.ZERO, s).intersects(bb):
			continue
		if e["dead"] < 0.0:
			n_vis += 1
		if poly.size() >= 3 and not Geometry2D.triangulate_polygon(pts).is_empty():
			overlay.draw_colored_polygon(pts, Color(c, 0.2 * a))     # see-through fill
		var closed := pts.duplicate()
		closed.append(pts[0])
		overlay.draw_polyline(closed, Color(0, 0, 0, 0.5 * a), 4.0, true)    # dark halo: readable on bright sand
		overlay.draw_polyline(closed, Color(c, a), 1.8, true)
		# corner brackets around the object, closing in when it is first detected
		var lock := _lock(e, now)
		var g := bb.grow(5.0 + 16.0 * lock)
		var k := minf(12.0, minf(g.size.x, g.size.y) * 0.3)
		var bc := Color(c.lightened(0.35), a * (1.0 - 0.4 * lock))
		for corner in [[g.position, Vector2(1, 1)], [Vector2(g.end.x, g.position.y), Vector2(-1, 1)],
				[Vector2(g.position.x, g.end.y), Vector2(1, -1)], [g.end, Vector2(-1, -1)]]:
			var o: Vector2 = corner[0]
			var dir: Vector2 = corner[1]
			overlay.draw_polyline(PackedVector2Array([o + Vector2(dir.x * k, 0), o, o + Vector2(0, dir.y * k)]),
				Color(0, 0, 0, 0.45 * a), 4.0, true)
			overlay.draw_polyline(PackedVector2Array([o + Vector2(dir.x * k, 0), o, o + Vector2(0, dir.y * k)]), bc, 2.0, true)
		# label chip: colour dot + material + confidence
		var sc := float(e["score"])
		var label: String = str(e["name"]).to_upper()
		var conf := "" if sc < 0.0 else "%d%%" % int(round(sc * 100.0))
		var fs := 12
		var tw := ui_bold.get_string_size(label, HORIZONTAL_ALIGNMENT_LEFT, -1, fs).x
		var cw := 0.0 if conf == "" else ui_font.get_string_size(conf, HORIZONTAL_ALIGNMENT_LEFT, -1, fs).x + 8.0
		var w := tw + cw + 26.0
		var lp := Vector2(g.position.x, g.position.y - 22)
		if lp.y < 2:
			lp.y = g.end.y + 4
		lp.x = clampf(lp.x, 2.0, maxf(2.0, s.x - w - 2.0))     # keep the label inside the view
		var cr := Rect2(lp, Vector2(w, 19))
		for _try in 6:
			var hit := false
			for o in chips:
				if o.grow(1.0).intersects(cr):
					hit = true
					break
			if not hit:
				break
			cr.position.y += 21.0 if cr.position.y + 42.0 < s.y else -21.0
		chips.append(cr)
		lp = cr.position
		_chip(Rect2(lp, Vector2(w, 19)), Color(0.04, 0.05, 0.07, 0.78 * a))
		overlay.draw_circle(lp + Vector2(9.5, 9.5), 3.5, Color(c, a))
		overlay.draw_string(ui_bold, lp + Vector2(18, 14), label, HORIZONTAL_ALIGNMENT_LEFT, -1, fs, Color(1, 1, 1, a))
		if conf != "":
			overlay.draw_string(ui_font, lp + Vector2(18 + tw + 8, 14), conf, HORIZONTAL_ALIGNMENT_LEFT, -1, fs,
				Color(c.lightened(0.4), a))
	# camera frame: thin border, corner marks, centre reticle
	overlay.draw_rect(Rect2(Vector2.ZERO, s), Color(1, 1, 1, 0.22), false, 1.0)
	var m := 10.0
	var L := 26.0
	for corner in [[Vector2(m, m), Vector2(1, 1)], [Vector2(s.x - m, m), Vector2(-1, 1)],
			[Vector2(m, s.y - m), Vector2(1, -1)], [Vector2(s.x - m, s.y - m), Vector2(-1, -1)]]:
		var o: Vector2 = corner[0]
		var dir: Vector2 = corner[1]
		overlay.draw_polyline(PackedVector2Array([o + Vector2(dir.x * L, 0), o, o + Vector2(0, dir.y * L)]),
			Color(1, 1, 1, 0.75), 2.0, true)
	var ctr := s / 2.0
	for d in [Vector2(1, 0), Vector2(-1, 0), Vector2(0, 1), Vector2(0, -1)]:
		overlay.draw_line(ctr + d * 6.0, ctr + d * 14.0, Color(1, 1, 1, 0.55), 1.5, true)
	var status := "AI OFFLINE"
	var sc_col := Color("9aa3ad")
	if connected and frames > 0:
		if waiting:
			var y := fmod((now - sent_t) * 0.9, 1.0) * s.y    # scan line while the AI works
			var trail := PackedColorArray([Color(UI_ACCENT, 0.0), Color(UI_ACCENT, 0.0), Color(UI_ACCENT, 0.16), Color(UI_ACCENT, 0.16)])
			overlay.draw_polygon(PackedVector2Array([Vector2(0, y - 40), Vector2(s.x, y - 40), Vector2(s.x, y), Vector2(0, y)]), trail)
			overlay.draw_line(Vector2(0, y), Vector2(s.x, y), Color(UI_ACCENT, 0.75), 1.5)
			status = "ANALYSING  %.1f s" % (now - sent_t)
			sc_col = UI_ACCENT
		elif n_vis > 0:
			status = "%d LITTER DETECTED" % n_vis
			sc_col = Color("3dff8a")
		else:
			status = "CLEAR - NO LITTER"
			sc_col = Color("e8eef5")
		if waiting and n_vis > 0:
			status += "   |   %d TRACKED" % n_vis
	elif connected:
		status = "CONNECTING"
	var bw := ui_bold.get_string_size(status, HORIZONTAL_ALIGNMENT_LEFT, -1, 13).x + 34
	_chip(Rect2(Vector2(12, 12), Vector2(bw, 26)), Color(0.04, 0.05, 0.07, 0.72), 13)
	var blink := 0.55 + 0.45 * sin(now * 6.0) if waiting else 1.0
	overlay.draw_circle(Vector2(26, 25), 4.5, Color(sc_col, blink))
	overlay.draw_string(ui_bold, Vector2(37, 30), status, HORIZONTAL_ALIGNMENT_LEFT, -1, 13, sc_col)
	var cap := "AI CAMERA  |  %s" % (str(brains[brain_idx]["name"]) if not brains.is_empty() else "-")
	var cwid := ui_font.get_string_size(cap, HORIZONTAL_ALIGNMENT_LEFT, -1, 12).x + 20
	_chip(Rect2(Vector2(12, s.y - 36), Vector2(cwid, 24)), Color(0.04, 0.05, 0.07, 0.72), 12)
	overlay.draw_string(ui_font, Vector2(22, s.y - 19), cap, HORIZONTAL_ALIGNMENT_LEFT, -1, 12, Color(0.92, 0.95, 0.98))


func _draw_minimap() -> void:
	var s := minimap.size
	var W: float = beach["width_m"]
	var D: float = beach["depth_m"]
	minimap.draw_style_box(_panel_style(UI_PANEL), Rect2(Vector2.ZERO, s))
	var font_sz := 10
	var map := Rect2(Vector2(10, 10), Vector2(s.x - 20, s.y - 46))
	# the beach: sand, with the sea along the top edge (z = 0 is the waterline side)
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(0.86, 0.78, 0.6, 0.95)
	sb.set_corner_radius_all(6)
	sb.anti_aliasing = true
	minimap.draw_style_box(sb, map)
	var sea := Color(0.16, 0.55, 0.75, 0.95)
	minimap.draw_polygon(PackedVector2Array([map.position + Vector2(0, 6), map.position + Vector2(map.size.x, 6),
		map.position + Vector2(map.size.x, 16), map.position + Vector2(0, 16)]),
		PackedColorArray([sea, sea, Color(sea, 0.0), Color(sea, 0.0)]))
	var sb2 := StyleBoxFlat.new()
	sb2.bg_color = sea
	sb2.corner_radius_top_left = 6
	sb2.corner_radius_top_right = 6
	sb2.anti_aliasing = true
	minimap.draw_style_box(sb2, Rect2(map.position, Vector2(map.size.x, 6)))
	var k := Vector2(map.size.x / W, map.size.y / D)
	for l in litter:
		var p: Vector2 = map.position + Vector2(l["pos"].x, l["pos"].z) * k
		var c := Color(0.55, 0.52, 0.46)
		if l["found"]:
			c = Color("2bdc6a") if l["correct"] else Color("ffa41b")
		elif l["seen"]:
			c = Color("2a2d33")
		minimap.draw_circle(p, 3.6, Color(0, 0, 0, 0.35))
		minimap.draw_circle(p, 2.8, c)
	for f in false_alarms:
		var p: Vector2 = map.position + Vector2(f.x, f.z) * k
		minimap.draw_line(p - Vector2(3, 3), p + Vector2(3, 3), Color("ff3048"), 2.0, true)
		minimap.draw_line(p + Vector2(-3, 3), p + Vector2(3, -3), Color("ff3048"), 2.0, true)
	# drone: camera footprint + an arrow pointing where it flies
	var dp := map.position + Vector2(drone.global_position.x, drone.global_position.z) * k
	var fp := _footprint() * k.x / 2.0
	var fr := Rect2(dp - Vector2(fp, fp), Vector2(fp, fp) * 2.0)
	minimap.draw_rect(fr, Color(UI_ACCENT, 0.12))
	minimap.draw_rect(fr, Color(UI_ACCENT, 0.9), false, 1.5)
	var fwd := Vector2(-sin(yaw), -cos(yaw))
	var side := Vector2(-fwd.y, fwd.x)
	var arrow := PackedVector2Array([dp + fwd * 8.0, dp - fwd * 5.0 + side * 5.0, dp - fwd * 2.0, dp - fwd * 5.0 - side * 5.0])
	minimap.draw_colored_polygon(arrow, Color.WHITE)
	minimap.draw_polyline(arrow + PackedVector2Array([arrow[0]]), Color(0, 0, 0, 0.6), 1.0, true)
	# legend
	var items := [["not seen", Color(0.55, 0.52, 0.46)], ["missed", Color("2a2d33")], ["found", Color("2bdc6a")],
		["wrong class", Color("ffa41b")], ["false alarm", Color("ff3048")]]
	var x := 12.0
	var y := s.y - 20.0
	for it in items:
		minimap.draw_circle(Vector2(x + 4, y), 4.0, Color(1, 1, 1, 0.25))
		minimap.draw_circle(Vector2(x + 4, y), 3.2, it[1])
		minimap.draw_string(ui_font, Vector2(x + 11, y + 4), it[0], HORIZONTAL_ALIGNMENT_LEFT, -1, font_sz, Color(0.86, 0.9, 0.95))
		x += 17.0 + ui_font.get_string_size(it[0], HORIZONTAL_ALIGNMENT_LEFT, -1, font_sz).x


func _counts() -> Dictionary:
	var seen := 0
	var found := 0
	var correct := 0
	for l in litter:
		if l["seen"]:
			seen += 1
		if l["found"]:
			found += 1
		if l["correct"]:
			correct += 1
	return {"seen": seen, "found": found, "correct": correct, "fa": false_alarms.size()}


func _update_hud() -> void:
	overlay.queue_redraw()
	minimap.queue_redraw()
	dbg.size = Vector2(410.0 if dbg_full else 300.0, dbg_h)
	dbg.queue_redraw()


# ---------------------------------------------------------------------------------------- debug panel
const DBG_KEY := Color(0.6, 0.66, 0.74)
const DBG_VAL := Color(0.95, 0.97, 1.0)
const DBG_OK := Color("3dff8a")
const DBG_WARN := Color("ffb020")
const DBG_BAD := Color("ff4a5a")


func _dbg_section(y: float, title: String) -> float:
	var w := dbg.size.x
	var tw := ui_bold.get_string_size(title, HORIZONTAL_ALIGNMENT_LEFT, -1, 11).x
	dbg.draw_string(ui_bold, Vector2(14, y + 12), title, HORIZONTAL_ALIGNMENT_LEFT, -1, 11, Color(UI_ACCENT, 0.95))
	dbg.draw_line(Vector2(22 + tw, y + 8), Vector2(w - 14, y + 8), Color(1, 1, 1, 0.1), 1.0)
	return y + 22.0


func _dbg_kv(x: float, y: float, key: String, val: String, col := DBG_VAL) -> void:
	dbg.draw_string(ui_font, Vector2(x, y), key, HORIZONTAL_ALIGNMENT_LEFT, -1, 12, DBG_KEY)
	dbg.draw_string(ui_bold, Vector2(x + 84, y), val, HORIZONTAL_ALIGNMENT_LEFT, -1, 13, col)


func _dbg_bar(y: float, label: String, frac: float, text: String, col: Color) -> float:
	var w := dbg.size.x - 28.0
	dbg.draw_string(ui_font, Vector2(14, y + 12), label, HORIZONTAL_ALIGNMENT_LEFT, -1, 12, DBG_KEY)
	dbg.draw_string(ui_bold, Vector2(14, y + 12), text, HORIZONTAL_ALIGNMENT_RIGHT, w, 13, DBG_VAL)
	var r := Rect2(14, y + 17, w, 5)
	var sb := StyleBoxFlat.new()
	sb.set_corner_radius_all(3)
	sb.bg_color = Color(1, 1, 1, 0.1)
	dbg.draw_style_box(sb, r)
	if frac > 0.0:
		sb.bg_color = col
		dbg.draw_style_box(sb, Rect2(r.position, Vector2(maxf(r.size.x * clampf(frac, 0.0, 1.0), 5.0), r.size.y)))
	return y + 28.0


func _dbg_spark(r: Rect2, data: PackedFloat32Array, cap: int, vmax: float, col: Color, ref := -1.0) -> void:
	# small history graph: newest sample on the right
	var sb := StyleBoxFlat.new()
	sb.set_corner_radius_all(4)
	sb.bg_color = Color(1, 1, 1, 0.05)
	dbg.draw_style_box(sb, r)
	if ref > 0.0 and ref < vmax:
		var ry := r.end.y - r.size.y * ref / vmax
		dbg.draw_dashed_line(Vector2(r.position.x, ry), Vector2(r.end.x, ry), Color(1, 1, 1, 0.25), 1.0, 4.0)
	var n := data.size()
	if n < 2:
		return
	var step := r.size.x / float(cap - 1)
	var pts := PackedVector2Array()
	for i in n:
		var x := r.end.x - (n - 1 - i) * step
		var v := clampf(data[i] / vmax, 0.0, 1.0)
		var y := r.end.y - 2.0 - (r.size.y - 4.0) * v
		pts.append(Vector2(x, y))
		dbg.draw_line(Vector2(x, r.end.y - 1.0), Vector2(x, y), Color(col, 0.16), maxf(step, 1.0))
	dbg.draw_polyline(pts, col, 1.5, true)


func _chip_at(x: float, y: float, text: String, on: bool, fs := 12) -> float:
	var tw := ui_bold.get_string_size(text, HORIZONTAL_ALIGNMENT_LEFT, -1, fs).x
	var sb := StyleBoxFlat.new()
	sb.set_corner_radius_all(9)
	sb.anti_aliasing = true
	sb.bg_color = Color(UI_ACCENT, 0.92) if on else Color(1, 1, 1, 0.08)
	dbg.draw_style_box(sb, Rect2(x, y, tw + 16, 19))
	dbg.draw_string(ui_bold, Vector2(x + 8, y + 14), text, HORIZONTAL_ALIGNMENT_LEFT, -1, fs,
		Color(0.03, 0.06, 0.09) if on else Color(0.85, 0.89, 0.94))
	return x + tw + 22


func _draw_debug() -> void:
	var w := dbg.size.x
	dbg.draw_style_box(_panel_style(UI_PANEL), Rect2(Vector2.ZERO, Vector2(w, dbg_h)))
	var c := _counts()
	var recall: float = float(c["found"]) / max(c["seen"], 1)
	var precision: float = float(c["found"]) / max(c["found"] + c["fa"], 1)
	var naming: float = float(c["correct"]) / max(c["found"], 1)
	var fps := Engine.get_frames_per_second()
	# header: title + link status
	var y := 12.0
	dbg.draw_string(ui_bold, Vector2(14, y + 13), "SURVEY DEBUG", HORIZONTAL_ALIGNMENT_LEFT, -1, 14, DBG_VAL)
	var st := "AI OFFLINE"
	var sc := DBG_BAD
	if connected and not brains.is_empty():
		st = "AI LINKED"
		sc = DBG_OK
	elif connected:
		st = "CONNECTING"
		sc = DBG_WARN
	var sw := ui_bold.get_string_size(st, HORIZONTAL_ALIGNMENT_LEFT, -1, 11).x
	dbg.draw_circle(Vector2(w - 26 - sw, y + 9), 4.0, sc)
	dbg.draw_string(ui_bold, Vector2(w - 16 - sw, y + 13), st, HORIZONTAL_ALIGNMENT_LEFT, -1, 11, sc)
	y += 26.0
	if not dbg_full:
		y = _dbg_bar(y, "found / seen", recall, "%d / %d" % [c["found"], c["seen"]], DBG_OK)
		y = _dbg_bar(y, "precision", precision, "%.0f%%   (%d false alarms)" % [100.0 * precision, c["fa"]], UI_ACCENT)
		_dbg_kv(14, y + 12, "frame rate", "%d FPS" % fps, DBG_OK if fps >= 30 else DBG_BAD)
		dbg.draw_string(ui_font, Vector2(14, y + 30), "F3 = full debug panel", HORIZONTAL_ALIGNMENT_LEFT, -1, 11, DBG_KEY)
		dbg_h = y + 42.0
		return
	# --- card / option
	y = _dbg_section(y, "AI CARD")
	if connected and not brains.is_empty():
		var cur := _card_of(brain_idx)
		var x := 14.0
		for j in card_ids.size():
			var nm := "%d  %s" % [j + 1, str(brains[_options_of(card_ids[j])[0]].get("card_name", card_ids[j]))]
			if x + ui_bold.get_string_size(nm, HORIZONTAL_ALIGNMENT_LEFT, -1, 12).x + 16 > w - 14:
				x = 14.0
				y += 24.0
			x = _chip_at(x, y, nm, card_ids[j] == cur)
		y += 26.0
		var opts := _options_of(cur)
		if opts.size() > 1:
			dbg.draw_string(ui_font, Vector2(14, y + 14), "option", HORIZONTAL_ALIGNMENT_LEFT, -1, 12, DBG_KEY)
			x = 62.0
			for i in opts:
				x = _chip_at(x, y, str(brains[i]["name"]), i == brain_idx, 11)
			dbg.draw_string(ui_font, Vector2(x, y + 14), "O = next", HORIZONTAL_ALIGNMENT_LEFT, -1, 11, DBG_KEY)
			y += 26.0
		var info := str(brains[brain_idx]["info"]).replace(" | ", "\n")
		dbg.draw_multiline_string(ui_font, Vector2(14, y + 12), info, HORIZONTAL_ALIGNMENT_LEFT, w - 28, 12, -1,
			Color(0.82, 0.86, 0.91))
		y += ui_font.get_multiline_string_size(info, HORIZONTAL_ALIGNMENT_LEFT, w - 28, 12).y + 6.0
	else:
		var msg := "The AI helper is not running.\nStart the simulation with live_cards.ps1."
		dbg.draw_multiline_string(ui_font, Vector2(14, y + 12), msg, HORIZONTAL_ALIGNMENT_LEFT, w - 28, 12, -1, DBG_WARN)
		y += 40.0
	# --- AI link
	y = _dbg_section(y, "AI LINK")
	var col2 := w / 2.0 + 4.0
	var srv := float(last_reply.get("ms", 0.0))
	var chip := float(last_reply.get("chip_ms", 0.0))
	_dbg_kv(14, y + 12, "answer", ("%.0f ms" % srv) if not last_reply.is_empty() else "-")
	_dbg_kv(col2, y + 12, "round trip", ("%.0f ms" % last_rtt) if last_rtt > 0.0 else "-")
	y += 19.0
	_dbg_kv(14, y + 12, "chip time", ("%.0f ms" % chip) if chip > 0.0 else "-")
	_dbg_kv(col2, y + 12, "answers/s", "%.1f" % (answer_t.size() / 10.0))
	y += 19.0
	_dbg_kv(14, y + 12, "tiles", str(last_reply.get("tiles", "-")))
	_dbg_kv(col2, y + 12, "detections", "%d" % last_dets.size())
	y += 22.0
	var rmax := 500.0
	for v in hist_resp:
		rmax = maxf(rmax, v * 1.15)
	_dbg_spark(Rect2(14, y, w - 28, 34), hist_resp, 60, rmax, UI_ACCENT)
	dbg.draw_string(ui_font, Vector2(18, y + 12), "round trip, last 60 answers (max %.0f ms)" % rmax, HORIZONTAL_ALIGNMENT_LEFT, -1, 10, DBG_KEY)
	y += 42.0
	# --- flight
	y = _dbg_section(y, "FLIGHT")
	var fpm := _footprint()
	var scale_ok := absf(fpm / 1.4 - round(fpm / 1.4)) < 0.3
	_dbg_kv(14, y + 12, "altitude", "%.1f m" % drone.global_position.y)
	_dbg_kv(col2, y + 12, "picture", "%.1f m %s" % [fpm, "OK" if scale_ok else "(off scale)"], DBG_VAL if scale_ok else DBG_WARN)
	y += 19.0
	var ap := "manual"
	var apc := DBG_VAL
	if autopilot:
		ap = "%.1f m/s%s" % [ap_speed, "  HOLD" if _ap_hold() else ""]
		apc = DBG_WARN if _ap_hold() else DBG_OK
	_dbg_kv(14, y + 12, "autopilot", ap, apc)
	_dbg_kv(col2, y + 12, "position", "%.1f, %.1f" % [drone.global_position.x, drone.global_position.z])
	y += 24.0
	# --- score
	y = _dbg_section(y, "SURVEY SCORE")
	y = _dbg_bar(y, "found / seen (recall)", recall, "%d / %d   %.0f%%" % [c["found"], c["seen"], 100.0 * recall], DBG_OK)
	y = _dbg_bar(y, "precision", precision, "%.0f%%   %d false alarms" % [100.0 * precision, c["fa"]], UI_ACCENT)
	y = _dbg_bar(y, "right material", naming, "%d / %d   %.0f%%" % [c["correct"], c["found"], 100.0 * naming], Color("ffb340"))
	_dbg_kv(14, y + 10, "litter", "%d on the beach" % litter.size())
	_dbg_kv(col2, y + 10, "pictures", "%d" % frames)
	y += 20.0
	# --- render
	y = _dbg_section(y, "RENDER")
	var fmax := 50.0
	for v in hist_ft:
		fmax = maxf(fmax, v * 1.15)
	_dbg_spark(Rect2(14, y, w - 28, 34), hist_ft, 120, fmax, DBG_OK if fps >= 30 else DBG_BAD, 33.3)
	dbg.draw_string(ui_bold, Vector2(18, y + 13), "%d FPS" % fps, HORIZONTAL_ALIGNMENT_LEFT, -1, 12, DBG_OK if fps >= 30 else DBG_BAD)
	dbg.draw_string(ui_font, Vector2(18, y + 13), "frame time (dashed = 30 FPS)", HORIZONTAL_ALIGNMENT_RIGHT, w - 40, 10, DBG_KEY)
	y += 42.0
	_dbg_kv(14, y + 12, "draw calls", "%d" % Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME))
	_dbg_kv(col2, y + 12, "objects", "%d" % Performance.get_monitor(Performance.RENDER_TOTAL_OBJECTS_IN_FRAME))
	y += 19.0
	_dbg_kv(14, y + 12, "video mem", "%d MB" % (Performance.get_monitor(Performance.RENDER_VIDEO_MEM_USED) / 1048576))
	_dbg_kv(col2, y + 12, "RAM", "%d MB" % (OS.get_static_memory_usage() / 1048576))
	y += 19.0
	_dbg_kv(14, y + 12, "graphics", "%s  (G)" % str(scenery.quality).to_upper())
	y += 20.0
	dbg_h = y + 6.0


func _film_once(key: String, at: float) -> bool:
	if film_t >= at and not film_done.has(key):
		film_done[key] = true
		return true
	return false


func _brain_named(n: String) -> int:
	for i in brains.size():
		if str(brains[i]["name"]) == n:
			return i
	return -1


func _film_step(delta: float) -> void:
	# "pizero": the Pi Zero 2 W card in the scenic view (sea, mountains): option 1 (YOLO nano, outlines) at 5 m,
	# then option 2 (large grid detector, ~12 ms per tile) flying higher, then every card of the panel in turn
	if brains.is_empty() or not connected:
		return
	film_t = maxf(film_t, 0.0) + delta
	if _film_once("start", 0.3):
		cam_mode = 1
		_select(_brain_named("P1"))
		ap_speed = 2.5
		film_alt = 5.0
		_start_autopilot()
	if _film_once("grid", 13.0):
		_select(_brain_named("P2"))
		ap_speed = 3.5
		film_alt = 9.0
		_start_autopilot()
	for k in card_ids.size():
		if _film_once("card%d" % k, 27.0 + k * 0.7):
			var c: String = card_ids[k]
			_select(card_choice.get(c, _options_of(c)[0]))
	if _film_once("back", 27.0 + card_ids.size() * 0.7 + 0.4):
		_select(_brain_named("P2"))
	if _film_once("end", 36.0):
		get_tree().quit()


func _demo_step(delta: float) -> void:
	demo_t += delta
	if film_big_at >= 0.0 and demo_t >= film_big_at and not big_view:
		big_view = true
		_layout_hud()
	if demo_t > 3.0 and not autopilot and wp_i == 0:
		ap_speed = 2.0
		_start_autopilot()
	if int(demo_t / 6.0) > demo_shot:
		demo_shot += 1
		var dir := ProjectSettings.globalize_path("res://").path_join("../../runs/sim/shots").simplify_path()
		DirAccess.make_dir_recursive_absolute(dir)
		get_viewport().get_texture().get_image().save_png(dir.path_join("shot_%03d.png" % demo_shot))
	if demo_t > demo_len:
		_save_survey_report()
		get_tree().quit()


func _save_survey_report() -> void:
	var c := _counts()
	var per := {}
	for l in litter:
		var e: Dictionary = per.get(l["name"], {"total": 0, "found": 0, "correct": 0})
		e["total"] += 1
		e["found"] += int(l["found"])
		e["correct"] += int(l["correct"])
		per[l["name"]] = e
	var report := {"brain": brains[brain_idx]["info"] if not brains.is_empty() else "",
		"litter_total": litter.size(), "seen": c["seen"], "found": c["found"], "right_material": c["correct"],
		"false_alarms": c["fa"], "per_class": per, "beach_m": [beach["width_m"], beach["depth_m"]],
		"density_per_100m2": 100.0 * c["found"] / (beach["width_m"] * beach["depth_m"])}
	var dir := ProjectSettings.globalize_path("res://").path_join("../../runs/sim").simplify_path()
	DirAccess.make_dir_recursive_absolute(dir)
	var f := FileAccess.open(dir.path_join("survey_%d.json" % Time.get_unix_time_from_system()), FileAccess.WRITE)
	f.store_string(JSON.stringify(report, "  "))
	print("SURVEY COMPLETE: ", JSON.stringify(report))
