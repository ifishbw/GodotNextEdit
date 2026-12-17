extends SceneTree
## Builds prompts for a few typing scenarios, with and without signature stubs, and
## writes them as JSON for an outside script to send to the model.
## godot --headless --path . -s res://tests/build_ab_prompts.gd -- <out.json>

const History = preload("res://addons/next_edit/history.gd")
const Context = preload("res://addons/next_edit/context.gd")

class S:
	var v := {
		"prompt/window_lines_above": 10, "prompt/window_lines_below": 10,
		"server/context_tokens": 8192, "server/max_output_tokens": 512,
		"prompt/cursor_marker": false, "prompt/lock_lines_above_cursor": -1,
		"prompt/max_recent_diffs": 6, "prompt/file_context_lines": 300,
		"prompt/max_related_files": 6, "prompt/related_file_max_chars": 3000,
		"prompt/include_scene_tree": true, "prompt/api_max_chars": 8000, "server/backend": 0,
	}
	func get_value(k): return v[k]

# [name, path, line to replace (exact text), replacement lines; the caret ends the last one]
const CASES := [
	["spike: call on narrowed body", "res://scripts/spike.gd", "\t\t$Player.take_hit(10)", ["\t\tbody."]],
	["enemy: new stun func", "res://scripts/enemy.gd", "\tlunged = true", ["\tlunged = true", "", "func stun(seconds):", "\t"]],
	["player: die func", "res://scripts/player.gd", "\t\tqueue_free()", ["\t\tdie()", "", "func die():", "\t"]],
	["enemy: hit player on contact", "res://scripts/enemy.gd", "\t\tplayer_obj.take_hit(10)", ["\t\tplayer_obj."]],
	["player: score on heal", "res://scripts/player.gd", "\thealth.heal(amount)", ["\thealth.heal(amount)", "\tGameState."]],
	["enemy: flash sprite", "res://scripts/enemy.gd", "\tlunge_time.stop()", ["\tlunge_time.stop()", "\tsprite_2d."]],
	["player: scene change on death", "res://scripts/player.gd", "\t\tqueue_free()", ["\t\tget_tree()."]],
	["enemy: area check", "res://scripts/enemy.gd", "\tif body == player_obj:", ["\tif body is Player:", "\t\tbody."]],
]

func _init() -> void:
	var out := []
	for c in CASES:
		print("case ", c[0])
		var text := FileAccess.get_file_as_string(c[1])
		var lines := text.split("\n")
		var at := lines.find(c[2])
		assert(at >= 0, c[0])
		var edited := lines.duplicate()
		edited.remove_at(at)
		var k := 0
		for r in c[3]:
			edited.insert(at + k, r)
			k += 1
		var caret_line := at + k - 1
		for api in [3000]:
			var s := S.new()
			s.v["prompt/api_max_chars"] = api
			var h := History.new()
			h.track(c[1], lines)
			h.observe(c[1], edited, caret_line)
			var ctx := Context.new(s, h)
			print(" build api=", api)
			var req: Dictionary = ctx.build(c[1], edited, caret_line, edited[caret_line].length(), {})
			out.append({name = c[0], api = api, path = c[1], prompt = req.prompt, window = "\n".join(req.window), start = req.start})
	var f := FileAccess.open(OS.get_cmdline_user_args()[0], FileAccess.WRITE)
	f.store_string(JSON.stringify(out))
	f.close()
	print("wrote ", out.size())
	quit()
