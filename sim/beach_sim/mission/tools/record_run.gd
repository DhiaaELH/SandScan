extends SceneTree
# Records one real survey flight of the sim (real model answers from brain_server) on a FIXED beach, so the
# presentation can replay it exactly: the drone path, every outline the model drew, every find and false alarm.
# godot --path <beach_sim> -s res://mission/tools/record_run.gd -- --demo --seconds 200 --brain N --port 5556 --option P1 --out <file>
const SEED := 2026
var main
var step := 0
var t0 := 0.0
var out := ""
var option := ""
var path := []          # [t, x, y, z, yaw]
var dets := []          # [{t, g:[x,z], poly:[[x,z]...], cls, name, score}]
var finds := []         # [{t, i, correct}]
var fas := []           # [{t, x, z}]
var last_born := -1.0
var found_state := []
var n_fa := 0
var layout := []
var last_save := 0.0


func _initialize() -> void:
	var a := OS.get_cmdline_user_args()
	out = a[a.find("--out") + 1]
	option = a[a.find("--option") + 1]
	main = load("res://main.tscn").instantiate()
	root.add_child(main)


func _layout() -> Array:
	# the same random sequence as main._scatter_litter (seed -> shuffle -> positions), plus the picture file
	seed(SEED)
	var items: Array = main.manifest["cutouts"].duplicate()
	items.shuffle()
	var placed := []
	var W: float = main.beach["width_m"]
	var D: float = main.beach["depth_m"]
	for it in items:
		if placed.size() >= main.N_LITTER:
			break
		var pos := Vector3(randf_range(1.0, W - 1.0), 0.004 + placed.size() * 0.00002, randf_range(1.5, D - 1.0))
		var ok := true
		for p in placed:
			if Vector3(p["x"], 0, p["z"]).distance_to(Vector3(pos.x, 0, pos.z)) < 0.6:
				ok = false
				break
		if not ok:
			continue
		var rot := randf() * TAU
		placed.append({"file": it["file"], "x": pos.x, "y": pos.y, "z": pos.z, "rot": rot, "w": float(it["w_m"]),
			"h": float(it["h_m"]), "cls": int(it["cls"]), "name": it["name"]})
	randomize()
	return placed


func _process(_d: float) -> bool:
	step += 1
	if step == 5:
		main.beach_seed = SEED
		main._fresh_beach()
		layout = _layout()
		var bad := 0
		for k in layout.size():
			var l: Dictionary = main.litter[k]
			if Vector3(layout[k]["x"], 0, layout[k]["z"]).distance_to(l["pos"]) > 0.001:
				bad += 1
		print("layout check: ", layout.size(), " items, mismatches: ", bad)
		found_state.resize(main.litter.size())
		found_state.fill(false)
		t0 = Time.get_ticks_msec() / 1000.0
	if step < 5:
		return false
	var t := Time.get_ticks_msec() / 1000.0 - t0
	var p: Vector3 = main.drone.global_position
	if path.is_empty() or t - float(path[-1][0]) >= 0.1:
		path.append([snappedf(t, 0.001), snappedf(p.x, 0.001), snappedf(p.y, 0.001), snappedf(p.z, 0.001), snappedf(main.yaw, 0.001)])
	for e in main.shown:
		if float(e["born"]) > last_born:
			var poly := []
			for q in e["poly"]:
				poly.append([snappedf(q.x, 0.001), snappedf(q.z, 0.001)])
			dets.append({"t": snappedf(t, 0.001), "g": [snappedf(e["g"].x, 0.001), snappedf(e["g"].z, 0.001)], "poly": poly,
				"cls": e["cls"], "name": e["name"], "score": snappedf(float(e["score"]), 0.001)})
	for e in main.shown:
		last_born = maxf(last_born, float(e["born"]))
	for k in main.litter.size():
		if main.litter[k]["found"] and not found_state[k]:
			found_state[k] = true
			finds.append({"t": snappedf(t, 0.001), "i": k, "correct": main.litter[k]["correct"]})
	while n_fa < main.false_alarms.size():
		var g: Vector3 = main.false_alarms[n_fa]
		fas.append({"t": snappedf(t, 0.001), "x": snappedf(g.x, 0.001), "z": snappedf(g.z, 0.001)})
		n_fa += 1
	# the sim quits by itself at the end of its demo and is freed before _finalize: save as we go
	if t - last_save >= 1.0:
		last_save = t
		_save()
	return false


func _finalize() -> void:
	if is_instance_valid(main):
		_save()
	print("RECORDED ", option, " path ", path.size(), " dets ", dets.size(), " finds ", finds.size(), " fa ", fas.size())


func _save() -> void:
	var correct := []
	for k in main.litter.size():
		correct.append(main.litter[k]["correct"])
	var c: Dictionary = main._counts()
	var info: String = main.brains[main.brain_idx]["info"] if not main.brains.is_empty() else ""
	var rec := {"option": option, "brain": info, "seed": SEED, "beach_m": [main.beach["width_m"], main.beach["depth_m"]],
		"layout": layout, "path": path, "dets": dets, "finds": finds, "false_alarms": fas, "final_correct": correct,
		"counts": {"seen": c["seen"], "found": c["found"], "correct": c["correct"], "fa": c["fa"], "total": main.litter.size()}}
	var f := FileAccess.open(out, FileAccess.WRITE)
	f.store_string(JSON.stringify(rec))
	f.close()
