extends SceneTree
## Headless tests for the diff, history and prompt code.
## Run: godot --headless --path <project> -s res://tests/test_core.gd

const Diff = preload("res://addons/next_edit/diff.gd")
const History = preload("res://addons/next_edit/history.gd")
const Context = preload("res://addons/next_edit/context.gd")
const Symbols = preload("res://addons/next_edit/symbols.gd")

var fails := 0


class FakeSettings:
	var v := {
		"prompt/window_lines_above": 2, "prompt/window_lines_below": 2,
		"server/context_tokens": 8192, "server/max_output_tokens": 512,
		"prompt/cursor_marker": false, "prompt/lock_lines_above_cursor": -1,
		"prompt/max_recent_diffs": 6, "prompt/file_context_lines": 300,
		"prompt/max_related_files": 6, "prompt/related_file_max_chars": 3000,
		"prompt/include_scene_tree": false, "prompt/api_max_chars": 0, "server/backend": 0, "prompt/format": 0,
	}
	func get_value(k): return v[k]


func check(name: String, got, want) -> void:
	if str(got) != str(want):
		fails += 1
		print("FAIL ", name, "\n  got:  ", got, "\n  want: ", want)
	else:
		print("ok   ", name)


func L(s: String) -> PackedStringArray:
	return s.split("\n")


func _init() -> void:
	# diff_lines
	var a := L("a\nb\nc\nd\ne")
	check("no diff", Diff.diff_lines(a, a), [])
	check("replace", Diff.diff_lines(a, L("a\nB\nc\nd\ne")), [{old_start = 1, old_count = 1, new_lines = ["B"]}])
	check("insert", Diff.diff_lines(a, L("a\nb\nx\ny\nc\nd\ne")), [{old_start = 2, old_count = 0, new_lines = ["x", "y"]}])
	check("delete", Diff.diff_lines(a, L("a\nd\ne")), [{old_start = 1, old_count = 2, new_lines = []}])
	var two := Diff.diff_lines(a, L("A\nb\nc\nd\nE"))
	check("two hunks", two.size(), 2)
	check("apply", Diff.apply_hunks(a, two), L("A\nb\nc\nd\nE"))
	check("merge gap 3", Diff.merge_close(two, a, 3).size(), 1)
	check("merged apply", Diff.apply_hunks(a, Diff.merge_close(two, a, 3)), L("A\nb\nc\nd\nE"))
	check("affixes", Diff.common_affixes("hello world", "hello brave world"), Vector2i(6, 5))
	var wr := Diff.word_ranges("var direction = 1", "var move_dir = 1")
	check("word del", wr.del, [Vector2i(4, 13)])
	check("word ins", wr.ins, [Vector2i(4, 12)])
	# cost goes down while typing toward the target
	var target := L("func f():\n\thealth = max_health")
	var c1 := Diff.hunks_cost(L("func f():\n\theal"), Diff.diff_lines(L("func f():\n\theal"), target))
	var c2 := Diff.hunks_cost(L("func f():\n\thealt"), Diff.diff_lines(L("func f():\n\thealt"), target))
	var c3 := Diff.hunks_cost(L("func f():\n\thealx"), Diff.diff_lines(L("func f():\n\thealx"), target))
	check("cost decreases", c2 < c1, true)
	check("cost increases on wrong char", c3 > c1, true)

	# history
	var h := History.new()
	var v0 := L("one\ntwo\nthree")
	h.track("res://x.gd", v0)
	var v1 := L("one\nTWO\nthree")
	h.observe("res://x.gd", v1, 1)
	check("original during burst", h.original_lines("res://x.gd", v1), v0)
	var rc := h.recent_changes(5)
	check("recent change count", rc.size(), 1)
	check("recent change original", rc[0].original, "one\ntwo\nthree")
	check("recent change updated", rc[0].updated, "one\nTWO\nthree")
	var v2 := L("one\nTWO\nthree\nfour")
	h.record_accept("res://x.gd", v1, v2, 3)
	check("entries after accept", h.entries.size(), 2)
	check("original after accept", h.original_lines("res://x.gd", v2), v1)

	# prompt
	var s := FakeSettings.new()
	var ctx := Context.new(s, h)
	var lines := L("l0\nl1\nl2\nl3\nl4\nl5\nl6\nl7")
	var h2 := History.new()
	var ctx2 := Context.new(s, h2)
	h2.track("res://p.gd", lines)
	var edited := lines.duplicate()
	edited[4] = "L4"
	h2.observe("res://p.gd", edited, 4)
	var req: Dictionary = ctx2.build("res://p.gd", edited, 4, 1, {})
	check("window", req.window, L("l2\nl3\nL4\nl5\nl6"))
	check("start/tail", [req.start, req.tail], [2, 1])
	var p: String = req.prompt
	check("has diff block", p.contains("<|file_sep|>p.gd.diff\noriginal:\nl3\nl4\nl5\nupdated:\nl3\nL4\nl5\n"), true)
	check("original section", p.contains("<|file_sep|>original/p.gd\nl2\nl3\nl4\nl5\nl6\n"), true)
	check("current section", p.contains("<|file_sep|>current/p.gd\nl2\nl3\nL4\nl5\nl6\n"), true)
	check("ends with updated", p.ends_with("<|file_sep|>updated/p.gd\n"), true)
	check("file context first", p.begins_with("<|file_sep|>p.gd\nl0\n"), true)
	# window clamps at file start keeps its size
	var req2: Dictionary = ctx2.build("res://p.gd", edited, 0, 0, {})
	check("window at start", req2.window.size(), 5)
	# sanitize
	check("sanitize", Context.sanitize("a<|file_sep|>b</s>c"), "abc")

	test_symbols()
	test_formats()

	print("\n%d failure(s)" % fails)
	quit(1 if fails > 0 else 0)


## Problems for `added` inserted after the line `after` of the script at `path`.
func problems(sym, path: String, after: String, added: String) -> Array:
	var old := FileAccess.get_file_as_string(path)
	var lines := old.split("\n")
	var at := lines.find(after) + 1
	assert(at > 0, "line not found: " + after)
	var new_lines := lines.duplicate()
	var changed := []
	var k := 0
	for a in added.split("\n"):
		new_lines.insert(at + k, a)
		changed.append(at + k)
		k += 1
	var out := []
	for p in sym.check(path, old, new_lines, changed):
		out.append(p.message)
	return out


func test_symbols() -> void:
	var sym := Symbols.new()
	sym.refresh({})
	var hc := sym.script_info("res://scripts/health_component.gd")
	check("parse class_name", hc.cname, "HealthComponent")
	check("parse members", ["damage", "heal", "health", "died"].all(func(m): return hc.members.has(m)), true)
	check("stub signature", "\n".join(hc.stub).contains("func damage(amount: int) -> void"), true)
	check("infer onready node", sym.infer("$Sprite2D"), "$Sprite2D")
	check("infer new", sym.infer("Timer.new()"), "Timer")

	var P := "res://scripts/player.gd"
	var hit := "func take_hit(dmg):"
	check("wrong method on typed var", problems(sym, P, hit, "\thealth.take_damage(dmg)").size(), 1)
	check("real method on typed var", problems(sym, P, hit, "\thealth.damage(dmg)"), [])
	check("real property", problems(sym, P, hit, "\tprint(health.max_health)"), [])
	check("Godot 3 API on SceneTree", problems(sym, P, hit, "\tget_tree().change_scene(\"res://x.tscn\")").size(), 1)
	check("Godot 4 API on SceneTree", problems(sym, P, hit, "\tget_tree().change_scene_to_file(\"res://x.tscn\")"), [])
	check("unknown bare call", problems(sym, P, hit, "\tjump_now()").size(), 1)
	check("inherited bare call", problems(sym, P, hit, "\tmove_and_slide()"), [])
	check("global functions", problems(sym, P, hit, "\tprint(clampf(1.0, 0.0, 2.0), len([1]))"), [])
	check("function added by the same edit", problems(sym, P, hit, "\tflash()\n\nfunc flash():\n\tpass"), [])
	check("node in scene", problems(sym, P, hit, "\t$Sprite2D.flip_h = true"), [])
	check("missing node", problems(sym, P, hit, "\t$Sprite.flip_h = true").size(), 1)
	check("node inside an instanced child may exist", problems(sym, P, hit, "\t$HealthComponent/Anything.show()"), [])
	check("wrong method on node", problems(sym, P, hit, "\t$Sprite2D.flip()").size(), 1)
	check("autoload", problems(sym, P, hit, "\tGameState.nonexistent()").size(), 1)
	check("engine singleton", problems(sym, P, hit, "\tif Input.is_action_pressed(\"ui_up\"): pass"), [])
	check("engine singleton wrong", problems(sym, P, hit, "\tif Input.is_key_down(\"ui_up\"): pass").size(), 1)
	check("annotation not a call", problems(sym, P, "const SPEED = 300.0", "@export_range(0, 10) var x := 1"), [])
	check("strings ignored", problems(sym, P, hit, "\tprint(\"foo.bar() $Nope\")"), [])
	check("made-up signal", problems(sym, P, hit, "\tdied.emit()").size(), 1)
	check("made-up signal by name", problems(sym, P, hit, "\temit_signal(\"died\")").size(), 1)
	check("engine signal by name", problems(sym, P, hit, "\temit_signal(\"ready\")"), [])
	check("signal of a member", problems(sym, P, hit, "\thealth.died.connect(queue_free)"), [])
	check("unknown class", problems(sym, P, hit, "\tQueue.free()").size(), 1)
	check("known class and builtin", problems(sym, P, hit, "\tprint(Vector2.ZERO, JSON.stringify({}), OS.get_name(), HealthComponent.new())"), [])
	check("constant is not a class", problems(sym, P, hit, "\tprint(SPEED_X.y)"), [])
	check("untyped parameter", problems(sym, P, hit, "\tdmg.whatever()"), [])
	check("inner class skipped", problems(sym, P, hit, "\nclass Inner:\n\tfunc f():\n\t\tg()"), [])

	var E := "res://scripts/enemy.gd"
	var ready := "func _ready():"
	check("timer from onready", problems(sym, E, ready, "\tlunge_time.start()"), [])
	check("timer wrong method", problems(sym, E, ready, "\tlunge_time.begin()").size(), 1)
	check("typed var of user class", problems(sym, E, ready, "\tplayer_obj.take_hit(1)"), [])
	check("typed var wrong method", problems(sym, E, ready, "\tplayer_obj.hurt(1)").size(), 1)
	check("inherited member of user class", problems(sym, E, ready, "\tprint(player_obj.velocity)"), [])

	var S := "res://scripts/spike.gd"
	var body := "func _on_body_entered(body):"
	check("missing node in spike", problems(sym, S, body, "\t$Hero.take_hit(10)").size(), 1)
	check("narrowed by is", problems(sym, S, body, "\tif body is Enemy:\n\t\tbody.lunge()").size(), 1)
	check("narrowed by is ok", problems(sym, S, body, "\tif body is Enemy:\n\t\tbody.speed *= 2"), [])
	check("narrowing ends with block", problems(sym, S, body, "\tif body is Enemy:\n\t\tpass\n\tbody.lunge()"), [])

	var api: Array = sym.api_blocks(E, FileAccess.get_file_as_string(E), 30, {}, 20000)
	var names := api.map(func(b): return b[0])
	check("api has Timer", names.has("godot/Timer.gd"), true)
	check("api has Player stub", names.has("scripts/player.gd"), true)
	check("api has base class", names.has("godot/CharacterBody2D.gd"), true)
	var timer_stub: String = api[names.find("godot/Timer.gd")][1]
	check("timer stub", timer_stub.contains("func start(time_sec: float = -1) -> void") and timer_stub.contains("signal timeout()"), true)
	check("no accessors in stub", timer_stub.contains("func set_wait_time"), false)
	check("scene tree text", sym.scene_tree_text(E).contains("LungeTime (Timer)"), true)

	# Only the hunks with problems are dropped.
	var lines := FileAccess.get_file_as_string(P).split("\n")
	var at := lines.find(hit)
	var window := lines.slice(at, at + 5)
	var target := window.duplicate()
	target.insert(1, "\thealth.take_damage(dmg)")  # made up
	target.append("\tprint(dmg)")                  # fine
	var r: Dictionary = sym.filter_target(P, lines, at, window, target)
	check("drops bad hunk only", [r.target.has("\thealth.take_damage(dmg)"), r.target.has("\tprint(dmg)"), r.dropped], [false, true, 1])


func test_formats() -> void:
	# Zeta region markers: Zed's own test cases (V0316 sizes are 3..8 lines).
	var t := "aaa\nbbb\nccc\n"
	check("zeta small block", Context.zeta_marker_offsets(t, 3, 8), [0, t.length()])
	t = "aaa\nbbb\nccc\n\nddd\neee\nfff\n"
	check("zeta blank line split", Context.zeta_marker_offsets(t, 3, 8).has(13), true)
	check("zeta max lines split", Context.zeta_marker_offsets("1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n", 3, 8).size() >= 3, true)
	t = "a1\na2\na3\na4\na5\na6\na7\na8\n}\ncase 'x': {\nbody\n"
	check("zeta nudge past closer", Context.zeta_marker_offsets(t, 3, 8).has(t.find("case 'x'")), true)
	t = "a1\na2\na3\na4\na5\na6\na7\na8\n}\n}\n}\n}\n}\ncase 'x': {\nbody\n"
	check("zeta nudge limit", Context.zeta_marker_offsets(t, 3, 8).has(t.find("case 'x'")), false)
	t = "l1\nl2\nl3\n\nl5\nl6\nl7\nl8\nl9\nl10\nl11\nl12\nl13\n"
	check("zeta v0318 bigger blocks", Context.zeta_marker_offsets(t).size() < Context.zeta_marker_offsets(t, 3, 8).size(), true)
	check("zeta empty", Context.zeta_marker_offsets(""), [0, 0])

	# Zed's sample prompt: our markers land where Zed's did, and its output decodes.
	var sample := FileAccess.get_file_as_string("res://tests/fixtures/zeta-2.1-sample.prompt")
	var section := sample.substr(sample.rfind("<filename>"))
	section = section.substr(section.find("<|marker_1|>")).trim_suffix("<[fim-middle]>").trim_suffix("\n")
	section = section.replace("<|user_cursor|>", "")
	var editable := ""
	var want := PackedInt32Array()
	var re := RegEx.create_from_string("<\\|marker_\\d+\\|>")
	var pos := 0
	for m in re.search_all(section):
		editable += section.substr(pos, m.get_start() - pos)
		want.append(editable.length())
		pos = m.get_end()
	editable += section.substr(pos)
	check("zeta sample marker offsets", Context.zeta_marker_offsets(editable), want)
	var req := {zeta = {editable = editable, offsets = want}, window = editable.split("\n")}
	var out: PackedStringArray = Context.zeta_decode(req, FileAccess.get_file_as_string("res://tests/fixtures/zeta-2.1-sample.output"))
	check("zeta sample decode", "\n".join(out).contains("project::Event::DiskBasedDiagnosticsFinished { .. } => {"), true)
	check("zeta decode keeps the rest", out.size(), editable.split("\n").size())
	check("zeta no-edit", Context.zeta_decode(req, "<|marker_2|><|marker_2|>"), req.window)
	var small := {zeta = {editable = "a\nb", offsets = PackedInt32Array([0, 3])}, window = PackedStringArray(["a", "b"])}
	check("zeta trailing newline before last marker", Context.zeta_decode(small, "<|marker_1|>a\nB\n<|marker_2|>"), ["a", "B"])
	check("zeta partial", Context.zeta_decode(req, "<|marker_1|>abc"), PackedStringArray())

	# Prompt layouts on a real script.
	var s := FakeSettings.new()
	s.v["prompt/format"] = Context.Format.SWEEP_V2
	s.v["prompt/window_lines_above"] = 10
	s.v["prompt/window_lines_below"] = 10
	var P := "res://scripts/player.gd"
	var lines := FileAccess.get_file_as_string(P).split("\n")
	var at := lines.find("func take_hit(dmg):")
	var h := History.new()
	h.track(P, lines)
	var edited := lines.duplicate()
	edited[at + 1] = "\thealth.dam"
	h.observe(P, edited, at + 1)
	var r2: Dictionary = Context.new(s, h).build(P, edited, at + 1, 11, {})
	var p2: String = r2.prompt
	check("v2 header ranges", p2.contains("<|file_sep|>current/scripts/player.gd:%d:%d\n" % [r2.start + 1, r2.start + r2.window.size()]), true)
	check("v2 cursor marker", p2.contains("\thealth.dam<|cursor|>"), true)
	check("v2 diff header", RegEx.create_from_string("<\\|file_sep\\|>scripts/player.gd:\\d+:\\d+\\noriginal:").search(p2) != null, true)
	check("v2 prefill is the window above the cursor", r2.prefill, "\n".join(r2.window.slice(0, at + 1 - r2.start)) + "\n")
	check("v2 ends with prefill", p2.ends_with(r2.prefill), true)
	s.v["prompt/format"] = Context.Format.ZETA
	var rz: Dictionary = Context.new(s, h).build(P, edited, at + 1, 11, {})
	var pz: String = rz.prompt
	check("zeta starts with suffix", pz.begins_with("<[fim-suffix]>"), true)
	check("zeta ends with middle", pz.ends_with("\n<[fim-middle]>"), true)
	check("zeta cursor", pz.contains("\thealth.dam<|user_cursor|>"), true)
	check("zeta history", pz.contains("<filename>edit_history\n--- a/scripts/player.gd\n+++ b/scripts/player.gd\n@@"), true)
	check("zeta markers wrap window", "\n".join(rz.window) == rz.zeta.editable, true)
	check("zeta stop", rz.stop, [Context.ZETA_END])
