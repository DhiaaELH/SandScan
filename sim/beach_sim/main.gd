extends Node3D
## Beach litter drone simulation.
## Fly a drone over a virtual beach made from REAL drone photos (never-seen TEST split), the AI "brain"
## (tiny ESP32 model, emulated ESP32, real ESP32 over USB, or YOLO on the GPU) detects the litter live,
## and the simulation scores it automatically because it knows where every piece was placed.
##
## Start the brain server first:  python scripts/brain_server.py --brains "..."
## Keys: W/S/A/D move, R/F up/down, Q/E turn, 1-9 choose card, O next option of that card,
##       P autopilot survey on/off, Tab big AI view,
##       M markers on/off, N new beach, +/- autopilot speed, H help, Esc quit

const ASSETS_REL := "../../data/sim_assets/test"
const N_LITTER := 140
const CAM_FOV := 45.0            # degrees, square AI camera looking straight down
const AI_RES := 768              # pixels of the AI camera picture (sharp: tiles get SHRUNK to the model size, like in training)
const MATCH_RADIUS := 0.25       # metres: a detection this close to a real item counts as "found"
const VOTES_MIN := 2             # frames that must agree before a spot counts as litter
const HUMAN_ONLY_LAYER := 2     # markers + drone body: visible to us, invisible to the AI camera
const CLASS_COLORS := [Color("c8782a"), Color("b43cc8"), Color("3cc83c"), Color("a0a0a0"),
	Color("ff8c00"), Color("2878ff"), Color("78461e")]

var assets_dir := ""
var beach := {}                  # beach.json
var manifest := {}               # stickers list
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
var stats_label: Label
var help_label: Label
var big_view := false
var show_markers := true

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


func _ready() -> void:
	randomize()
	assets_dir = ProjectSettings.globalize_path("res://").path_join(ASSETS_REL).simplify_path()
	beach = JSON.parse_string(FileAccess.get_file_as_string(assets_dir.path_join("beach/beach.json")))
	manifest = JSON.parse_string(FileAccess.get_file_as_string(assets_dir.path_join("manifest.json")))
	_build_environment()
	_build_beach()
	_build_sea()
	_build_drone()
	_build_hud()
	beach_seed = randi()
	_fresh_beach()
	var a := OS.get_cmdline_user_args()
	if a.has("--port"):
		brain_port = int(a[a.find("--port") + 1])
	tcp.connect_to_host("127.0.0.1", brain_port)
	demo = a.has("--demo")
	if a.has("--seconds"):
		demo_len = float(a[a.find("--seconds") + 1])
	if a.has("--brain"):
		brain_idx = int(a[a.find("--brain") + 1]) - 1


# ---------------------------------------------------------------------------------------- world
func _build_environment() -> void:
	var env := Environment.new()
	env.background_mode = Environment.BG_SKY
	var sky := Sky.new()
	var sky_mat := ProceduralSkyMaterial.new()
	sky_mat.sky_top_color = Color("3d7fd6")
	sky_mat.sky_horizon_color = Color("b9d7f0")
	sky_mat.ground_horizon_color = Color("b9d7f0")
	sky.sky_material = sky_mat
	env.sky = sky
	env.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	env.tonemap_mode = Environment.TONE_MAPPER_LINEAR   # keep photo colours true for the AI
	var we := WorldEnvironment.new()
	we.environment = env
	add_child(we)
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-55, 35, 0)
	sun.light_energy = 1.1
	sun.shadow_enabled = true
	add_child(sun)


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
	var far_tex: Texture2D = null
	for ch in beach["chunks"]:
		var tex := _tex(assets_dir.path_join("beach/" + ch["file"]))
		if far_tex == null:
			far_tex = tex
		var mi := MeshInstance3D.new()
		var pm := PlaneMesh.new()
		pm.size = Vector2(ch["w_m"], ch["d_m"])
		mi.mesh = pm
		mi.material_override = _photo_material(tex)
		mi.position = Vector3(ch["x_m"] + ch["w_m"] / 2.0, 0.0, ch["z_m"] + ch["d_m"] / 2.0)
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		add_child(mi)
	# surrounding sand (lower detail) so the beach does not end abruptly
	var around := MeshInstance3D.new()
	var big := PlaneMesh.new()
	big.size = Vector2(200, 120)
	around.mesh = big
	var m := _photo_material(far_tex)
	m.uv1_scale = Vector3(14, 8, 1)
	m.albedo_color = Color(0.92, 0.9, 0.85)
	around.material_override = m
	around.position = Vector3(beach["width_m"] / 2.0, -0.02, 60.0 - 1.0)
	add_child(around)


func _build_sea() -> void:
	var sh := Shader.new()
	sh.code = """
shader_type spatial;
uniform vec4 deep : source_color = vec4(0.02, 0.27, 0.45, 1.0);
uniform vec4 shallow : source_color = vec4(0.18, 0.62, 0.66, 1.0);
varying float h;
void vertex() {
	vec3 w = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	h = sin(w.x * 0.6 + TIME * 1.3) * 0.05 + sin(w.z * 0.9 + TIME * 1.7) * 0.04;
	VERTEX.y += h;
}
void fragment() {
	vec3 w = (INV_VIEW_MATRIX * vec4(VERTEX, 1.0)).xyz;
	float shore = clamp(1.0 + w.z / 12.0, 0.0, 1.0);
	ALBEDO = mix(deep.rgb, shallow.rgb, shore);
	float foam = smoothstep(0.75, 1.0, shore) * (0.5 + 0.5 * sin(w.x * 2.0 + TIME * 2.0));
	ALBEDO = mix(ALBEDO, vec3(0.95), foam * 0.6);
	ROUGHNESS = 0.08;
	METALLIC = 0.0;
	SPECULAR = 0.7;
}
"""
	var mat := ShaderMaterial.new()
	mat.shader = sh
	var pm := PlaneMesh.new()
	pm.size = Vector2(260, 160)
	pm.subdivide_width = 200
	pm.subdivide_depth = 120
	var sea := MeshInstance3D.new()
	sea.mesh = pm
	sea.material_override = mat
	sea.position = Vector3(beach["width_m"] / 2.0, -0.04, -80.0 + 0.6)
	add_child(sea)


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
		litter.append({"pos": Vector3(pos.x, 0, pos.z), "cls": int(it["cls"]), "name": it["name"],
			"radius": max(MATCH_RADIUS, 0.5 * max(float(it["w_m"]), float(it["h_m"])) + 0.1),
			"seen": false, "found": false, "correct": false, "marker": null})
		placed += 1


# ---------------------------------------------------------------------------------------- drone
func _box(size: Vector3, color: Color, pos: Vector3) -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	var bm := BoxMesh.new()
	bm.size = size
	mi.mesh = bm
	var m := StandardMaterial3D.new()
	m.albedo_color = color
	m.metallic = 0.3
	m.roughness = 0.4
	mi.material_override = m
	mi.position = pos
	return mi


func _build_drone() -> void:
	drone = Node3D.new()
	drone.position = Vector3(beach["width_m"] / 2.0, 5.0, beach["depth_m"] - 2.0)
	add_child(drone)
	drone.add_child(_box(Vector3(0.22, 0.07, 0.3), Color("e8e8e8"), Vector3.ZERO))
	drone.add_child(_box(Vector3(0.08, 0.05, 0.06), Color("202020"), Vector3(0, -0.05, -0.12)))   # camera
	for sx in [-1, 1]:
		for sz in [-1, 1]:
			var arm := _box(Vector3(0.28, 0.025, 0.03), Color("303030"), Vector3(sx * 0.13, 0, sz * 0.13))
			arm.rotation.y = sx * sz * PI / 4.0
			drone.add_child(arm)
			var rot := MeshInstance3D.new()
			var cm := CylinderMesh.new()
			cm.top_radius = 0.11
			cm.bottom_radius = 0.11
			cm.height = 0.005
			rot.mesh = cm
			var m := StandardMaterial3D.new()
			m.albedo_color = Color(0.1, 0.1, 0.1, 0.45)
			m.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
			rot.material_override = m
			rot.position = Vector3(sx * 0.23, 0.05, sz * 0.23)
			drone.add_child(rot)
			rotors.append(rot)
	var led := _box(Vector3(0.03, 0.02, 0.02), Color("00ff66"), Vector3(0, 0.04, -0.15))
	(led.material_override as StandardMaterial3D).emission_enabled = true
	(led.material_override as StandardMaterial3D).emission = Color("00ff66")
	drone.add_child(led)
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
	ai_cam.cull_mask = 1             # the AI only sees the beach and the litter (layer 1)
	ai_view.add_child(ai_cam)

	chase_cam = Camera3D.new()
	chase_cam.fov = 60
	chase_cam.current = true
	add_child(chase_cam)


func _process(delta: float) -> void:
	if demo:
		_demo_step(delta)
	_fly(delta)
	# AI camera follows the drone (its own viewport, so set the global transform directly)
	# (turn with the drone, then tilt 90 degrees down; no wobble: a gimbal keeps it level)
	ai_cam.global_transform = Transform3D(Basis(Vector3.UP, yaw) * Basis(Vector3.RIGHT, -PI / 2.0),
		drone.global_position + Vector3(0, -0.06, 0))
	# chase camera
	var back := Basis(Vector3.UP, yaw) * Vector3(0, 2.2, 4.0)
	var target := drone.global_position + back
	chase_cam.global_position = chase_cam.global_position.lerp(target, clamp(delta * 3.0, 0, 1))
	chase_cam.look_at(drone.global_position + Vector3(0, -0.5, 0), Vector3.UP)
	for r in rotors:
		r.rotation.y += delta * 60.0
	_brain_link()
	_update_hud()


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
	elif k == KEY_ESCAPE:
		get_tree().quit()


func _start_autopilot() -> void:
	# "lawn-mower" survey at 5 m: parallel lanes that overlap a little, like a real mapping flight
	var alt := 5.0
	var footprint := 2.0 * alt * tan(deg_to_rad(CAM_FOV / 2.0))
	var lane := footprint * 0.85
	waypoints.clear()
	var W: float = beach["width_m"]
	var D: float = beach["depth_m"]
	var z := 1.0 + footprint / 2.0
	var left := true
	while z < D:
		waypoints.append(Vector3(1.0 if left else W - 1.0, alt, z))
		waypoints.append(Vector3(W - 1.0 if left else 1.0, alt, z))
		left = not left
		z += lane
	wp_i = 0
	autopilot = true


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
					_score(last_dets, capture_xform)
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
		best["correct"] = _majority(cand) == best["cls"]
		_add_ring(best)
	else:
		var g: Vector3 = cand["pos"]
		false_alarms.append(g)
		var x := _box(Vector3(0.12, 0.01, 0.12), Color("ff2020"), Vector3(g.x, 0.02, g.z))
		x.rotation.y = PI / 4.0
		x.layers = HUMAN_ONLY_LAYER
		marker_root.add_child(x)


func _add_ring(l: Dictionary) -> void:
	var mi := MeshInstance3D.new()
	var tm := TorusMesh.new()
	tm.inner_radius = 0.22
	tm.outer_radius = 0.26
	mi.mesh = tm
	var m := StandardMaterial3D.new()
	m.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mi.material_override = m
	mi.position = l["pos"] + Vector3(0, 0.03, 0)
	mi.layers = HUMAN_ONLY_LAYER
	marker_root.add_child(mi)
	l["marker"] = mi
	_color_ring(l)


func _color_ring(l: Dictionary) -> void:
	var m: StandardMaterial3D = l["marker"].material_override
	m.albedo_color = Color("20e020") if l["correct"] else Color("ffb000")


# ---------------------------------------------------------------------------------------- HUD
func _build_hud() -> void:
	hud = CanvasLayer.new()
	add_child(hud)
	ai_rect = TextureRect.new()
	ai_rect.texture = ai_view.get_texture()
	ai_rect.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	ai_rect.stretch_mode = TextureRect.STRETCH_SCALE
	hud.add_child(ai_rect)
	overlay = Control.new()
	overlay.mouse_filter = Control.MOUSE_FILTER_IGNORE
	overlay.draw.connect(_draw_overlay)
	hud.add_child(overlay)
	minimap = Control.new()
	minimap.mouse_filter = Control.MOUSE_FILTER_IGNORE
	minimap.draw.connect(_draw_minimap)
	hud.add_child(minimap)
	stats_label = _label(18)
	hud.add_child(stats_label)
	help_label = _label(15)
	help_label.text = "W/S/A/D move   R/F up/down   Q/E turn   Shift fast\n1-9 choose card   O next option of this card (same beach, fresh score)\nP autopilot on/off (or any flying key)   +/- autopilot speed\nTab big AI view   M markers   N new beach   H help   Esc quit"
	hud.add_child(help_label)
	_layout_hud()


func _label(size: int) -> Label:
	var l := Label.new()
	l.add_theme_font_size_override("font_size", size)
	l.add_theme_color_override("font_color", Color.WHITE)
	l.add_theme_color_override("font_shadow_color", Color(0, 0, 0, 0.9))
	l.add_theme_constant_override("shadow_offset_x", 2)
	l.add_theme_constant_override("shadow_offset_y", 2)
	return l


func _layout_hud() -> void:
	var vs := get_viewport().get_visible_rect().size
	var s := 860.0 if big_view else 400.0
	ai_rect.position = Vector2(vs.x - s - 16, 16)
	ai_rect.size = Vector2(s, s)
	overlay.position = ai_rect.position
	overlay.size = ai_rect.size
	minimap.size = Vector2(330, 220)
	minimap.position = Vector2(16, vs.y - 236)
	stats_label.position = Vector2(16, 12)
	help_label.position = Vector2(370, vs.y - 80)


func _draw_overlay() -> void:
	var s := overlay.size
	overlay.draw_rect(Rect2(Vector2.ZERO, s), Color.WHITE, false, 2.0)
	var n := int(last_reply.get("tiles", 1))
	for i in range(1, n):   # tile grid the brain used
		overlay.draw_line(Vector2(s.x * i / n, 0), Vector2(s.x * i / n, s.y), Color(1, 1, 1, 0.25), 1.0)
		overlay.draw_line(Vector2(0, s.y * i / n), Vector2(s.x, s.y * i / n), Color(1, 1, 1, 0.25), 1.0)
	var font := ThemeDB.fallback_font
	for d in last_dets:
		var p := Vector2(d["x"] * s.x, d["y"] * s.y)
		var c: Color = CLASS_COLORS[int(d["cls"])]
		var poly: Array = d.get("poly", [])
		if poly.size() >= 3:
			# YOLO cards: the outline of the piece, closed polygon
			var pts := PackedVector2Array()
			for q in poly:
				pts.append(Vector2(float(q[0]) * s.x, float(q[1]) * s.y))
			if not Geometry2D.triangulate_polygon(pts).is_empty():     # see-through fill (skips broken shapes)
				overlay.draw_colored_polygon(pts, Color(c, 0.4))
			pts.append(pts[0])
			overlay.draw_polyline(pts, c, 2.5, true)
		else:
			# chip cards: only a position (grid detector), drawn as a circle
			overlay.draw_arc(p, 16.0, 0, TAU, 24, c, 3.0)
		var sc := float(d["score"])
		var label: String = d["name"] if sc < 0.0 else "%s %.2f" % [d["name"], sc]
		overlay.draw_string(font, p + Vector2(18, -6), label, HORIZONTAL_ALIGNMENT_LEFT, -1, 14, c)
	overlay.draw_string(font, Vector2(8, s.y - 10), "AI camera (what the brain sees)", HORIZONTAL_ALIGNMENT_LEFT, -1, 14, Color.WHITE)


func _draw_minimap() -> void:
	var s := minimap.size
	var W: float = beach["width_m"]
	var D: float = beach["depth_m"]
	minimap.draw_rect(Rect2(Vector2.ZERO, s), Color(0.85, 0.78, 0.6, 0.85))
	minimap.draw_rect(Rect2(Vector2.ZERO, Vector2(s.x, 8)), Color(0.1, 0.4, 0.7, 0.9))
	var k := Vector2(s.x / W, s.y / D)
	for l in litter:
		var p := Vector2(l["pos"].x, l["pos"].z) * k
		var c := Color(0.35, 0.35, 0.35)
		if l["found"]:
			c = Color("20c020") if l["correct"] else Color("ff9800")
		elif l["seen"]:
			c = Color("303030")
		minimap.draw_circle(p, 3.0, c)
	for f in false_alarms:
		minimap.draw_circle(Vector2(f.x, f.z) * k, 3.0, Color("ff2020"))
	var dp := Vector2(drone.global_position.x, drone.global_position.z) * k
	var fp := _footprint() * k.x / 2.0
	minimap.draw_rect(Rect2(dp - Vector2(fp, fp), Vector2(fp, fp) * 2.0), Color(1, 1, 1, 0.8), false, 1.5)
	minimap.draw_circle(dp, 4.0, Color.WHITE)
	minimap.draw_string(ThemeDB.fallback_font, Vector2(6, s.y - 6),
		"grey=not seen  dark=missed  green=found  orange=wrong class  red=false alarm",
		HORIZONTAL_ALIGNMENT_LEFT, -1, 11, Color.BLACK)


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
	var c := _counts()
	var recall: float = float(c["found"]) / max(c["seen"], 1)
	var precision: float = float(c["found"]) / max(c["found"] + c["fa"], 1)
	var brain_txt := "NOT CONNECTED - the AI helper is not running (start the simulation with live_cards.ps1)"
	if connected and not brains.is_empty():
		var cur := _card_of(brain_idx)
		var cards := PackedStringArray()
		for j in card_ids.size():
			var nm := str(brains[_options_of(card_ids[j])[0]].get("card_name", card_ids[j]))
			cards.append(("[%d %s]" if card_ids[j] == cur else "%d %s") % [j + 1, nm])
		var opts := PackedStringArray()
		for i in _options_of(cur):
			opts.append(("[%s]" if i == brain_idx else "%s") % brains[i]["name"])
		var more := "   (O = next option)" if opts.size() > 1 else ""
		brain_txt = "cards: %s\noptions: %s%s\n%s" % ["  ".join(cards), "  ".join(opts), more,
			str(brains[brain_idx]["info"]).replace(" | ", "\n")]
	var alt := drone.global_position.y
	var fpm := _footprint()
	var scale_ok := "OK" if abs(fpm / 1.4 - round(fpm / 1.4)) < 0.3 else "between tile sizes"
	var t := "BRAIN: %s\n" % brain_txt
	if not last_reply.is_empty():
		t += "response %.0f ms%s | %d tile(s) | %d detections\n" % [last_reply.get("ms", 0),
			("  (chip %.0f ms)" % last_reply["chip_ms"]) if last_reply.get("chip_ms", 0) > 0 else "",
			last_reply.get("tiles", 1), last_dets.size()]
	t += "altitude %.1f m | camera covers %.1f m (%s)%s\n" % [alt, fpm, scale_ok,
		"  | AUTOPILOT %.1f m/s" % ap_speed if autopilot else ""]
	t += "\nLITTER on beach: %d   seen: %d\nfound: %d (%.0f%%)   right material: %d   false alarms: %d\nprecision %.0f%%   recall %.0f%%" % [
		litter.size(), c["seen"], c["found"], 100.0 * recall, c["correct"], c["fa"], 100.0 * precision, 100.0 * recall]
	stats_label.text = t


func _demo_step(delta: float) -> void:
	demo_t += delta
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
