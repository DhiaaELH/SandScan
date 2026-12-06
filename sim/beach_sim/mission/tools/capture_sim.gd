extends SceneTree
# Records stills of the real simulator (debug panel on, then the big AI view) for the presentation's simulator slide.
# godot --path <beach_sim> --resolution 1280x720 -s res://mission/tools/capture_sim.gd -- --brain 1 --port 5556
const SEED := 2026
const OUT := "res://mission/simcap"
var main
var step := 0
var t0 := 0.0
var n := 0


func _initialize() -> void:
	main = load("res://main.tscn").instantiate()
	root.add_child(main)


func _process(_d: float) -> bool:
	step += 1
	if step == 5:
		main.beach_seed = SEED
		main._fresh_beach()
		main.dbg_full = true
		t0 = Time.get_ticks_msec() / 1000.0
		DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(OUT))
	if step < 5:
		return false
	var t := Time.get_ticks_msec() / 1000.0 - t0
	if t > 2.0 and not main.autopilot:
		main.ap_speed = 2.0
		main._start_autopilot()
	if t > 19.0 and not main.big_view:
		main.big_view = true
		main._layout_hud()
	# 24 frames of the normal view (t 7..19 s), 12 of the big AI view (t 20..26 s), every 0.5 s
	var due := 7.0 + n * 0.5 + (1.0 if n >= 24 else 0.0)
	if n < 36 and t >= due:
		var img := root.get_viewport().get_texture().get_image()
		img.save_jpg(ProjectSettings.globalize_path(OUT).path_join("f%02d.jpg" % n), 0.86)
		n += 1
	if n >= 36:
		print("CAPTURED ", n, " frames ", img_size())
		quit()
	return false


func img_size() -> Vector2i:
	return root.get_viewport().get_visible_rect().size
