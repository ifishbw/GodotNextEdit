extends SceneTree
## Round trip of the Claude backend against a mock server, and model profiles.
## python tests/mock_anthropic.py <record.json>      (serves 127.0.0.1:8765)
## godot --headless --path . -s res://tests/test_claude_client.gd -- <record.json>

const Client = preload("res://addons/next_edit/client.gd")
const Context = preload("res://addons/next_edit/context.gd")
const History = preload("res://addons/next_edit/history.gd")
const Profiles = preload("res://addons/next_edit/profiles.gd")
const Settings = preload("res://addons/next_edit/settings.gd")

var fails := 0


class FakeSettings:
	var v := {}
	func _init():
		for d in Settings.DEFS:
			v[d[0]] = d[1]
	func get_value(k): return v.get(k)
	func set_value(k, x): v[k] = x


func check(name: String, got, want) -> void:
	if str(got) != str(want):
		fails += 1
		print("FAIL ", name, "\n  got:  ", got, "\n  want: ", want)
	else:
		print("ok   ", name)


func _init() -> void:
	_run.call_deferred()


func _run() -> void:
	# Profiles
	var path := "user://test_profiles.json"
	DirAccess.remove_absolute(ProjectSettings.globalize_path(path))
	var s := FakeSettings.new()
	s.set_value("general/debounce_ms", 90)  # a customized local setup
	var pr := Profiles.new(s, path)
	check("builtins", pr.names(), [Profiles.LOCAL, Profiles.HAIKU, Profiles.SWEEP2, Profiles.ZETA])
	check("active local keeps current settings", [pr.active, pr.data[Profiles.LOCAL]["general/debounce_ms"]], [Profiles.LOCAL, 90])
	pr.switch_to(Profiles.HAIKU)
	check("switch applies", [s.get_value("server/backend"), s.get_value("server/model"), s.get_value("prompt/api_max_chars")], [2, "claude-haiku-5-5", 8000])
	s.set_value("checks/hide_unknown_calls", false)
	check("change saved to active", [pr.save_active(), pr.data[Profiles.HAIKU]["checks/hide_unknown_calls"]], [true, false])
	s.set_value("server/anthropic_api_key", "secret")
	pr.save_active()
	check("keys not stored", FileAccess.get_file_as_string(path).contains("secret"), false)
	pr.switch_to(Profiles.LOCAL)
	check("switch back", [s.get_value("server/backend"), s.get_value("general/debounce_ms"), s.get_value("checks/hide_unknown_calls")], [0, 90, true])
	var pr2 := Profiles.new(s, path)
	check("reload keeps types", typeof(pr2.data[Profiles.HAIKU]["server/backend"]), TYPE_INT)
	check("reload keeps active", pr2.active, Profiles.LOCAL)
	pr2.create("Haiku thinking")
	check("create", [pr2.names().size(), pr2.active], [5, "Haiku thinking"])
	pr2.remove("Haiku thinking")
	check("remove", pr2.names().size(), 4)
	# A profile file from before Sweep 2 and Zeta existed gets them, and keeps its own.
	var old := FileAccess.open(path, FileAccess.WRITE)
	old.store_string(JSON.stringify({active = "Mine", profiles = {"Mine": {"general/debounce_ms": 50}}}))
	old.close()
	var pr3 := Profiles.new(s, path)
	check("upgrade adds new builtins", [pr3.names().has("Mine"), pr3.names().has(Profiles.ZETA), pr3.active], [true, true, "Mine"])
	check("zeta profile format", pr3.data[Profiles.ZETA]["prompt/format"], 2)

	# Claude request against the mock
	s = FakeSettings.new()
	s.v.merge(Profiles.BUILTIN[Profiles.HAIKU], true)
	s.set_value("server/url", "http://127.0.0.1:8765")
	s.set_value("server/anthropic_api_key", "test-key")
	var P := "res://scripts/player.gd"
	var lines := FileAccess.get_file_as_string(P).split("\n")
	var at := lines.find("func take_hit(dmg):")
	var ctx := Context.new(s, History.new())
	var req: Dictionary = ctx.build(P, lines, at + 1, 5, {})
	check("claude stable has stubs", req.claude.stable.contains("<file path=\"scripts/health_component.gd\">") or req.claude.stable.contains("godot/CharacterBody2D.gd"), true)
	check("claude window has cursor", req.claude.volatile.contains("<|cursor|>"), true)
	var client := Client.new()
	client.settings = s
	root.add_child(client)
	var result := {}
	client.finished.connect(func(_id, text, info): result.text = text; result.info = info)
	client.failed.connect(func(_id, msg): result.error = msg)
	client.start(req, 1024, Context.STOP_TOKENS)
	var t0 := Time.get_ticks_msec()
	while result.is_empty() and Time.get_ticks_msec() - t0 < 5000:
		await process_frame
	check("no error", result.get("error", ""), "")
	check("text without fences or thinking", result.get("text", ""), "func take_hit(dmg):\n\thealth.damage(dmg)\n\tprint(dmg)\n")
	var info: Dictionary = result.get("info", {})
	check("usage", [info.get("input_tokens"), info.get("cache_read"), info.get("eval_count"), info.get("done_reason")], [300, 1200, 25, "end_turn"])
	var rec = JSON.parse_string(FileAccess.get_file_as_string(OS.get_cmdline_user_args()[0]))
	var body: Dictionary = rec.body
	check("path", rec.path, "/v1/messages")
	check("version header", rec.headers.get("anthropic-version"), "2026-10-21")
	check("model", body.model, "claude-haiku-5-5")
	check("thinking off", body.thinking, {"type": "disabled"})
	check("no sampling params", body.has("temperature") or body.has("top_p"), false)
	check("cache breakpoint on stable block", body.messages[0].content[0].has("cache_control"), true)
	check("system prompt", body.system[0].text.begins_with("You predict the next edit"), true)
	# Thinking on: adaptive + effort
	s.set_value("server/claude_thinking", 2)
	var p2: Dictionary = client.anthropic_payload(req.claude, 1024)
	check("thinking adaptive", [p2.thinking.type, p2.output_config.effort, p2.max_tokens], ["adaptive", "medium", 5120])
	# Wrong key: HTTP error is reported
	s.set_value("server/anthropic_api_key", "wrong")
	result.clear()
	client.start(req, 1024, Context.STOP_TOKENS)
	t0 = Time.get_ticks_msec()
	while result.is_empty() and Time.get_ticks_msec() - t0 < 5000:
		await process_frame
	check("bad key fails", str(result.get("error", "")).begins_with("HTTP 401"), true)

	print("\n%d failure(s)" % fails)
	quit(1 if fails > 0 else 0)
