extends SceneTree
## Runs a few typing situations from the test project through one model profile,
## with the plugin's own prompt builder and client, and prints what it suggests.
## godot --headless --path . -s res://tests/compare_models.gd -- "<profile name>"
## (Ollama must be running and have the profile's model.)

const Client = preload("res://addons/next_edit/client.gd")
const Context = preload("res://addons/next_edit/context.gd")
const History = preload("res://addons/next_edit/history.gd")
const Profiles = preload("res://addons/next_edit/profiles.gd")
const Settings = preload("res://addons/next_edit/settings.gd")
const Symbols = preload("res://addons/next_edit/symbols.gd")
const Diff = preload("res://addons/next_edit/diff.gd")


class FakeSettings:
	var v := {}
	func _init():
		for d in Settings.DEFS:
			v[d[0]] = d[1]
	func get_value(k): return v.get(k)
	func set_value(k, x): v[k] = x


# [name, script, line to replace, replacement lines; the caret ends the last one]
const CASES := [
	["rename a local", "res://scripts/player.gd", "\tvar move_dir = Input.get_axis(\"ui_left\", \"ui_right\")", ["\tvar dir = Input.get_axis(\"ui_left\", \"ui_right\")"]],
	["call on narrowed body", "res://scripts/spike.gd", "\t\t$Player.take_hit(10)", ["\t\tbody."]],
	["new die func", "res://scripts/player.gd", "\t\tqueue_free()", ["\t\tdie()", "", "func die():", "\t"]],
	["hit player on contact", "res://scripts/enemy.gd", "\t\tplayer_obj.take_hit(10)", ["\t\tplayer_obj."]],
	["score on heal", "res://scripts/player.gd", "\thealth.heal(amount)", ["\thealth.heal(amount)", "\tGameState."]],
	["flash sprite", "res://scripts/enemy.gd", "\tlunge_time.stop()", ["\tlunge_time.stop()", "\tsprite_2d."]],
	["scene change on death", "res://scripts/player.gd", "\t\tqueue_free()", ["\t\tget_tree()."]],
	["add a parameter", "res://scripts/player.gd", "func take_hit(dmg):", ["func take_hit(dmg, knockback):"]],
]


func _init() -> void:
	_run.call_deferred()


func _run() -> void:
	var name: String = OS.get_cmdline_user_args()[0]
	var s := FakeSettings.new()
	s.v.merge(Profiles.BUILTIN[name], true)
	var client := Client.new()
	client.settings = s
	root.add_child(client)
	var sym := Symbols.new()
	var total_ms := 0
	var runs := 0
	print("##### ", name, "  (", s.get_value("server/model"), ")")
	# Load the model first, so loading time doesn't count.
	var timeout: int = s.get_value("server/timeout_ms")
	s.set_value("server/timeout_ms", 180000)
	var warm := {}
	var on_warm := func(_i, _t, info): warm.info = info
	var on_warm_fail := func(_i, m): warm.e = m
	client.finished.connect(on_warm)
	client.failed.connect(on_warm_fail)
	client.start({prompt = "func", claude = {}, stop = []}, 1, [])
	var t_load := Time.get_ticks_msec()
	while warm.is_empty() and Time.get_ticks_msec() - t_load < 180000:
		await process_frame
	client.finished.disconnect(on_warm)
	client.failed.disconnect(on_warm_fail)
	print("model load: %d ms %s" % [Time.get_ticks_msec() - t_load, warm.get("e", "")])
	s.set_value("server/timeout_ms", timeout)
	for c in CASES:
		var lines := FileAccess.get_file_as_string(c[1]).split("\n")
		var at := lines.find(c[2])
		if at < 0:
			print("--- %s: skipped (line not found)" % c[0])
			continue
		var edited := lines.duplicate()
		edited.remove_at(at)
		for k in c[3].size():
			edited.insert(at + k, c[3][k])
		var cl: int = at + c[3].size() - 1
		var h := History.new()
		h.track(c[1], lines)
		h.observe(c[1], edited, cl)
		var req: Dictionary = Context.new(s, h, sym).build(c[1], edited, cl, edited[cl].length(), {})
		for attempt in 1:
			var r := {}
			var on_done := func(_i, t, info): r.t = t; r.info = info
			var on_fail := func(_i, m): r.e = m
			client.finished.connect(on_done)
			client.failed.connect(on_fail)
			client.start(req, int(s.get_value("server/max_output_tokens")), req.stop)
			var t0 := Time.get_ticks_msec()
			while r.is_empty() and Time.get_ticks_msec() - t0 < 60000:
				await process_frame
			client.finished.disconnect(on_done)
			client.failed.disconnect(on_fail)
			if r.has("e"):
				print("--- %s: ERROR %s" % [c[0], r.e])
				break
			var info: Dictionary = r.info
			total_ms += int(info.total_ms)
			runs += 1
			var target := PackedStringArray()
			if req.format == Context.Format.ZETA:
				target = Context.zeta_decode(req, r.t.replace(Context.ZETA_END, ""))
			else:
				var full: String = req.prefill + r.t
				for t in Context.STOP_TOKENS:
					if full.find(t) >= 0:
						full = full.substr(0, full.find(t))
				target = full.replace("<|cursor|>", "").strip_edges(false, true).split("\n")
			print("--- %s  %d ms (first token %d ms), %d prompt + %d output tokens" % [c[0], info.total_ms,
				info.first_token_ms, info.get("prompt_eval_count", 0), info.get("eval_count", 0)])
			if OS.get_environment("NE_RAW") == c[0]:
				print("PROMPT TAIL >>>\n", req.prompt.right(700), "\n<<< RAW >>>\n", r.t, "\n<<<")
			var win: PackedStringArray = req.window
			var w2 := win.duplicate()
			if req.format != Context.Format.ZETA:  # Sweep output drops trailing blank lines
				while not w2.is_empty() and w2[-1].strip_edges().is_empty():
					w2.remove_at(w2.size() - 1)
			if target.is_empty():
				print("    (no usable output)")
			for hk in Diff.diff_lines(w2, target):
				for k in hk.old_count:
					print("    - ", w2[hk.old_start + k])
				for nl in hk.new_lines:
					print("    + ", nl)
			var problems: Dictionary = sym.filter_target(c[1], edited, req.start, w2, target)
			for p in problems.problems:
				print("    !! would be hidden: ", p.message)
			break
	if runs > 0:
		print("average %d ms over %d requests" % [total_ms / runs, runs])
	quit()
