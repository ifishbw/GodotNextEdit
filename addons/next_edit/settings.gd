@tool
extends RefCounted
## Editor Settings for the next-edit plugin (Editor > Editor Settings > Next Edit).

const PREFIX := "next_edit/"

# [key, default, type, hint, hint_string]
const DEFS := [
	["general/enabled", true, TYPE_BOOL, PROPERTY_HINT_NONE, ""],
	["general/trigger_on_caret_move", true, TYPE_BOOL, PROPERTY_HINT_NONE, ""],
	["general/debounce_ms", 120, TYPE_INT, PROPERTY_HINT_RANGE, "0,2000,10"],
	["general/jump_distance_lines", 2, TYPE_INT, PROPERTY_HINT_RANGE, "0,50,1"],
	["general/suggest_in_comments", true, TYPE_BOOL, PROPERTY_HINT_NONE, ""],
	["server/backend", 0, TYPE_INT, PROPERTY_HINT_ENUM, "Ollama,OpenAI-compatible (llama-server/vLLM/LM Studio),Anthropic (Claude)"],
	["server/url", "http://127.0.0.1:11434", TYPE_STRING, PROPERTY_HINT_NONE, ""],
	["server/model", "hf.co/sweepai/sweep-next-edit-1.5B", TYPE_STRING, PROPERTY_HINT_NONE, ""],
	["server/api_key", "", TYPE_STRING, PROPERTY_HINT_PASSWORD, ""],
	["server/anthropic_api_key", "", TYPE_STRING, PROPERTY_HINT_PASSWORD, ""],
	["server/claude_thinking", 0, TYPE_INT, PROPERTY_HINT_ENUM, "Off (fastest),Low,Medium,High"],
	["server/timeout_ms", 10000, TYPE_INT, PROPERTY_HINT_RANGE, "500,60000,100"],
	["server/max_output_tokens", 512, TYPE_INT, PROPERTY_HINT_RANGE, "32,2048,1"],
	["server/context_tokens", 8192, TYPE_INT, PROPERTY_HINT_RANGE, "1024,32768,256"],
	["server/keep_alive", "30m", TYPE_STRING, PROPERTY_HINT_NONE, ""],
	["prompt/format", 0, TYPE_INT, PROPERTY_HINT_ENUM, "Sweep 1.5B,Sweep 2 (7B),Zeta 2.1"],
	["prompt/window_lines_above", 10, TYPE_INT, PROPERTY_HINT_RANGE, "0,60,1"],
	["prompt/window_lines_below", 10, TYPE_INT, PROPERTY_HINT_RANGE, "0,60,1"],
	["prompt/file_context_lines", 300, TYPE_INT, PROPERTY_HINT_RANGE, "0,2000,10"],
	["prompt/max_recent_diffs", 6, TYPE_INT, PROPERTY_HINT_RANGE, "0,20,1"],
	["prompt/max_related_files", 6, TYPE_INT, PROPERTY_HINT_RANGE, "0,30,1"],
	["prompt/related_file_max_chars", 3000, TYPE_INT, PROPERTY_HINT_RANGE, "200,20000,100"],
	["prompt/include_scene_tree", true, TYPE_BOOL, PROPERTY_HINT_NONE, ""],
	["prompt/api_max_chars", 0, TYPE_INT, PROPERTY_HINT_RANGE, "0,30000,100"],
	["checks/hide_unknown_calls", true, TYPE_BOOL, PROPERTY_HINT_NONE, ""],
	["prompt/cursor_marker", false, TYPE_BOOL, PROPERTY_HINT_NONE, ""],
	["prompt/lock_lines_above_cursor", -1, TYPE_INT, PROPERTY_HINT_RANGE, "-1,60,1"],
	["keys/accept", "Tab", TYPE_STRING, PROPERTY_HINT_NONE, ""],
	["keys/accept_word", "Ctrl+Right", TYPE_STRING, PROPERTY_HINT_NONE, ""],
	["keys/dismiss", "Escape", TYPE_STRING, PROPERTY_HINT_NONE, ""],
	["keys/trigger", "Alt+Backslash", TYPE_STRING, PROPERTY_HINT_NONE, ""],
	["appearance/ghost_alpha", 0.5, TYPE_FLOAT, PROPERTY_HINT_RANGE, "0.1,1,0.05"],
	["appearance/show_hints", true, TYPE_BOOL, PROPERTY_HINT_NONE, ""],
	["debug/log_requests", false, TYPE_BOOL, PROPERTY_HINT_NONE, ""],
]

var _es: EditorSettings
var _cache := {}


func _init() -> void:
	_es = EditorInterface.get_editor_settings()
	for d in DEFS:
		var key: String = PREFIX + d[0]
		if not _es.has_setting(key):
			_es.set_setting(key, d[1])
		_es.set_initial_value(key, d[1], false)
		_es.add_property_info({name = key, type = d[2], hint = d[3], hint_string = d[4]})
	refresh()


func refresh() -> void:
	_cache.clear()
	for d in DEFS:
		_cache[d[0]] = _es.get_setting(PREFIX + d[0])


func get_value(key: String):
	return _cache.get(key)


func set_value(key: String, value) -> void:
	_es.set_setting(PREFIX + key, value)
	_cache[key] = value


## Parses "Ctrl+Shift+Right"-style strings into a matcher dictionary.
static func parse_key(s: String) -> Dictionary:
	var out := {keycode = KEY_NONE, ctrl = false, shift = false, alt = false, meta = false}
	if s.strip_edges().is_empty():
		return out
	for part in s.split("+"):
		var p := part.strip_edges()
		match p.to_lower():
			"ctrl", "control":
				out.ctrl = true
			"shift":
				out.shift = true
			"alt":
				out.alt = true
			"cmd", "meta", "command":
				out.meta = true
			_:
				out.keycode = OS.find_keycode_from_string(p)
	return out


static func key_matches(ev: InputEventKey, k: Dictionary) -> bool:
	if k.keycode == KEY_NONE:
		return false
	var code := ev.keycode if ev.keycode != KEY_NONE else ev.physical_keycode
	return code == k.keycode and ev.ctrl_pressed == k.ctrl and ev.shift_pressed == k.shift \
		and ev.alt_pressed == k.alt and ev.meta_pressed == k.meta
