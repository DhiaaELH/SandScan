extends Node3D
# SandScan pitch: click-through 3D "slides" on the sim's beach.
#   Space / Right / PageDown / click = next   Left / PageUp = back   R = replay slide   1-9, 0 = jump
#   F = full screen   Shift+Esc = quit
# Everything is scripted. The flights REPLAY detections recorded from our real models in the real sim
# (mission/recorded/*.json, made by mission/tools/record_run.gd): no AI server, no network on stage.
# Numbers come from mission/pitch_data.json (sources inside).
# --auto: plays every slide by itself and saves screenshots (testing).

const ASSETS_REL := "../../data/sim_assets/test"
const ACCENT := Color("86d4c6")      # found, right material (sea glass)
const AMBER := Color("efb24a")       # found, wrong material
const RED := Color("ea5a4b")         # false alarm
const PAPER := Color("f6f2e9")       # type
const MUTED := Color(0.95, 0.92, 0.86, 0.64)
const INK := PAPER
const DIM := Color(0.86, 0.83, 0.77)
const BLEND := 2.0                 # seconds of camera flight between two slides
const DRONE_SPAN := 0.95           # metres, tip to tip with props
const FADE_OUT := 0.45
const LOCK_TIME := 0.35

const SLIDES := [
	{"id": "dawn", "chapter": "Prologue", "light": "dawn", "dur": 13.0, "title": "SandScan", "line": "Every piece counts"},
	{"id": "first", "chapter": "First find", "light": "morning", "dur": 13.0, "title": "", "line": "One drone, one $15 board, the AI on board"},
	{"id": "data", "chapter": "The data", "light": "morning", "dur": 14.0, "title": "", "line": "Balanced data, tested on never-seen images"},
	{"id": "baseline", "chapter": "Baseline", "light": "morning", "dur": 12.0, "title": "", "line": "Baseline: YOLO11 nano, no foundation model"},
	{"id": "teacher", "chapter": "Method", "light": "late", "dur": 14.0, "title": "", "line": "The teacher trains the student"},
	{"id": "test", "chapter": "Evaluation", "light": "noon", "dur": 13.0, "title": "", "line": "Never-seen test images"},
	{"id": "esp32cam", "chapter": "Hardware  1 / 4", "light": "afternoon", "dur": 18.0, "title": "", "line": "Same beach, different brain"},
	{"id": "esp32s3", "chapter": "Hardware  2 / 4", "light": "afternoon", "dur": 18.0, "title": "", "line": "Same beach, different brain"},
	{"id": "pizero", "chapter": "Hardware  3 / 4", "light": "afternoon", "dur": 18.0, "title": "", "line": "Same beach, different brain"},
	{"id": "jetson", "chapter": "Hardware  4 / 4", "light": "afternoon", "dur": 18.0, "title": "", "line": "Same beach, different brain"},
	{"id": "pareto", "chapter": "Trade-off", "light": "night", "dur": 14.0, "title": "", "line": "The best trade-off: accuracy · speed · price"},
	{"id": "mission", "chapter": "Mission", "light": "day", "dur": 24.0, "title": "", "line": "Simulated mission"},
	{"id": "sunset", "chapter": "Epilogue", "light": "sunset", "dur": 14.0, "title": "Thank you", "line": "SandScan · Greenathon 1.0"},
]

var beach: Dictionary
var manifest: Dictionary
var photo_tiles := []
var scenery
var data: Dictionary
var recs := {}
var cam: Camera3D
var drone: Node3D
var drone_model: Node3D
var props: Array[Node3D] = []
var discs: Array[MeshInstance3D] = []
var disc_root: Node3D
var drone_bottom := -0.2
var pod: Node3D
var pod_plate: MeshInstance3D
var boards := {}
var board_now := ""
var jetson_card: Node3D
var litter_nodes: Array[MeshInstance3D] = []
var im: ImmediateMesh
var lines_mi: MeshInstance3D
var stars: MultiMeshInstance3D
var star_mat: StandardMaterial3D
var bars: Array = []                # [{mi, label, h}]
var cards: Array = []               # photo cards of the data slide
var tiles: Array = []               # test photos (with their hand-drawn reference outlines) of the test slide
var teacher: MeshInstance3D
var teacher_mat: ShaderMaterial
var flow: MultiMeshInstance3D
var chart: Node3D
var chart_pts: Array = []           # [{pos, d, on}]
var hud: Control
var font: Font
var bold: Font
var serif: Font
var serif_it: Font
var sans: Font
var sans_med: Font
var caps: Font
var slide := 0
var st := 0.0
var cam_from := Transform3D()
var cam_k := 1.0
var cam_focus := Vector3.ZERO
var letterbox := 1.0
var light_from := {}
var light_to := {}
var light_k := 1.0
var replay := {}                    # {rec, t0, t1, speed, start}
var replay_dets := []               # dets with "dead" time precomputed, per option
var locks: Array = []               # HUD lock-on widgets
var snd_beach: AudioStreamPlayer
var snd_drone: AudioStreamPlayer3D
var auto := false
var auto_dir := ""
var auto_shots := 0
var loading := true
var load_msg := "Loading"
var drone_flying := true


# ======================================================================================== set-up
func _ready() -> void:
	var a := OS.get_cmdline_user_args()
	auto = a.has("--auto")
	if a.has("--fullscreen"):
		DisplayServer.window_set_mode(DisplayServer.WINDOW_MODE_FULLSCREEN)
	if auto:
		auto_dir = a[a.find("--auto") + 1] if a.find("--auto") + 1 < a.size() else OS.get_user_data_dir()
	_build_hud()
	var t_load := Time.get_ticks_msec()
	await get_tree().process_frame
	await get_tree().process_frame
	var assets_dir := ProjectSettings.globalize_path("res://").path_join(ASSETS_REL).simplify_path()
	beach = JSON.parse_string(FileAccess.get_file_as_string(assets_dir.path_join("beach/beach.json")))
	manifest = JSON.parse_string(FileAccess.get_file_as_string(assets_dir.path_join("manifest.json")))
	data = JSON.parse_string(FileAccess.get_file_as_string("res://mission/pitch_data.json"))
	for ch in beach["chunks"]:
		var img := Image.load_from_file(assets_dir.path_join("beach/" + ch["file"]))
		img.generate_mipmaps()
		photo_tiles.append({"tex": ImageTexture.create_from_image(img), "rect": Rect2(ch["x_m"], ch["z_m"], ch["w_m"], ch["d_m"])})
	load_msg = "Building the beach"
	await get_tree().process_frame
	scenery = preload("res://scenery.gd").new()
	add_child(scenery)
	scenery.build(beach, assets_dir, photo_tiles)
	scenery.perf_label.visible = false
	cam = Camera3D.new()
	cam.fov = 50.0
	cam.near = 0.02
	cam.far = 4000.0
	add_child(cam)
	cam.current = true
	load_msg = "Loading the recorded flights"
	await get_tree().process_frame
	for f in DirAccess.get_files_at("res://mission/recorded"):
		if f.ends_with(".json") and not f.begins_with("survey"):
			var r = JSON.parse_string(FileAccess.get_file_as_string("res://mission/recorded/" + f))
			if r is Dictionary and r.has("path"):
				_prep_rec(r)
				recs[r["option"]] = r
	print("recordings: ", recs.keys())
	_build_litter(assets_dir)
	load_msg = "Loading the drone"
	await get_tree().process_frame
	await _build_drone()
	load_msg = "Loading the boards"
	await get_tree().process_frame
	await _build_boards()
	_build_lines()
	_build_stars()
	_build_bars()
	_build_cards()
	_build_test_grid()
	_build_teacher()
	_build_chart()
	_build_sound()
	_style_labels3d()
	# shader warm-up: show every slide's look once behind the loading screen (no stutter on stage)
	load_msg = "Warming up"
	for i in SLIDES.size():
		_enter(i, true)
		for k in 3:
			_update(0.05)
			await get_tree().process_frame
	_enter(0, true)
	print("ready in %.1f s" % ((Time.get_ticks_msec() - t_load) / 1000.0))
	loading = false
	snd_beach.play()
	snd_drone.play()


func _prep_rec(r: Dictionary) -> void:
	# each outline lives until the next answer of the model arrives (as in the sim), then fades out
	var times := []
	for d in r["dets"]:
		if times.is_empty() or float(d["t"]) > float(times[-1]) + 0.001:
			times.append(float(d["t"]))
	var k := 0
	for d in r["dets"]:
		var t := float(d["t"])
		while k < times.size() and float(times[k]) <= t + 0.001:
			k += 1
		d["dead"] = float(times[k]) if k < times.size() else t + 3.0
	r["t_end"] = float(r["path"][-1][0])


func _build_litter(assets_dir: String) -> void:
	var rec = recs.get("P1", recs.values()[0] if not recs.is_empty() else null)
	if rec == null:
		return
	for it in rec["layout"]:
		var img := Image.load_from_file(assets_dir.path_join(it["file"]))
		if img == null:
			continue
		img.generate_mipmaps()
		var tex := ImageTexture.create_from_image(img)
		var mi := MeshInstance3D.new()
		var pm := PlaneMesh.new()
		pm.size = Vector2(it["w"], it["h"])
		mi.mesh = pm
		mi.material_override = scenery.lit_cutout_material(tex)
		mi.position = Vector3(it["x"], it["y"], it["z"])
		mi.rotation.y = float(it["rot"])
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		add_child(mi)
		litter_nodes.append(mi)


func _load_gltf(path: String) -> Node3D:
	var doc := GLTFDocument.new()
	var gs := GLTFState.new()
	var err := doc.append_from_file(ProjectSettings.globalize_path(path), gs)
	if err != OK:
		push_error("cannot load " + path)
		return Node3D.new()
	return doc.generate_scene(gs) as Node3D


func _aabb(n: Node) -> AABB:
	var box := AABB()
	var first := true
	for mi in n.find_children("*", "MeshInstance3D", true, false):
		var m := mi as MeshInstance3D
		if not m.is_visible_in_tree():
			continue
		var b: AABB = m.global_transform * m.get_aabb()
		box = b if first else box.merge(b)
		first = false
	return box


func _fit(holder: Node3D, model: Node3D, size: float, by_longest := true) -> void:
	# scale + centre a model inside its holder: longest side (or width) = size, centred on the holder
	holder.add_child(model)
	var b := _aabb(model)
	var s := size / maxf(b.size.x, b.size.z) if by_longest else size / b.size.x
	model.scale *= s
	b = _aabb(model)
	model.global_position -= b.get_center() - holder.global_position


func _build_drone() -> void:
	drone = Node3D.new()
	add_child(drone)
	drone.position = Vector3(15, 6, 10)
	drone_model = _load_gltf("res://mission/models/inspire3/scene.gltf")
	await get_tree().process_frame
	_fit(drone, drone_model, DRONE_SPAN)
	# our payload pod replaces DJI's camera gimbal
	for n in drone_model.find_children("*", "Node3D", true, false):
		var nm := String(n.name)
		if nm.begins_with("gimbal") or nm.begins_with("DL_mount"):
			(n as Node3D).visible = false
	var b := _aabb(drone_model)
	drone_bottom = b.position.y - drone.global_position.y
	var body_bottom := drone_bottom
	for n in drone_model.find_children("jishen*", "Node3D", true, false):
		body_bottom = _aabb(n).position.y - drone.global_position.y
	print("body bottom ", body_bottom)
	# propellers: blade meshes (nodes 63_* and 64_*); in flight they are replaced by spinning blur discs
	var blades := []
	for n in drone_model.find_children("*", "Node3D", true, false):
		var nm := String(n.name)
		if nm.begins_with("63_") or nm.begins_with("64_"):
			blades.append(n)
			props.append(n as Node3D)
	var centres := []
	for bl in blades:
		var c := _aabb(bl).get_center()
		var merged := false
		for k in centres.size():
			if (centres[k][0] as Vector3).distance_to(c) < DRONE_SPAN * 0.3:
				centres[k][0] = (centres[k][0] as Vector3).lerp(c, 1.0 / (centres[k][1] + 1.0))
				centres[k][1] += 1.0
				merged = true
				break
		if not merged:
			centres.append([c, 1.0])
	print("drone: ", blades.size(), " blades, ", centres.size(), " rotors, bottom ", drone_bottom)
	disc_root = Node3D.new()
	drone.add_child(disc_root)
	var dm := ShaderMaterial.new()
	var sh := Shader.new()
	sh.code = """
shader_type spatial;
render_mode unshaded, blend_mix, cull_disabled, depth_draw_never, shadows_disabled;
void fragment() {
	vec2 q = UV * 2.0 - 1.0;
	float r = length(q);
	float a = atan(q.y, q.x);
	float blade = 0.5 + 0.5 * cos(2.0 * a - TIME * 31.0);
	float ring = smoothstep(1.0, 0.92, r) * smoothstep(0.08, 0.2, r);
	ALBEDO = vec3(0.08, 0.09, 0.1);
	ALPHA = ring * (0.1 + 0.16 * blade * blade) + smoothstep(1.0, 0.96, r) * smoothstep(0.9, 0.96, r) * 0.12;
}
"""
	dm.shader = sh
	for c in centres:
		var d := MeshInstance3D.new()
		var q := QuadMesh.new()
		q.size = Vector2.ONE * DRONE_SPAN * 0.47
		q.orientation = PlaneMesh.FACE_Y
		d.mesh = q
		d.material_override = dm
		d.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		disc_root.add_child(d)
		d.global_position = c[0] + Vector3(0, 0.01, 0)
		discs.append(d)
	# pod: a carbon plate + standoffs under the body; the boards hang under it
	pod = Node3D.new()
	drone.add_child(pod)
	pod.position = Vector3(0, body_bottom - 0.035, 0.0)
	pod_plate = MeshInstance3D.new()
	var bm := BoxMesh.new()
	bm.size = Vector3(0.11, 0.006, 0.08)
	pod_plate.mesh = bm
	var cm := StandardMaterial3D.new()
	cm.albedo_color = Color(0.06, 0.065, 0.07)
	cm.roughness = 0.35
	cm.metallic = 0.3
	pod_plate.material_override = cm
	pod.add_child(pod_plate)
	for sx in [-1, 1]:
		for sz in [-1, 1]:
			var so := MeshInstance3D.new()
			var cy := CylinderMesh.new()
			cy.top_radius = 0.003
			cy.bottom_radius = 0.003
			cy.height = 0.05
			so.mesh = cy
			var gm := StandardMaterial3D.new()
			gm.albedo_color = Color(0.75, 0.62, 0.3)
			gm.metallic = 0.9
			gm.roughness = 0.3
			so.material_override = gm
			so.position = Vector3(sx * 0.045, 0.02, sz * 0.032)
			pod.add_child(so)
	var tag := Label3D.new()
	tag.text = "SANDSCAN PAYLOAD"
	tag.font_size = 32
	tag.pixel_size = 0.00028
	tag.modulate = Color(PAPER, 0.8)
	tag.outline_size = 0
	tag.position = Vector3(0, 0.0035, 0.041)
	tag.rotation_degrees = Vector3(0, 0, 0)
	pod.add_child(tag)


func _pcb_material() -> ShaderMaterial:
	# the CAD boards have no colours: dark circuit board below, metal shield / parts above
	var m := ShaderMaterial.new()
	var sh := Shader.new()
	sh.code = """
shader_type spatial;
uniform float split = 0.25;
varying float h;
void vertex() { h = VERTEX.y; }
void fragment() {
	float k = smoothstep(split - 0.02, split + 0.02, h);
	ALBEDO = mix(vec3(0.03, 0.04, 0.05), vec3(0.72, 0.73, 0.75), k);
	METALLIC = mix(0.1, 0.85, k);
	ROUGHNESS = mix(0.45, 0.3, k);
}
"""
	m.shader = sh
	return m


func _flat_board(model: Node3D) -> void:
	# lay a board flat: its thinnest side becomes vertical
	var b := _aabb(model)
	if b.size.z < b.size.y and b.size.z < b.size.x:
		model.rotate_x(-PI / 2.0)
	elif b.size.x < b.size.y and b.size.x < b.size.z:
		model.rotate_z(PI / 2.0)


func _build_boards() -> void:
	var specs := {"esp32cam": ["res://mission/models/esp32cam/scene.gltf", 0.0405, true],
		"pizero": ["res://mission/models/pizero/scene.gltf", 0.065, false],
		"esp32s3": ["res://mission/models/esp32s3/esp32s3.glb", 0.0255, true]}
	for key in specs:
		var holder := Node3D.new()
		pod.add_child(holder)
		var model := _load_gltf(specs[key][0])
		holder.add_child(model)
		await get_tree().process_frame
		_flat_board(model)
		holder.remove_child(model)
		_fit(holder, model, specs[key][1])
		if specs[key][2]:
			var b := _aabb(model)
			var mat := _pcb_material()
			for mi in model.find_children("*", "MeshInstance3D", true, false):
				(mi as MeshInstance3D).material_override = mat
			# split height in the model's own units: just above the board
			mat.set_shader_parameter("split", -1e9)
			_set_split(model, mat, b)
		# component side (and camera lens) facing the ground, just under the plate
		holder.set_meta("h", _aabb(model).size.y)
		holder.rotation.x = PI
		holder.visible = false
		boards[key] = holder
	# Jetson: no free 3D model; a holographic card marked "estimate"
	jetson_card = Node3D.new()
	pod.add_child(jetson_card)
	var q := MeshInstance3D.new()
	var qm := QuadMesh.new()
	qm.size = Vector2(0.1, 0.079)
	q.mesh = qm
	var hm := StandardMaterial3D.new()
	hm.albedo_color = Color(0.05, 0.055, 0.06, 0.82)
	hm.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	hm.cull_mode = BaseMaterial3D.CULL_DISABLED
	hm.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	q.material_override = hm
	q.rotation_degrees = Vector3(0, 0, 0)
	jetson_card.add_child(q)
	var l := Label3D.new()
	l.text = "NVIDIA Jetson\nOrin Nano Super\n\nestimate · not emulated"
	l.font_size = 48
	l.pixel_size = 0.00022
	l.modulate = INK
	l.position = Vector3(0, 0, 0.002)
	jetson_card.add_child(l)
	jetson_card.position = Vector3(0, -0.06, 0)
	jetson_card.visible = false


func _set_split(model: Node3D, mat: ShaderMaterial, b: AABB) -> void:
	# convert "1.2 mm above the board's bottom" into each mesh's local Y (meshes may be scaled)
	for mi in model.find_children("*", "MeshInstance3D", true, false):
		var m := mi as MeshInstance3D
		var inv := m.global_transform.affine_inverse()
		var y_local := (inv * Vector3(b.get_center().x, b.position.y + b.size.y * 0.42, b.get_center().z)).y
		var mm := mat.duplicate() as ShaderMaterial
		mm.set_shader_parameter("split", y_local)
		m.material_override = mm


func _build_lines() -> void:
	im = ImmediateMesh.new()
	lines_mi = MeshInstance3D.new()
	lines_mi.mesh = im
	var m := StandardMaterial3D.new()
	m.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	m.vertex_color_use_as_albedo = true
	m.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	m.cull_mode = BaseMaterial3D.CULL_DISABLED
	m.no_depth_test = false
	m.disable_receive_shadows = true
	lines_mi.material_override = m
	lines_mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	add_child(lines_mi)


func _build_stars() -> void:
	stars = MultiMeshInstance3D.new()
	var mm := MultiMesh.new()
	mm.transform_format = MultiMesh.TRANSFORM_3D
	var q := QuadMesh.new()
	q.size = Vector2(4, 4)
	mm.mesh = q
	mm.instance_count = 900
	var rng := RandomNumberGenerator.new()
	rng.seed = 11
	for i in mm.instance_count:
		var az := rng.randf() * TAU
		var el := asin(rng.randf_range(0.05, 1.0))
		var d := Vector3(cos(el) * cos(az), sin(el), cos(el) * sin(az)) * 1800.0
		var s := rng.randf_range(0.4, 1.6)
		mm.set_instance_transform(i, Transform3D(Basis().scaled(Vector3.ONE * s), d + Vector3(15, 0, 10)))
	stars.multimesh = mm
	star_mat = StandardMaterial3D.new()
	star_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	star_mat.billboard_mode = BaseMaterial3D.BILLBOARD_ENABLED
	star_mat.albedo_color = Color(1, 1, 1, 0)
	star_mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	star_mat.disable_fog = true
	var gt := GradientTexture2D.new()
	gt.fill = GradientTexture2D.FILL_RADIAL
	gt.fill_from = Vector2(0.5, 0.5)
	gt.fill_to = Vector2(1.0, 0.5)
	var g := Gradient.new()
	g.set_color(0, Color(1, 1, 1, 1))
	g.set_color(1, Color(1, 1, 1, 0))
	gt.gradient = g
	star_mat.albedo_texture = gt
	stars.material_override = star_mat
	stars.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	add_child(stars)


func _glow(c: Color, e: float) -> StandardMaterial3D:
	var m := StandardMaterial3D.new()
	m.albedo_color = c
	m.emission_enabled = true
	m.emission = c
	m.emission_energy_multiplier = e
	m.roughness = 0.4
	return m


func _build_bars() -> void:
	# class counts of the training set, as columns rising out of the upper beach
	var d: Dictionary = data["dataset"]
	var mx := 0.0
	for v in d["train_objects"]:
		mx = maxf(mx, float(v))
	for i in d["classes"].size():
		var mi := MeshInstance3D.new()
		var bm := BoxMesh.new()
		bm.size = Vector3(1.6, 1.0, 1.6)
		mi.mesh = bm
		var bmat := StandardMaterial3D.new()
		bmat.albedo_color = Color("ece6da") if d["classes"][i] != "Plastic" else Color("d9a14a")
		bmat.roughness = 0.85
		mi.material_override = bmat
		var h := 7.0 * float(d["train_objects"][i]) / mx
		bm.size = Vector3(1.1, 1.0, 1.1)
		mi.position = Vector3(2.0 + i * 4.3, 0, 23.5)
		mi.visible = false
		add_child(mi)
		var l := Label3D.new()
		l.text = "%s\n%s" % [d["classes"][i], _thousands(int(d["train_objects"][i]))]
		l.font_size = 64
		l.pixel_size = 0.0085
		l.billboard = BaseMaterial3D.BILLBOARD_ENABLED
		l.modulate = INK
		l.outline_size = 12
		l.outline_modulate = Color(0, 0, 0, 0.6)
		l.visible = false
		add_child(l)
		bars.append({"mi": mi, "label": l, "h": h, "x": mi.position.x})


func _build_cards() -> void:
	# a deck of real photos of the dataset that lifts off the sand and sorts itself: train / valid / test
	var root := ProjectSettings.globalize_path("res://").path_join("../../data/honest").simplify_path()
	var plan := [["train", 24, Vector3(13, 0, 6)], ["valid", 6, Vector3(9.5, 0, 6)], ["test", 4, Vector3(5.5, 0, 6)]]
	var rng := RandomNumberGenerator.new()
	rng.seed = 5
	for p in plan:
		var files := DirAccess.get_files_at(root.path_join(p[0] + "/images"))
		for k in int(p[1]):
			if k >= files.size():
				break
			var img := Image.load_from_file(root.path_join(p[0] + "/images/" + files[k * 7 % files.size()]))
			if img == null:
				continue
			img.resize(256, 256)
			img.generate_mipmaps()
			var mi := MeshInstance3D.new()
			var bm := BoxMesh.new()
			bm.size = Vector3(1.6, 0.03, 1.6)
			mi.mesh = bm
			var m := StandardMaterial3D.new()
			m.albedo_texture = ImageTexture.create_from_image(img)
			m.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
			m.albedo_color = Color(0.9, 0.9, 0.9)
			mi.material_override = m
			mi.visible = false
			add_child(mi)
			var start := Vector3(rng.randf_range(2, 28), 0.02, rng.randf_range(2, 18))
			cards.append({"mi": mi, "start": start, "end": p[2] + Vector3(0, 0.05 + k * 0.06, 0),
				"spin": rng.randf_range(-PI, PI), "delay": rng.randf_range(0.0, 1.6) + (0.0 if p[0] == "train" else 0.6)})
	for p in plan:
		var l := Label3D.new()
		l.text = p[0].to_upper()
		l.font_size = 64
		l.pixel_size = 0.006
		l.billboard = BaseMaterial3D.BILLBOARD_ENABLED
		l.modulate = PAPER
		l.outline_size = 12
		l.outline_modulate = Color(0, 0, 0, 0.6)
		l.position = p[2] + Vector3(0, 2.2 if p[0] == "train" else 0.9, 0)
		l.visible = false
		add_child(l)
		cards.append({"label": l})


func _build_test_grid() -> void:
	# 40 of the 368 test photos, each with the outlines people drew on it (what the model is scored against)
	var root := ProjectSettings.globalize_path("res://").path_join("../../data/honest/test").simplify_path()
	var files := Array(DirAccess.get_files_at(root.path_join("images")))
	files.sort()
	var n := mini(40, files.size())
	for k in n:
		var f: String = files[k * files.size() / n]
		var img := Image.load_from_file(root.path_join("images/" + f))
		if img == null:
			continue
		img.convert(Image.FORMAT_RGB8)
		img.resize(384, 384, Image.INTERPOLATE_BILINEAR)
		var lf := root.path_join("labels/" + f.get_basename() + ".txt")
		if FileAccess.file_exists(lf):
			for line in FileAccess.get_file_as_string(lf).split("\n", false):
				var v := line.strip_edges().split(" ", false)
				if v.size() < 5:
					continue
				var pts := []
				if v.size() == 5:
					var cx := float(v[1]); var cy := float(v[2]); var w := float(v[3]); var h := float(v[4])
					pts = [Vector2(cx - w / 2, cy - h / 2), Vector2(cx + w / 2, cy - h / 2), Vector2(cx + w / 2, cy + h / 2), Vector2(cx - w / 2, cy + h / 2)]
				else:
					for j in range(1, v.size() - 1, 2):
						pts.append(Vector2(float(v[j]), float(v[j + 1])))
				for j in pts.size():
					_line_px(img, pts[j] * 384.0, pts[(j + 1) % pts.size()] * 384.0, Color(0.05, 0.05, 0.05), 2)
				for j in pts.size():
					_line_px(img, pts[j] * 384.0, pts[(j + 1) % pts.size()] * 384.0, PAPER, 1)
		img.generate_mipmaps()
		var mi := MeshInstance3D.new()
		var bm := BoxMesh.new()
		bm.size = Vector3(1.8, 0.03, 1.8)
		mi.mesh = bm
		var m := StandardMaterial3D.new()
		m.albedo_texture = ImageTexture.create_from_image(img)
		m.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
		m.albedo_color = Color(0.92, 0.92, 0.92)
		mi.material_override = m
		var col := k % 8
		var row := k / 8
		var end := Vector3(8.0 + col * 2.0, 0.05, 7.0 + row * 2.0)
		mi.position = end
		mi.visible = false
		add_child(mi)
		tiles.append({"mi": mi, "end": end, "delay": 0.6 + Vector2(col - 3.5, row - 2.0).length() * 0.22})


func _line_px(img: Image, a: Vector2, b: Vector2, c: Color, rad: int) -> void:
	var n := int(maxf(absf(b.x - a.x), absf(b.y - a.y))) + 1
	for i in n + 1:
		var q := a.lerp(b, float(i) / n)
		for dx in range(-rad, rad + 1):
			for dy in range(-rad, rad + 1):
				var x: int = int(q.x) + dx
				var y: int = int(q.y) + dy
				if x >= 0 and y >= 0 and x < img.get_width() and y < img.get_height():
					img.set_pixel(x, y, c)


func _animate_tiles() -> void:
	for t in tiles:
		var k := smoothstep(0.0, 1.0, clampf((st - float(t["delay"])) / 1.1, 0.0, 1.0))
		var mi: MeshInstance3D = t["mi"]
		mi.visible = k > 0.0
		mi.position = (t["end"] as Vector3) + Vector3(0, sin(PI * k) * 1.2, 0)
		mi.rotation = Vector3(PI * (1.0 - k), 0, 0)


func _build_teacher() -> void:
	teacher = MeshInstance3D.new()
	var sm := SphereMesh.new()
	sm.radius = 7.0
	sm.height = 14.0
	sm.radial_segments = 20
	sm.rings = 10
	teacher.mesh = sm
	teacher_mat = ShaderMaterial.new()
	var sh := Shader.new()
	sh.code = """
shader_type spatial;
render_mode unshaded, blend_add, cull_disabled, depth_draw_never, shadows_disabled;
uniform float fade = 1.0;
void fragment() {
	float fr = pow(1.0 - abs(dot(NORMAL, VIEW)), 2.2);
	vec2 g = fract(UV * vec2(20.0, 10.0));
	float grid = 1.0 - smoothstep(0.0, 0.06, min(min(g.x, 1.0 - g.x), min(g.y, 1.0 - g.y)));
	float scan = 0.5 + 0.5 * sin(UV.y * 40.0 - TIME * 3.0);
	ALBEDO = vec3(0.97, 0.94, 0.88) * (fr * 0.75 + grid * 0.32 + scan * 0.03) * fade;
}
"""
	teacher_mat.shader = sh
	teacher.material_override = teacher_mat
	teacher.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	teacher.position = Vector3(15, 16, -34)
	teacher.visible = false
	add_child(teacher)
	flow = MultiMeshInstance3D.new()
	var mm := MultiMesh.new()
	mm.transform_format = MultiMesh.TRANSFORM_3D
	var s := SphereMesh.new()
	s.radius = 0.09
	s.height = 0.18
	s.radial_segments = 6
	s.rings = 3
	mm.mesh = s
	mm.instance_count = 160
	flow.multimesh = mm
	flow.material_override = _glow(PAPER, 1.1)
	flow.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	flow.visible = false
	add_child(flow)


func _build_chart() -> void:
	# Pareto chart in the night sky: x = time per picture (log scale), y = names the material (F1 on test).
	# Cyan = the boards that fly within the $20 budget and that nothing else under $20 beats on both axes.
	chart = Node3D.new()
	chart.position = Vector3(15, 10, -26)
	chart.visible = false
	add_child(chart)
	var axis := _glow(Color(0.6, 0.7, 0.8), 0.6)
	for ax in [[Vector3(0, -7.5, 0), Vector3(30, 0.06, 0.06)], [Vector3(-15, 0, 0), Vector3(0.06, 15, 0.06)]]:
		var mi := MeshInstance3D.new()
		var bm := BoxMesh.new()
		bm.size = ax[1]
		mi.mesh = bm
		mi.material_override = axis
		mi.position = ax[0]
		chart.add_child(mi)
	for t in [["faster  ←  time per picture  →  slower", Vector3(0, -8.7, 0)], ["names the material ↑", Vector3(-12.2, 8.3, 0)]]:
		var l := Label3D.new()
		l.text = t[0]
		l.font_size = 64
		l.pixel_size = 0.014
		l.modulate = DIM
		l.position = t[1]
		chart.add_child(l)
	for p in data["pareto"]:
		var x := remap(log(float(p["ms"])) / log(10.0), 0.6, 3.1, -14.0, 14.0)
		var y := remap(float(p["names"]), 52.0, 80.0, -7.0, 7.0)
		chart_pts.append({"d": p, "pos": Vector3(x, y, 0), "budget": p["onboard"] and float(p["price"]) <= 20.0 and float(p["price"]) > 0.0})
	for a in chart_pts:
		var dominated := false
		if a["budget"]:
			for b in chart_pts:
				if b == a or not b["budget"]:
					continue
				var bm: float = float(b["d"]["ms"])
				var am: float = float(a["d"]["ms"])
				var bn: float = float(b["d"]["names"])
				var an: float = float(a["d"]["names"])
				if bm <= am and bn >= an and (bm < am or bn > an):
					dominated = true
					break
		a["front"] = a["budget"] and not dominated
	var front := chart_pts.filter(func(q): return q["front"])
	front.sort_custom(func(q, r): return float(q["d"]["ms"]) < float(r["d"]["ms"]))
	for a in chart_pts:
		var d: Dictionary = a["d"]
		var c: Color
		var txt: String
		var size := 44
		if a["front"]:
			c = PAPER
			txt = "%s  %s\n%s · %.1f %%" % [d["id"], d["card"], d["label"], float(d["names"])]
			size = 56
		elif a["budget"]:
			c = Color(0.62, 0.68, 0.76)
			txt = d["id"]
		elif d["onboard"]:
			c = Color("b8a9d8")
			txt = "%s  %s · %.1f %% (est., $%d)" % [d["id"], d["card"], float(d["names"]), int(d["price"])]
		else:
			c = Color(0.42, 0.45, 0.5)
			txt = "%s  %s" % [d["id"], d["label"]]
		var mi := MeshInstance3D.new()
		var sm := SphereMesh.new()
		var r := 0.5 if a["front"] else 0.3
		sm.radius = r
		sm.height = r * 2.0
		mi.mesh = sm
		mi.material_override = _glow(c, 1.6 if a["front"] else 0.5)
		mi.position = a["pos"]
		chart.add_child(mi)
		var l := Label3D.new()
		l.text = txt
		l.font_size = size
		l.pixel_size = 0.012
		l.modulate = c.lerp(INK, 0.5)
		l.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
		var nudge := {"J1": Vector3(0, 0.75, 0), "J2": Vector3(0, -0.75, 0), "L1": Vector3(-0.2, 0.0, 0),
			"C4": Vector3(0, -0.55, 0), "S5": Vector3(0, 0.55, 0), "S1": Vector3(0, -0.35, 0), "S3": Vector3(0, 0.3, 0)}
		l.position = a["pos"] + Vector3(r + 0.35, 0.0, 0) + nudge.get(d["id"], Vector3.ZERO)
		if d["id"] == "L1":
			l.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
			l.position = a["pos"] - Vector3(r + 0.35, 0, 0)
		chart.add_child(l)
		a["mi"] = mi
		a["label"] = l
	# the front: a glowing line through the cyan points
	for k in range(front.size() - 1):
		var p0: Vector3 = front[k]["pos"]
		var p1: Vector3 = front[k + 1]["pos"]
		var mi := MeshInstance3D.new()
		var bm := BoxMesh.new()
		bm.size = Vector3(0.04, 0.04, p0.distance_to(p1))
		mi.mesh = bm
		mi.material_override = _glow(PAPER, 1.0)
		var up := Vector3.UP if absf((p1 - p0).normalized().y) < 0.99 else Vector3.RIGHT
		mi.transform = Transform3D(Basis.looking_at(p1 - p0, up), (p0 + p1) / 2.0)
		chart.add_child(mi)


func _wav(path: String) -> AudioStreamWAV:
	var b := FileAccess.get_file_as_bytes(path)
	var s := AudioStreamWAV.new()
	s.format = AudioStreamWAV.FORMAT_16_BITS
	s.mix_rate = b.decode_u32(24)
	s.stereo = b.decode_u16(22) == 2
	var i := 12
	while i < b.size() - 8:
		var id := b.slice(i, i + 4).get_string_from_ascii()
		var n := b.decode_u32(i + 4)
		if id == "data":
			s.data = b.slice(i + 8, i + 8 + n)
			break
		i += 8 + n
	s.loop_mode = AudioStreamWAV.LOOP_FORWARD
	s.loop_begin = 0
	s.loop_end = s.data.size() / 2
	return s


func _build_sound() -> void:
	snd_beach = AudioStreamPlayer.new()
	snd_beach.stream = _wav("res://mission/audio/beach.wav")
	snd_beach.volume_db = -20.0
	add_child(snd_beach)
	snd_drone = AudioStreamPlayer3D.new()
	snd_drone.stream = _wav("res://mission/audio/drone.wav")
	snd_drone.volume_db = -9.0
	snd_drone.unit_size = 3.0
	snd_drone.max_db = 0.0
	snd_drone.attenuation_model = AudioStreamPlayer3D.ATTENUATION_INVERSE_DISTANCE
	snd_drone.doppler_tracking = AudioStreamPlayer3D.DOPPLER_TRACKING_IDLE_STEP
	drone.add_child(snd_drone)


# ======================================================================================== light (time of day)
func _preset(p_name: String) -> Dictionary:
	# elev / az: where the sun is (degrees); sky: brightness of the sky picture; exp: exposure
	match p_name:
		"dawn":
			return {"elev": 9.0, "az": 160.0, "col": Color(1.0, 0.72, 0.52), "en": 1.5, "sky": 0.8, "exp": 1.45, "fog": Color(0.95, 0.72, 0.62), "stars": 0.0}
		"morning":
			return {"elev": 24.0, "az": 215.0, "col": Color(1.0, 0.86, 0.72), "en": 1.45, "sky": 0.85, "exp": 1.25, "fog": Color(0.86, 0.84, 0.82), "stars": 0.0}
		"late":
			return {"elev": 40.0, "az": 235.0, "col": Color(1.0, 0.93, 0.84), "en": 1.6, "sky": 0.95, "exp": 1.2, "fog": Color(0.82, 0.86, 0.9), "stars": 0.0}
		"noon":
			return {"elev": 68.0, "az": 250.0, "col": Color(1.0, 0.98, 0.94), "en": 1.75, "sky": 1.05, "exp": 1.12, "fog": Color(0.82, 0.88, 0.94), "stars": 0.0}
		"afternoon":
			return {"elev": 34.0, "az": 285.0, "col": Color(1.0, 0.9, 0.78), "en": 1.6, "sky": 0.95, "exp": 1.22, "fog": Color(0.86, 0.85, 0.84), "stars": 0.0}
		"night":
			return {"elev": 4.0, "az": 300.0, "col": Color(0.45, 0.55, 0.85), "en": 0.18, "sky": 0.035, "exp": 1.0, "fog": Color(0.05, 0.07, 0.12), "stars": 1.0}
		"sunset":
			return {"elev": 7.0, "az": 190.0, "col": Color(1.0, 0.66, 0.42), "en": 1.9, "sky": 0.85, "exp": 1.4, "fog": Color(0.98, 0.7, 0.52), "stars": 0.0}
	return {"elev": 46.0, "az": 240.0, "col": Color(1.0, 0.95, 0.87), "en": 1.6, "sky": 1.0, "exp": 1.25, "fog": Color(0.82, 0.86, 0.9), "stars": 0.0}


func _light_now() -> Dictionary:
	if light_from.is_empty():
		return light_to
	var k := smoothstep(0.0, 1.0, light_k)
	var r := {}
	for key in light_to:
		var a = light_from[key]
		var b = light_to[key]
		r[key] = a.lerp(b, k) if a is Color else lerpf(a, b, k)
	return r


func _apply_light() -> void:
	var L := _light_now()
	var e := deg_to_rad(float(L["elev"]))
	var az := deg_to_rad(float(L["az"]))
	var to_sun := Vector3(cos(e) * sin(az), sin(e), cos(e) * cos(az))
	scenery.sun.transform = Transform3D(Basis.looking_at(-to_sun, Vector3.UP), Vector3.ZERO)
	scenery.sun.light_color = L["col"]
	scenery.sun.light_energy = L["en"]
	scenery.env.tonemap_exposure = L["exp"]
	scenery.env.fog_light_color = L["fog"]
	scenery.env.ambient_light_energy = clampf(float(L["sky"]) * 1.1, 0.15, 1.0)
	if scenery.sky.sky_material is ShaderMaterial:
		(scenery.sky.sky_material as ShaderMaterial).set_shader_parameter("energy", L["sky"])
		(scenery.sky.sky_material as ShaderMaterial).set_shader_parameter("haze", L["fog"])
	star_mat.albedo_color = Color(1, 1, 1, float(L["stars"]) * 0.95)
	stars.visible = float(L["stars"]) > 0.01


# ======================================================================================== slides
func _input(event: InputEvent) -> void:
	if loading:
		return
	if event is InputEventKey and event.pressed and not event.echo:
		var k := (event as InputEventKey).keycode
		if k in [KEY_SPACE, KEY_RIGHT, KEY_PAGEDOWN, KEY_ENTER, KEY_DOWN]:
			_go(slide + 1)
		elif k in [KEY_LEFT, KEY_PAGEUP, KEY_BACKSPACE, KEY_UP]:
			_go(slide - 1)
		elif k == KEY_R:
			_enter(slide, false)
		elif k >= KEY_0 and k <= KEY_9:
			_go(9 if k == KEY_0 else k - KEY_1)
		elif k == KEY_F:
			var full := DisplayServer.window_get_mode() == DisplayServer.WINDOW_MODE_FULLSCREEN
			DisplayServer.window_set_mode(DisplayServer.WINDOW_MODE_WINDOWED if full else DisplayServer.WINDOW_MODE_FULLSCREEN)
		elif k == KEY_ESCAPE and (event as InputEventKey).shift_pressed:
			get_tree().quit()
	elif event is InputEventMouseButton and event.pressed and (event as InputEventMouseButton).button_index == MOUSE_BUTTON_LEFT:
		_go(slide + 1)


func _go(i: int) -> void:
	i = clampi(i, 0, SLIDES.size() - 1)
	if i != slide:
		_enter(i, false)


func _enter(i: int, instant: bool) -> void:
	slide = i
	st = 0.0
	cam_from = cam.global_transform
	cam_k = 1.0 if instant else 0.0
	light_from = _light_now() if not instant and not light_to.is_empty() else {}
	light_to = _preset(SLIDES[i]["light"])
	light_k = 1.0 if instant else 0.0
	locks.clear()
	replay = {}
	var id: String = SLIDES[i]["id"]
	# defaults: everything of the other slides hidden
	for b in bars:
		b["mi"].visible = false
		b["label"].visible = false
	for c in cards:
		if c.has("mi"):
			c["mi"].visible = false
		else:
			c["label"].visible = false
	teacher.visible = false
	flow.visible = false
	for t in tiles:
		t["mi"].visible = false
	chart.visible = id == "pareto"
	for k in boards:
		boards[k].visible = false
	jetson_card.visible = false
	board_now = ""
	_set_flying(true)
	cam_focus = drone.global_position
	match id:
		"first":
			_start_replay("P1", _first_find_t("P1") - 7.0, 1.0)
			_show_board("pizero", 0.0)
		"baseline":
			_start_replay("H1", _busiest_t("H1", 25.0), 2.0)
		"teacher":
			teacher.visible = true
			flow.visible = true
			drone.position = Vector3(15, 6, 12)
		"test":
			drone.position = Vector3(15, 5.0, 4.0)
			drone.rotation = Vector3.ZERO
		"esp32cam", "esp32s3", "pizero", "jetson":
			drone.position = Vector3(7.5, 1.7, 3.0)
			drone.rotation = Vector3.ZERO
			_show_board(id, 0.35)
		"mission":
			_start_replay("P1", 0.0, 4.0)
			_show_board("pizero", 0.0)
		"sunset":
			_start_replay("P1", 1e9, 0.0)
			_show_board("pizero", 0.0)
	letterbox = letterbox if not instant else (0.0 if id == "mission" else 1.0)


func _show_board(id: String, delay: float) -> void:
	board_now = id
	var n: Node3D = jetson_card if id == "jetson" else boards.get(id)
	if n == null:
		return
	n.visible = true
	n.set_meta("delay", delay)


func _busiest_t(opt: String, window: float) -> float:
	# start time of the stretch of the flight where the model drew the most outlines
	if not recs.has(opt):
		return 0.0
	var ts := []
	for d in recs[opt]["dets"]:
		ts.append(float(d["t"]))
	var best := 0
	var best_t := 0.0
	var j := 0
	for i in ts.size():
		while j < ts.size() and ts[j] < ts[i] + window:
			j += 1
		if j - i > best:
			best = j - i
			best_t = ts[i]
	return maxf(0.0, best_t - 1.0)


func _first_find_t(opt: String) -> float:
	if not recs.has(opt):
		return 0.0
	for d in recs[opt]["dets"]:
		if float(d["score"]) > 0.6:
			return float(d["t"])
	return 10.0


func _start_replay(opt: String, t0: float, speed: float) -> void:
	if not recs.has(opt):
		return
	var r: Dictionary = recs[opt]
	replay = {"rec": r, "t0": clampf(t0, 0.0, float(r["t_end"])), "speed": speed, "start": 0.0, "opt": opt}


func _rt() -> float:
	if replay.is_empty():
		return 0.0
	var r: Dictionary = replay["rec"]
	return clampf(float(replay["t0"]) + maxf(0.0, st - float(replay["start"])) * float(replay["speed"]), 0.0, float(r["t_end"]))


func _path_at(r: Dictionary, t: float) -> Array:
	var p: Array = r["path"]
	var lo := 0
	var hi := p.size() - 1
	while hi - lo > 1:
		var mid := (lo + hi) / 2
		if float(p[mid][0]) <= t:
			lo = mid
		else:
			hi = mid
	var a: Array = p[lo]
	var b: Array = p[hi]
	var k := clampf((t - float(a[0])) / maxf(float(b[0]) - float(a[0]), 0.001), 0.0, 1.0)
	return [Vector3(a[1], a[2], a[3]).lerp(Vector3(b[1], b[2], b[3]), k), lerp_angle(float(a[4]), float(b[4]), k)]


func _set_flying(on: bool) -> void:
	drone_flying = on
	for p in props:
		p.visible = not on
	for d in discs:
		d.visible = on


# ======================================================================================== per frame
func _process(delta: float) -> void:
	if loading:
		hud.queue_redraw()
		return
	st += delta
	cam_k = minf(1.0, cam_k + delta / BLEND)
	light_k = minf(1.0, light_k + delta / 2.5)
	_update(delta)
	if auto:
		_auto_step()


func _update(delta: float) -> void:
	_apply_light()
	var id: String = SLIDES[slide]["id"]
	var lb := 0.0 if id == "mission" else 1.0
	letterbox = move_toward(letterbox, lb, delta * 0.8)
	var target := Transform3D()
	match id:
		"dawn":
			# low over the sand by the water; the drone crosses the frame, its shadow on the beach
			var k := smoothstep(0.0, 1.0, clampf(st / 13.0, 0.0, 1.0))
			var f := clampf((st - 2.0) / 10.0, 0.0, 1.0)
			drone.position = Vector3(-5.0 + 40.0 * f, 1.7 + 0.8 * f, 1.6)
			drone.rotation = Vector3(0.0, -PI / 2.0, 0.0)
			var eye := Vector3(1.0 + 2.0 * k, 0.6 + 0.5 * k, 1.4)
			target = _look(eye, Vector3(26.0, 2.2 + 0.6 * k, -1.5))
		"first":
			# behind the drone, then down into its own camera for the first find
			_drive_replay()
			target = _mix(_chase(4.2, 7.2, -0.55, delta), _drone_eye(), (st - 2.5) / 3.5)
		"baseline":
			_drive_replay()
			target = _drone_eye()
		"mission":
			_drive_replay()
			target = _chase(8.0, 6.5, -0.55 + st * 0.06, delta)
		"data":
			drone.position = Vector3(15, 7.5, 2.0)
			_animate_data()
			var eye := Vector3(9.0 + 3.0 * sin(st * 0.08), 12.0, -9.0)
			target = _look(eye, Vector3(9.0, 1.5, 12))
		"teacher":
			drone.position = Vector3(15 + 1.5 * sin(st * 0.4), 6.0, 12.0)
			_animate_teacher()
			var eye := Vector3(5.0 + st * 0.3, 4.0, 24.0)
			target = _look(eye, Vector3(15, 10, -14))
		"test":
			_animate_tiles()
			drone.position = Vector3(15.0 + 2.0 * sin(st * 0.25), 5.0, 4.0 + st * 0.35)
			var k := smoothstep(0.0, 1.0, clampf(st / 13.0, 0.0, 1.0))
			target = _look(Vector3(15.0 + 3.0 * k, 11.0 - 3.0 * k, -1.0 + 3.0 * k), Vector3(15.0, 0.0, 11.0))
		"esp32cam", "esp32s3", "pizero", "jetson":
			target = _board_slide(delta)
		"pareto":
			drone.position = Vector3(30, 3, 30)
			var ang := -0.22 + st * 0.02
			var c := chart.global_position
			var eye := c + Vector3(-7.0, 0.0, 0.0) + Vector3(sin(ang) * 37.0, 1.0, cos(ang) * 37.0)
			target = _look(eye, c + Vector3(-7.5, -1.2, 0))
			if st > 2.0 and locks.size() == 0:
				_lock("Bright: nothing under $20 is faster and better", "Raspberry Pi Zero 2 W", Vector2(0.05, 0.17), true)
			if st > 3.5 and locks.size() == 1:
				_lock("Lavender: above budget, published speeds", "Jetson · Pi 5 + AI HAT+", Vector2(0.05, 0.28), true)
		"sunset":
			_drive_replay()
			var k := smoothstep(0.0, 1.0, clampf(st / 14.0, 0.0, 1.0))
			drone.position = Vector3(14.0, 3.0 + st * 0.25, 7.0 - st * 2.2)
			drone.rotation = Vector3.ZERO
			var eye := Vector3(16.0, 2.2 + 2.5 * k, 15.0 + 3.0 * k)
			target = _look(eye, Vector3(15.0, 1.0, -12.0))
	# props spin, discs follow
	for d in discs:
		d.rotate_y(delta * 30.0)
	# camera: fly from the previous slide's view along an arc
	var k2 := smoothstep(0.0, 1.0, cam_k)
	var xf := cam_from.interpolate_with(target, k2)
	xf.origin += Vector3.UP * sin(PI * k2) * cam_from.origin.distance_to(target.origin) * 0.12
	cam.global_transform = xf
	_draw_lines()
	_update_board_anim(delta)
	hud.queue_redraw()


func _look(eye: Vector3, at: Vector3, up := Vector3.UP) -> Transform3D:
	return Transform3D(Basis.looking_at(at - eye, up), eye)


func _chase(back: float, eye_h: float, side: float, delta: float) -> Transform3D:
	cam_focus = cam_focus.lerp(drone.global_position, 1.0 - exp(-delta * 2.5))
	var eye := Vector3(cam_focus.x + sin(side) * back, eye_h, cam_focus.z + cos(side) * back)
	var under := Vector3(cam_focus.x, 0.0, cam_focus.z)
	return _look(eye, cam_focus.lerp(under, 0.62))


func _drone_eye() -> Transform3D:
	# what the drone's own downward camera sees (the picture the model gets), image top = direction of flight
	var p := drone.global_position
	var fwd := Vector3(-sin(drone.rotation.y), 0.0, -cos(drone.rotation.y))
	var eye := p + Vector3(0, -0.3, 0) - fwd * 0.4
	return Transform3D(Basis.looking_at(Vector3(p.x, 0.0, p.z) + fwd * 0.6 - eye, fwd), eye)


func _mix(a: Transform3D, b: Transform3D, k: float) -> Transform3D:
	return a.interpolate_with(b, smoothstep(0.0, 1.0, clampf(k, 0.0, 1.0)))


func _drive_replay() -> void:
	if replay.is_empty():
		return
	var pa := _path_at(replay["rec"], _rt())
	drone.global_position = pa[0]
	drone.rotation.y = pa[1]


# ======================================================================================== slide animations
func _animate_data() -> void:
	for b in bars:
		var k := smoothstep(0.0, 1.0, clampf((st - 0.8 - b["x"] * 0.03) / 1.6, 0.0, 1.0))
		var h: float = maxf(0.01, b["h"] * k)
		var mi: MeshInstance3D = b["mi"]
		mi.visible = true
		mi.scale = Vector3(1, h, 1)
		mi.position.y = h / 2.0
		var l: Label3D = b["label"]
		l.visible = k > 0.6
		l.position = Vector3(b["x"], h + 1.1, 23.5)
	for c in cards:
		if not c.has("mi"):
			c["label"].visible = st > 6.5
			continue
		var k := smoothstep(0.0, 1.0, clampf((st - 4.0 - float(c["delay"])) / 1.8, 0.0, 1.0))
		var mi: MeshInstance3D = c["mi"]
		mi.visible = true
		var p: Vector3 = (c["start"] as Vector3).lerp(c["end"], k)
		p.y += sin(PI * k) * 4.0
		mi.position = p
		mi.rotation = Vector3(sin(PI * k) * 0.6, float(c["spin"]) * (1.0 - k), 0)
	var ds: Dictionary = data["dataset"]
	if st > 3.0 and locks.size() == 0:
		var tobj: Array = ds["train_objects"]
		_lock("Imbalance, training set", "Plastic %.1f× Wood" % (float(tobj[5]) / float(tobj[6])), Vector2(0.7, 0.17), false,
			"balanced with copy-paste of rare classes")
	if st > 7.0 and locks.size() == 1:
		_lock("Train · valid · test", "%s · %s · %s" % [_thousands(int(ds["train"])), _thousands(int(ds["valid"])), _thousands(int(ds["test"]))],
			Vector2(0.7, 0.3), false, "whole filming spots kept apart · %d leaks" % int(ds["leaks"]))
	if st > 9.5 and locks.size() == 2:
		var lk: Dictionary = ds["leak_box_map50"]
		_lock("Box mAP50, leaky split vs honest split", "%.1f → %.1f" % [lk["official"], lk["honest"]], Vector2(0.7, 0.43), false,
			"the official split flatters every model")


func _animate_teacher() -> void:
	teacher.rotation.y = st * 0.12
	teacher_mat.set_shader_parameter("fade", clampf(st / 1.5, 0.0, 1.0))
	var a := teacher.global_position + Vector3(0, -6.0, 4.0)
	var b := drone.global_position + Vector3(0, 0.1, 0)
	var ctrl := (a + b) / 2.0 + Vector3(0, 6.0, 0)
	var mm := flow.multimesh
	for i in mm.instance_count:
		var t := fmod(st * 0.35 + float(i) / mm.instance_count, 1.0)
		var on := st > 1.5
		var p := a.lerp(ctrl, t).lerp(ctrl.lerp(b, t), t)
		p += Vector3(sin(i * 12.9) * 0.4, cos(i * 7.3) * 0.4, sin(i * 3.1) * 0.4) * (1.0 - t)
		var s := 0.0 if not on else (0.5 + 0.5 * sin(PI * t)) * 1.4
		mm.set_instance_transform(i, Transform3D(Basis().scaled(Vector3.ONE * maxf(s, 0.001)), p))
	var lines: Array = data["contributions"]
	for k in lines.size():
		if st > 2.5 + k * 2.2 and locks.size() == k:
			var short := ["Teacher → student", "Copy-paste balancing", "Two-step on the chip", "Zero-shot, for comparison"]
			_lock(short[k], lines[k]["result"], Vector2(0.05, 0.16 + k * 0.125), true, lines[k]["what"])


func _board_slide(delta: float) -> Transform3D:
	# close-up: the board slots into the pod; then the drone climbs and flies a pass with that brain
	var id: String = SLIDES[slide]["id"]
	var c: Dictionary = data["cards"][id]
	var opt: String = c["option"]
	var t_fly := 7.0
	if st < t_fly:
		drone.position = Vector3(7.5, 1.7 + 0.04 * sin(st * 2.0), 3.0)
		drone.rotation.y = 0.0
		cam_focus = drone.global_position
		var p := pod.global_position + Vector3(0, -0.02, 0)
		var dolly := lerpf(1.3, 0.2, smoothstep(0.0, 1.0, clampf((st - 0.3) / 3.6, 0.0, 1.0)))
		var eye := p + Vector3(0.7, -0.32, 0.62).normalized() * dolly
		if st > 1.4 and locks.size() == 0:
			_lock("Board · " + str(c["price"]), c["name"], Vector2(0.05, 0.17), true)
		if st > 2.2 and locks.size() == 1:
			_lock("How it works", c["how"], Vector2(0.05, 0.26), true)
		return _look(eye, p + Vector3(0, 0.0, 0))
	if replay.is_empty() or replay.get("opt", "") != opt:
		_start_replay(opt, _busiest_t(opt, 30.0), 3.0)
		replay["start"] = st
		cam_k = 1.0                      # hard cut from the close-up to the flight
		# numbers of this card (PDF grid order): accuracy, FPS level, p95, memory, energy
		var fps := 1000.0 / float(c["ms"])
		var lv := _level(c["category"], fps)
		var est := "" if c.get("ms_measured", false) else " (est.)"
		var y := 0.37
		_lock("Finds / names the material (test)", "%.1f / %.1f %%" % [c["finds"], c["names"]], Vector2(0.05, y), true)
		y += 0.09
		_lock("False alarms", "%.1f per 100 m²" % float(c["fa"]), Vector2(0.05, y), true)
		y += 0.09
		_lock("Speed" + est, "%s FPS  ·  level %d (%s)" % [_fmt_fps(fps), lv, c["category"]], Vector2(0.05, y), true)
		y += 0.09
		var me := []
		for v in [c["ram"], c["energy"]]:
			if str(v) != "-":
				me.append(str(v))
		if not me.is_empty():
			_lock("Memory · energy", "  ·  ".join(me), Vector2(0.05, y), true)
			y += 0.09
		if c.has("note"):
			_lock("Note", c["note"], Vector2(0.05, y), true)
	_drive_replay()
	return _mix(_chase(4.2, 7.2, -0.6, delta), _drone_eye(), (st - t_fly - 2.0) / 2.5)


func _level(cat: String, fps: float) -> int:
	var t: Array = data["barème"][cat]["fps"]
	if fps >= float(t[0]):
		return 1
	if fps >= float(t[1]):
		return 2
	if fps >= float(t[2]):
		return 3
	return 4


func _fmt_fps(f: float) -> String:
	return "%.0f" % f if f >= 10.0 else "%.1f" % f


func _update_board_anim(_delta: float) -> void:
	if board_now == "":
		return
	var n: Node3D = jetson_card if board_now == "jetson" else boards.get(board_now)
	if n == null:
		return
	var d: float = n.get_meta("delay", 0.0)
	var k := clampf((st - d) / 0.9, 0.0, 1.0)
	var e := 1.0 + 2.70158 * pow(k - 1.0, 3) + 1.70158 * pow(k - 1.0, 2)     # ease out back: the "snap"
	var rest := Vector3(0, -0.004 - float(n.get_meta("h", 0.01)) * 0.5, 0) if board_now != "jetson" else Vector3(0, -0.06, 0)
	n.position = rest + Vector3(0.35, -0.12, 0.25) * (1.0 - e)
	n.rotation = Vector3(PI if board_now != "jetson" else 0.0, (1.0 - e) * 1.2, 0.0)


# ======================================================================================== outlines on the sand
func _draw_lines() -> void:
	im.clear_surfaces()
	if replay.is_empty():
		return
	var r: Dictionary = replay["rec"]
	var t := _rt()
	var far := cam.global_position.y > 15.0
	var w := 0.045 if not far else 0.12
	var started := false
	# found items: rings (cyan = right material, amber = wrong), false alarms: red crosses
	var correct: Array = r["final_correct"]
	for f in r["finds"]:
		if float(f["t"]) > t:
			break
		var it: Dictionary = r["layout"][int(f["i"])]
		var c: Color = ACCENT if correct[int(f["i"])] else AMBER
		var age := t - float(f["t"])
		var pulse := 1.0 + 0.6 * exp(-age * 4.0)
		var rad := maxf(float(it["w"]), float(it["h"])) * 0.62 * pulse + 0.06
		if not started:
			im.surface_begin(Mesh.PRIMITIVE_TRIANGLES)
			started = true
		_ribbon(_circle(Vector3(it["x"], 0.03, it["z"]), rad, 14 if age > 2.0 else 28), w * 0.8, Color(c, 0.85), true)
	for fa in r["false_alarms"]:
		if float(fa["t"]) > t:
			break
		if not started:
			im.surface_begin(Mesh.PRIMITIVE_TRIANGLES)
			started = true
		var p := Vector3(fa["x"], 0.03, fa["z"])
		_ribbon(PackedVector3Array([p + Vector3(-0.18, 0, -0.18), p + Vector3(0.18, 0, 0.18)]), w, Color(RED, 0.9), false)
		_ribbon(PackedVector3Array([p + Vector3(-0.18, 0, 0.18), p + Vector3(0.18, 0, -0.18)]), w, Color(RED, 0.9), false)
	# the model's live outlines (what it drew on each picture), with the lock-on snap
	for d in r["dets"]:
		var t0 := float(d["t"])
		if t0 > t:
			break
		var dead := float(d["dead"])
		if t > dead + FADE_OUT * maxf(1.0, float(replay["speed"])):
			continue
		var a := clampf((t - t0) / 0.25, 0.0, 1.0) * clampf(1.0 - (t - dead) / (FADE_OUT * maxf(1.0, float(replay["speed"]))), 0.0, 1.0)
		if a <= 0.0:
			continue
		var g := Vector3(d["g"][0], 0.035, d["g"][1])
		var pts := PackedVector3Array()
		for q in d["poly"]:
			pts.append(Vector3(q[0], 0.035, q[1]))
		if pts.size() < 3:
			pts = _circle(g, 0.17, 24)
		var lk := pow(1.0 - clampf((t - t0) / (LOCK_TIME * maxf(1.0, float(replay["speed"]) * 0.5)), 0.0, 1.0), 3.0)
		var s := 1.0 + 0.4 * lk
		for k in pts.size():
			pts[k] = g + (pts[k] - g) * s
		if not started:
			im.surface_begin(Mesh.PRIMITIVE_TRIANGLES)
			started = true
		_ribbon(pts, w * 2.4, Color(0, 0, 0, 0.28 * a), true)
		for q in pts.size():
			pts[q].y += 0.004
		_ribbon(pts, w * 0.9, Color(PAPER.r * 1.15, PAPER.g * 1.15, PAPER.b * 1.15, a), true)
	if started:
		im.surface_end()


func _circle(c: Vector3, r: float, n: int) -> PackedVector3Array:
	var pts := PackedVector3Array()
	for i in n:
		var a := TAU * i / n
		pts.append(c + Vector3(cos(a) * r, 0, sin(a) * r))
	return pts


func _ribbon(pts: PackedVector3Array, w: float, c: Color, closed: bool) -> void:
	var n := pts.size()
	if n < 2:
		return
	var m := n if closed else n - 1
	for i in m:
		var a := pts[i]
		var b := pts[(i + 1) % n]
		var d := b - a
		d.y = 0
		if d.length() < 1e-5:
			continue
		var side := Vector3(-d.z, 0, d.x).normalized() * w * 0.5
		im.surface_set_color(c)
		im.surface_add_vertex(a - side)
		im.surface_add_vertex(a + side)
		im.surface_add_vertex(b + side)
		im.surface_add_vertex(a - side)
		im.surface_add_vertex(b + side)
		im.surface_add_vertex(b - side)


# ======================================================================================== HUD (2D overlay)
# Film-title typography: Instrument Serif for headlines and figures, Instrument Sans for labels and text.
# Text sits on the picture over soft shade; hairlines, no boxes.
func _build_hud() -> void:
	var layer := CanvasLayer.new()
	add_child(layer)
	hud = Control.new()
	hud.set_anchors_preset(Control.PRESET_FULL_RECT)
	hud.mouse_filter = Control.MOUSE_FILTER_IGNORE
	hud.draw.connect(_draw_hud)
	layer.add_child(hud)
	var dir := "res://mission/fonts/"
	serif = _font_file(dir + "InstrumentSerif-Regular.ttf", "Georgia")
	serif_it = _font_file(dir + "InstrumentSerif-Italic.ttf", "Georgia")
	var sv := _font_file(dir + "InstrumentSans-Variable.ttf", "Segoe UI")
	sans = _weight(sv, 430, 0)
	sans_med = _weight(sv, 540, 0)
	caps = _weight(sv, 620, 2)
	font = sans
	bold = sans_med


func _font_file(path: String, fallback: String) -> Font:
	var f := FontFile.new()
	if FileAccess.file_exists(path) and f.load_dynamic_font(path) == OK:
		f.antialiasing = TextServer.FONT_ANTIALIASING_GRAY
		f.hinting = TextServer.HINTING_LIGHT
		f.subpixel_positioning = TextServer.SUBPIXEL_POSITIONING_AUTO
		return f
	var s := SystemFont.new()
	s.font_names = PackedStringArray([fallback])
	return s


func _weight(base: Font, w: int, tracking: int) -> FontVariation:
	var v := FontVariation.new()
	v.base_font = base
	v.variation_opentype = {TextServerManager.get_primary_interface().name_to_tag("wght"): w}
	v.spacing_glyph = tracking
	return v


func _style_labels3d() -> void:
	for n in find_children("*", "Label3D", true, false):
		var l := n as Label3D
		if l.font == null:
			l.font = sans_med
		l.outline_size = mini(l.outline_size, 6)
		l.outline_modulate = Color(0, 0, 0, 0.35)


func _lock(title: String, value: String, at: Vector2, left := false, note := "") -> void:
	title = title.replace("->", "→")
	value = value.replace("->", "→").replace("m2", "m²")
	note = note.replace("->", "→")
	locks.append({"title": title, "value": value, "at": at, "born": st, "left": left, "note": note})


func _thousands(n: int) -> String:
	var s := str(n)
	var out := ""
	while s.length() > 3:
		out = "," + s.substr(s.length() - 3) + out
		s = s.substr(0, s.length() - 3)
	return s + out


func _text(f: Font, pos: Vector2, s: String, size: float, col: Color, w := -1.0, align := HORIZONTAL_ALIGNMENT_LEFT, halo := 0.14) -> void:
	var fs := maxi(8, int(size))
	hud.draw_string_outline(f, pos, s, align, w, fs, maxi(2, int(size * (0.14 if halo < 0.3 else 0.4))), Color(0, 0, 0, halo * col.a))
	hud.draw_string(f, pos, s, align, w, fs, col)


func _shade(r: Rect2, a0: float, a1: float, horizontal: bool) -> void:
	# soft black gradient behind text: a0 at the left / bottom edge, a1 at the right / top edge
	var c0 := Color(0, 0, 0, a0)
	var c1 := Color(0, 0, 0, a1)
	var pts := PackedVector2Array([r.position, Vector2(r.end.x, r.position.y), r.end, Vector2(r.position.x, r.end.y)])
	var cols := PackedColorArray([c0, c1, c1, c0]) if horizontal else PackedColorArray([c1, c1, c0, c0])
	hud.draw_polygon(pts, cols)


func _ease(x: float) -> float:
	x = clampf(x, 0.0, 1.0)
	return 1.0 - pow(1.0 - x, 3.0)


func _draw_hud() -> void:
	var sz := hud.size
	var u := sz.y / 1080.0
	if loading:
		hud.draw_rect(Rect2(Vector2.ZERO, sz), Color("0d0e10"))
		_text(serif, Vector2(0, sz.y * 0.5), "SandScan", 112 * u, PAPER, sz.x, HORIZONTAL_ALIGNMENT_CENTER)
		var dots := ".".repeat(int(Time.get_ticks_msec() / 400) % 4)
		_text(caps, Vector2(0, sz.y * 0.5 + 54 * u), (load_msg + dots).to_upper(), 13 * u, MUTED, sz.x, HORIZONTAL_ALIGNMENT_CENTER)
		return
	var s: Dictionary = SLIDES[slide]
	var id: String = s["id"]
	var bar := (sz.y - sz.x / 2.39) * 0.5 * letterbox
	# shade where text will sit
	var has_left := false
	var has_right := false
	for L in locks:
		if L["at"].x < 0.5:
			has_left = true
		else:
			has_right = true
	_shade(Rect2(0, sz.y * 0.58, sz.x, sz.y * 0.42), 0.5, 0.0, false)
	if has_left:
		_shade(Rect2(0, 0, sz.x * 0.5, sz.y), 0.42, 0.0, true)
	if has_right or id in ["mission", "sunset"]:
		_shade(Rect2(sz.x * 0.5, 0, sz.x * 0.5, sz.y), 0.0, 0.42, true)
	# chips first, so the type sits above them
	if not replay.is_empty() and id in ["first", "baseline", "esp32cam", "esp32s3", "pizero", "jetson", "mission"]:
		_draw_det_chips(u)
	if bar > 0.5:
		hud.draw_rect(Rect2(0, 0, sz.x, bar), Color.BLACK)
		hud.draw_rect(Rect2(0, sz.y - bar, sz.x, bar), Color.BLACK)
	# title block, bottom left: chapter mark, then the headline
	var x0 := 84 * u
	var base := sz.y - bar - 66 * u
	var k := _ease((st - 0.5) / 0.9)
	var rise := (1.0 - k) * 14 * u
	var chap := "%02d   %s" % [slide + 1, str(s["chapter"]).to_upper()]
	if s["title"] != "":
		_text(serif, Vector2(x0 - 6 * u, base - 62 * u + rise), s["title"], 132 * u, Color(PAPER, k))
		_text(serif_it, Vector2(x0, base + 6 * u + rise), s["line"], 34 * u, Color(PAPER, _ease((st - 1.1) / 0.9)))
		_text(caps, Vector2(x0, base - 196 * u + rise), chap, 13 * u, Color(MUTED, k * MUTED.a))
	else:
		_text(caps, Vector2(x0, base - 70 * u + rise), chap, 13 * u, Color(MUTED, k * MUTED.a))
		_text(serif, Vector2(x0 - 2 * u, base + rise), s["line"], 58 * u, Color(PAPER, k))
	for L in locks:
		_draw_lock(L, sz, u)
	if id == "mission":
		_draw_mission_panel(sz, u, bar)
	if id == "test":
		_draw_test_panel(sz, u)
	if id == "sunset":
		_draw_credits(sz, u, bar)
	_text(caps, Vector2(sz.x - 220 * u, sz.y - bar - 30 * u), "%02d / %02d" % [slide + 1, SLIDES.size()], 11 * u, Color(MUTED, 0.5), 140 * u, HORIZONTAL_ALIGNMENT_RIGHT)


func _draw_lock(L: Dictionary, sz: Vector2, u: float) -> void:
	var age := st - float(L["born"])
	if age < 0.0:
		return
	var a := _ease(age / 0.7)
	var rise := (1.0 - a) * 12 * u
	var p := Vector2(L["at"].x * sz.x, L["at"].y * sz.y)
	var title: String = L["title"]
	var value: String = L["value"]
	var rule_w := 32 * u * _ease(age / 0.45)
	hud.draw_line(p, p + Vector2(rule_w, 0), Color(PAPER, 0.55 * a), maxf(1.0, u))
	var w := sz.x * (0.42 if L["at"].x < 0.5 else 0.3)
	if value == "":
		_text(sans, p + Vector2(0, 32 * u + rise), title, 23 * u, Color(PAPER, a), w)
		return
	_text(caps, p + Vector2(0, 24 * u + rise), title.to_upper(), 12 * u, Color(MUTED, a * MUTED.a), w)
	_text(serif, p + Vector2(-2 * u, 66 * u + rise), value, 42 * u, Color(PAPER, a), w)
	if L.get("note", "") != "":
		_text(sans, p + Vector2(0, 90 * u + rise), L["note"], 15 * u, Color(PAPER, 0.8 * a), w, HORIZONTAL_ALIGNMENT_LEFT, 0.4)


func _draw_det_chips(u: float) -> void:
	# the model's answer next to its newest outlines: a hairline leader and small caps, no badge
	var r: Dictionary = replay["rec"]
	var t := _rt()
	var n := 0
	var bar := (hud.size.y - hud.size.x / 2.39) * 0.5 * letterbox
	for i in range(r["dets"].size() - 1, -1, -1):
		var d: Dictionary = r["dets"][i]
		var t0 := float(d["t"])
		if t0 > t:
			continue
		if t - t0 > 1.6 * maxf(1.0, float(replay["speed"])) or n >= 3:
			break
		var g := Vector3(d["g"][0], 0.05, d["g"][1])
		if cam.is_position_behind(g):
			continue
		var sp := cam.unproject_position(g)
		if sp.y < bar + 70 * u or sp.y > hud.size.y - bar - 150 * u or sp.x < 0 or sp.x > hud.size.x - 220 * u:
			continue
		var a := _ease((t - t0) / (0.4 * maxf(1.0, float(replay["speed"]))))
		var elbow := sp + Vector2(30 * u, -40 * u)
		var c := Color(PAPER, 0.95 * a)
		var sh := Color(0, 0, 0, 0.35 * a)
		hud.draw_line(sp, elbow, sh, maxf(2.0, 3.4 * u), true)
		hud.draw_line(elbow, elbow + Vector2(16 * u * a, 0), sh, maxf(2.0, 3.4 * u), true)
		hud.draw_line(sp, elbow, c, maxf(1.0, 1.3 * u), true)
		hud.draw_line(elbow, elbow + Vector2(16 * u * a, 0), c, maxf(1.0, 1.3 * u), true)
		hud.draw_circle(sp, 3.6 * u, sh)
		hud.draw_circle(sp, 2.6 * u, c)
		var name := str(d["name"]).to_upper()
		_text(caps, elbow + Vector2(22 * u, 5 * u), name, 13 * u, c, -1.0, HORIZONTAL_ALIGNMENT_LEFT, 0.6)
		if float(d["score"]) >= 0.0:
			var nw := caps.get_string_size(name, HORIZONTAL_ALIGNMENT_LEFT, -1, int(13 * u)).x
			_text(sans_med, elbow + Vector2(30 * u + nw, 5 * u), "%d%%" % int(round(float(d["score"]) * 100.0)), 13 * u, Color(PAPER, 0.8 * a), -1.0, HORIZONTAL_ALIGNMENT_LEFT, 0.6)
		n += 1


func _counts_at(r: Dictionary, t: float) -> Array:
	var found := 0
	var right := 0
	var fa := 0
	for f in r["finds"]:
		if float(f["t"]) <= t:
			found += 1
			if r["final_correct"][int(f["i"])]:
				right += 1
	for x in r["false_alarms"]:
		if float(x["t"]) <= t:
			fa += 1
	return [found, right, fa]


func _draw_mission_panel(sz: Vector2, u: float, bar: float) -> void:
	if replay.is_empty():
		return
	var r: Dictionary = replay["rec"]
	var t := _rt()
	var c := _counts_at(r, t)
	var w := 340 * u
	var x := sz.x - w - 84 * u
	var y := bar + 70 * u
	_text(caps, Vector2(x, y), "MISSION   %s" % str(data["cards"]["pizero"]["name"]).to_upper(), 12 * u, Color(MUTED, MUTED.a))
	y += 18 * u
	var rows := [["Litter on the beach", str(int(r["counts"]["total"]))], ["Found", str(c[0])], ["Right material", str(c[1])],
		["False alarms", str(c[2])], ["Flight time", "%d:%02d" % [int(t) / 60, int(t) % 60]]]
	for row in rows:
		hud.draw_line(Vector2(x, y), Vector2(x + w, y), Color(PAPER, 0.22), maxf(1.0, u))
		_text(sans, Vector2(x, y + 33 * u), row[0], 17 * u, Color(PAPER, 0.78))
		_text(serif, Vector2(x, y + 36 * u), row[1], 34 * u, PAPER, w, HORIZONTAL_ALIGNMENT_RIGHT)
		y += 50 * u
	hud.draw_line(Vector2(x, y), Vector2(x + w, y), Color(PAPER, 0.22), maxf(1.0, u))
	# minimap: where the litter is, what was found
	var mh := w * float(beach["depth_m"]) / float(beach["width_m"])
	var my := y + 24 * u
	hud.draw_rect(Rect2(x, my, w, mh), Color(0, 0, 0, 0.22))
	hud.draw_rect(Rect2(x, my, w, mh), Color(PAPER, 0.35), false, maxf(1.0, u))
	var finds := {}
	for f in r["finds"]:
		if float(f["t"]) <= t:
			finds[int(f["i"])] = true
	for i in r["layout"].size():
		var it: Dictionary = r["layout"][i]
		var pnt := Vector2(x + it["x"] / float(beach["width_m"]) * w, my + it["z"] / float(beach["depth_m"]) * mh)
		if finds.has(i):
			hud.draw_circle(pnt, 2.8 * u, ACCENT if r["final_correct"][i] else AMBER)
		else:
			hud.draw_circle(pnt, 1.8 * u, Color(PAPER, 0.45))
	var dp := drone.global_position
	hud.draw_arc(Vector2(x + dp.x / float(beach["width_m"]) * w, my + dp.z / float(beach["depth_m"]) * mh), 6 * u, 0, TAU, 24, PAPER, maxf(1.0, 1.5 * u), true)
	_text(serif_it, Vector2(x, my + mh + 30 * u), "Replay of a recorded flight, ×%d" % int(replay["speed"]), 19 * u, Color(PAPER, 0.9), -1.0, HORIZONTAL_ALIGNMENT_LEFT, 0.5)


func _draw_test_panel(sz: Vector2, u: float) -> void:
	var t: Dictionary = data["test"]
	if st > 1.5 and locks.size() == 0:
		_lock("Scored against the outlines people drew", "%d never-seen images" % int(data["dataset"]["test"]), Vector2(0.05, 0.17), true)
	if st > 3.0 and locks.size() == 1:
		_lock("Mask mAP50 · %s" % t["model"], "%.1f %%" % float(t["mask_map50"]), Vector2(0.05, 0.27), true)
	if st > 4.2 and locks.size() == 2:
		_lock("Box mAP50", "%.1f %%" % float(t["box_map50"]), Vector2(0.05, 0.37), true)
	if st > 5.4 and locks.size() == 3:
		_lock("Mask mAP50-95 (validation)", "%.1f %%" % float(t["val_mask_map50_95"]), Vector2(0.05, 0.47), true)
	if st > 6.6 and locks.size() == 4:
		_lock("Finds · names · false alarms per 100 m²", "%.1f  ·  %.1f  ·  %.1f" % [t["finds"], t["names"], t["fa"]], Vector2(0.05, 0.57), true)


func _draw_credits(sz: Vector2, u: float, bar: float) -> void:
	var a := _ease((st - 3.0) / 1.4)
	var x := sz.x - 640 * u
	var y := bar + 70 * u
	_text(caps, Vector2(x, y), "CREDITS", 12 * u, Color(MUTED, a * MUTED.a))
	hud.draw_line(Vector2(x, y + 14 * u), Vector2(x + 32 * u * a, y + 14 * u), Color(PAPER, 0.55 * a), maxf(1.0, u))
	y += 46 * u
	for line in data["credits"]:
		_text(sans, Vector2(x, y), line, 15 * u, Color(PAPER, 0.82 * a), 620 * u)
		y += 25 * u
	_text(caps, Vector2(x, y + 10 * u), "TYPE   INSTRUMENT SERIF · INSTRUMENT SANS (OFL)", 11 * u, Color(MUTED, a * MUTED.a))


# ======================================================================================== auto test
func _auto_step() -> void:
	var dur: float = SLIDES[slide]["dur"]
	for frac in [0.18, 0.4, 0.95]:
		var at: float = dur * frac
		if st - get_process_delta_time() < at and st >= at:
			var img := get_viewport().get_texture().get_image()
			img.save_png(auto_dir.path_join("slide_%02d_%s_%d.png" % [slide + 1, SLIDES[slide]["id"], int(frac * 100)]))
	if st >= dur:
		print("slide %d %s: %d FPS" % [slide + 1, SLIDES[slide]["id"], Engine.get_frames_per_second()])
		if slide + 1 >= SLIDES.size():
			get_tree().quit()
		else:
			_go(slide + 1)
