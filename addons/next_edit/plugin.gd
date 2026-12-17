@tool
extends EditorPlugin
## Next Edit: Cursor-style next-edit suggestions in Godot's script editor, from a
## local Sweep Next-Edit model served by Ollama or any OpenAI-compatible server.
##
##   Tab         accept the suggestion, or jump to the next suggested edit
##   Ctrl+Right  accept the next word
##   Esc         dismiss
##   Alt+\       ask for a suggestion now

const Settings = preload("settings.gd")
const History = preload("history.gd")
const Context = preload("context.gd")
const Client = preload("client.gd")
const Overlay = preload("overlay.gd")
const Diff = preload("diff.gd")
const Symbols = preload("symbols.gd")
const Profiles = preload("profiles.gd")

enum Menu { ENABLED = 1, HIDE_CALLS, SIGNATURES, DEBUG, NEW_PROFILE, DELETE_PROFILE, PROFILE = 100 }
## $ per million tokens [input, output] for working out what Claude requests cost.
const PRICES := {"claude-haiku-5-5": [0.10, 0.50], "claude-sonnet-5-5": [2.0, 10.0], "claude-opus-5-5": [4.0, 20.0]}

var settings
var history
var context
var symbols
var profiles
var client
var overlay

var _ce: CodeEdit
var _path := ""
var _timer: Timer
var _status_btn: Button
var _dock: EditorDock
var _log: TextEdit
var _probe: HTTPRequest

var _req := {}
var _pred := {}
var _hunk := {}
var _applying := false
var _apply_before := PackedStringArray()
var _last_version := -1
var _last_caret := Vector2i(-1, -1)
var _rejected := {}
var _cache := {}
var _cache_order: Array = []
var _keys := {}
var _status := "idle"
var _status_detail := ""
var _last_stats := ""
var _hidden_count := 0
var _hidden_last := ""
var _check_cache := {}
var _menu: PopupMenu
var _name_dialog: ConfirmationDialog
var _name_edit: LineEdit
var _switching := false
var _api_chars_on := 8000
var _spend := {requests = 0, input = 0, cache_read = 0, cache_write = 0, output = 0, dollars = 0.0}


# --- lifecycle --------------------------------------------------------------------

func _enter_tree() -> void:
	settings = Settings.new()
	history = History.new()
	symbols = Symbols.new()
	profiles = Profiles.new(settings)
	context = Context.new(settings, history, symbols)
	client = Client.new()
	client.settings = settings
	client.name = "NextEditClient"
	add_child(client)
	client.partial.connect(_on_partial)
	client.finished.connect(_on_finished)
	client.failed.connect(_on_failed)
	overlay = Overlay.new()
	_timer = Timer.new()
	_timer.one_shot = true
	add_child(_timer)
	_timer.timeout.connect(_request_now)
	_probe = HTTPRequest.new()
	_probe.timeout = 120.0
	add_child(_probe)
	_probe.request_completed.connect(_on_probe_done)

	_status_btn = Button.new()
	_status_btn.flat = true
	_status_btn.focus_mode = Control.FOCUS_NONE
	_status_btn.pressed.connect(_show_menu)
	add_control_to_container(CONTAINER_TOOLBAR, _status_btn)
	_menu = PopupMenu.new()
	_menu.id_pressed.connect(_on_menu)
	_status_btn.add_child(_menu)
	_name_dialog = ConfirmationDialog.new()
	_name_dialog.title = "New Next Edit profile"
	_name_edit = LineEdit.new()
	_name_edit.placeholder_text = "Profile name"
	_name_edit.custom_minimum_size = Vector2(280, 0)
	_name_dialog.add_child(_name_edit)
	_name_dialog.register_text_enter(_name_edit)
	_name_dialog.confirmed.connect(func(): _new_profile(_name_edit.text))
	EditorInterface.get_base_control().add_child(_name_dialog)

	EditorInterface.get_editor_settings().settings_changed.connect(_on_settings_changed)
	EditorInterface.get_resource_filesystem().filesystem_changed.connect(symbols.invalidate_scenes)
	var se := EditorInterface.get_script_editor()
	se.editor_script_changed.connect(_on_script_changed)
	_apply_settings()
	_on_script_changed.call_deferred(null)
	_check_server.call_deferred()


func _exit_tree() -> void:
	var es := EditorInterface.get_editor_settings()
	if es.settings_changed.is_connected(_on_settings_changed):
		es.settings_changed.disconnect(_on_settings_changed)
	var fs := EditorInterface.get_resource_filesystem()
	if symbols and fs.filesystem_changed.is_connected(symbols.invalidate_scenes):
		fs.filesystem_changed.disconnect(symbols.invalidate_scenes)
	var se := EditorInterface.get_script_editor()
	if se and se.editor_script_changed.is_connected(_on_script_changed):
		se.editor_script_changed.disconnect(_on_script_changed)
	_detach()
	if client:
		client.cancel()
	if overlay:
		overlay.detach()
		overlay.free()
		overlay = null
	if _status_btn:
		remove_control_from_container(CONTAINER_TOOLBAR, _status_btn)
		_status_btn.queue_free()
	if _name_dialog:
		_name_dialog.queue_free()
	_set_dock(false)


func _apply_settings() -> void:
	settings.refresh()
	for k in ["accept", "accept_word", "dismiss", "trigger"]:
		_keys[k] = Settings.parse_key(settings.get_value("keys/" + k))
	overlay.ghost_alpha = settings.get_value("appearance/ghost_alpha")
	overlay.show_hints = settings.get_value("appearance/show_hints")
	_set_dock(settings.get_value("debug/log_requests"))
	if not settings.get_value("general/enabled"):
		_clear_pred()
		client.cancel()
		_set_status("off")
	elif _status == "off":
		_set_status("idle")
	else:
		_update_status_button()


func _on_settings_changed() -> void:
	if _switching:
		return
	var es := EditorInterface.get_editor_settings()
	var server_changed := false
	for k in es.get_changed_settings():
		if str(k).begins_with(Settings.PREFIX + "server/"):
			server_changed = true
	_apply_settings()
	profiles.save_active()
	if server_changed:
		_check_server()


func _toggle_enabled() -> void:
	settings.set_value("general/enabled", not settings.get_value("general/enabled"))
	_apply_settings()


# --- status menu: profiles and toggles ------------------------------------------------

func _show_menu() -> void:
	_menu.clear()
	_menu.add_check_item("Enabled", Menu.ENABLED)
	_menu.set_item_checked(-1, settings.get_value("general/enabled"))
	_menu.add_separator("Model profile")
	var names: Array = profiles.names()
	for i in names.size():
		_menu.add_radio_check_item(names[i], Menu.PROFILE + i)
		_menu.set_item_checked(-1, names[i] == profiles.active)
	_menu.add_item("New profile from current settings...", Menu.NEW_PROFILE)
	_menu.add_item("Delete profile \"%s\"" % profiles.active, Menu.DELETE_PROFILE)
	_menu.set_item_disabled(-1, names.size() <= 1)
	_menu.add_separator("Accuracy (saved in the profile)")
	_menu.add_check_item("Hide made-up calls", Menu.HIDE_CALLS)
	_menu.set_item_checked(-1, settings.get_value("checks/hide_unknown_calls"))
	_menu.set_item_tooltip(-1, "Hide suggested edits that call functions, or use members, nodes or signals, that don't exist.")
	_menu.add_check_item("Signature context", Menu.SIGNATURES)
	_menu.set_item_checked(-1, int(settings.get_value("prompt/api_max_chars")) > 0)
	_menu.set_item_tooltip(-1, "Add the methods and signatures of the classes the script uses to the prompt.\nHelps bigger models like Claude; didn't help Sweep 1.5B in testing.")
	_menu.add_separator()
	_menu.add_check_item("Debug log", Menu.DEBUG)
	_menu.set_item_checked(-1, settings.get_value("debug/log_requests"))
	_menu.reset_size()
	var r := Rect2(_status_btn.get_screen_position(), _status_btn.size)
	_menu.popup(Rect2i(Vector2i(int(r.position.x), int(r.end.y)), Vector2i.ZERO))


func _on_menu(id: int) -> void:
	match id:
		Menu.ENABLED:
			_toggle_enabled()
		Menu.HIDE_CALLS:
			settings.set_value("checks/hide_unknown_calls", not settings.get_value("checks/hide_unknown_calls"))
			_settings_changed_here()
		Menu.SIGNATURES:
			var n := int(settings.get_value("prompt/api_max_chars"))
			if n > 0:
				_api_chars_on = n
			settings.set_value("prompt/api_max_chars", 0 if n > 0 else _api_chars_on)
			_settings_changed_here()
		Menu.DEBUG:
			settings.set_value("debug/log_requests", not settings.get_value("debug/log_requests"))
			_apply_settings()
		Menu.NEW_PROFILE:
			_name_edit.text = ""
			_name_dialog.popup_centered()
			_name_edit.grab_focus()
		Menu.DELETE_PROFILE:
			_switching = true
			profiles.remove(profiles.active)
			_switching = false
			_profile_switched()
		_:
			if id >= Menu.PROFILE:
				var names: Array = profiles.names()
				if id - Menu.PROFILE < names.size():
					var old_model: String = settings.get_value("server/model")
					var old_ollama := int(settings.get_value("server/backend")) == Client.Backend.OLLAMA
					_switching = true
					profiles.switch_to(names[id - Menu.PROFILE])
					_switching = false
					if old_ollama and old_model != settings.get_value("server/model"):
						_unload_ollama_model(old_model)
					_profile_switched()


## Frees the VRAM of a model we switched away from (Ollama would otherwise keep it
## loaded next to the new one for keep_alive).
func _unload_ollama_model(model: String) -> void:
	var req := HTTPRequest.new()
	add_child(req)
	req.request_completed.connect(func(_r, _c, _h, _b): req.queue_free())
	var url: String = str(settings.get_value("server/url")).strip_edges().trim_suffix("/")
	req.request(url + "/api/generate", ["Content-Type: application/json"], HTTPClient.METHOD_POST,
		JSON.stringify({model = model, keep_alive = 0}))


func _settings_changed_here() -> void:
	_apply_settings()
	profiles.save_active()
	_restart_suggestions()


func _new_profile(name: String) -> void:
	profiles.create(name)
	_update_status_button()


func _profile_switched() -> void:
	_apply_settings()
	_restart_suggestions()
	_check_server()


func _restart_suggestions() -> void:
	client.cancel()
	_req = {}
	_check_cache.clear()
	_clear_pred()
	if _status != "off":
		_set_status("idle")


# --- attach to the current script editor -------------------------------------------

func _on_script_changed(_script) -> void:
	var se := EditorInterface.get_script_editor()
	var ed := se.get_current_editor()
	var script := se.get_current_script()
	if ed == null or script == null or script.resource_path.is_empty():
		_detach()
		return
	var base := ed.get_base_editor()
	if not base is CodeEdit:
		_detach()
		return
	_attach(base, script.resource_path)


func _attach(ce: CodeEdit, path: String) -> void:
	if _ce == ce and _path == path:
		return
	_detach()
	_ce = ce
	_path = path
	ce.text_changed.connect(_on_text_changed)
	ce.caret_changed.connect(_on_caret_changed)
	ce.gui_input.connect(_on_gui_input)
	ce.tree_exiting.connect(_detach)
	overlay.attach(ce)
	history.track(path, _lines())
	context.note_focus(path)
	_last_version = ce.get_version()
	_last_caret = _caret()


func _detach() -> void:
	_timer.stop()
	client.cancel()
	_req = {}
	_clear_pred()
	if _ce != null and is_instance_valid(_ce):
		for pair in [[_ce.text_changed, _on_text_changed], [_ce.caret_changed, _on_caret_changed],
				[_ce.gui_input, _on_gui_input], [_ce.tree_exiting, _detach]]:
			if pair[0].is_connected(pair[1]):
				pair[0].disconnect(pair[1])
	if overlay:
		overlay.detach()
	_ce = null
	_path = ""


func _valid() -> bool:
	return _ce != null and is_instance_valid(_ce) and _ce.is_inside_tree()


func _lines() -> PackedStringArray:
	return _ce.text.split("\n")


func _caret() -> Vector2i:
	return Vector2i(_ce.get_caret_line(), _ce.get_caret_column())


func _open_texts() -> Dictionary:
	var out := {}
	var se := EditorInterface.get_script_editor()
	var scripts := se.get_open_scripts()
	var editors := se.get_open_script_editors()
	if scripts.size() != editors.size():
		return out
	for i in scripts.size():
		var s: Script = scripts[i]
		var be = editors[i].get_base_editor()
		if s and not s.resource_path.is_empty() and be is TextEdit:
			out[s.resource_path] = be.text
	return out


# --- buffer events -----------------------------------------------------------------

func _on_text_changed() -> void:
	if not _valid():
		return
	var lines := _lines()
	_last_version = _ce.get_version()
	_last_caret = _caret()
	if _applying:
		_applying = false
		history.record_accept(_path, _apply_before, lines, _last_caret.x)
		_after_accept(lines)
		return
	history.observe(_path, lines, _last_caret.x)
	if not _pred.is_empty():
		if _typed_toward_prediction(lines):
			_present(lines)
			return
		_clear_pred()
	_schedule()


func _on_caret_changed() -> void:
	_check_caret.call_deferred()


func _check_caret() -> void:
	if not _valid():
		return
	var ver := _ce.get_version()
	var caret := _caret()
	if ver != _last_version:
		_last_version = ver
		_last_caret = caret
		return
	if caret == _last_caret:
		return
	var moved_line := caret.x != _last_caret.x
	_last_caret = caret
	if not _hunk.is_empty():
		var hs: int = _hunk.old_start
		var he: int = hs + maxi(_hunk.old_count, 1) - 1
		if not _hunk.jump and caret.x >= hs - 1 and caret.x <= he + 1:
			_present(_lines())
			return
		_clear_pred()
	if moved_line and settings.get_value("general/trigger_on_caret_move"):
		_schedule()


# --- requests ----------------------------------------------------------------------

func _schedule(delay_ms := -1) -> void:
	if not settings.get_value("general/enabled") or not _valid():
		return
	if client.is_busy():
		client.cancel()
		_req = {}
		_set_status("idle")
	if delay_ms < 0:
		delay_ms = settings.get_value("general/debounce_ms")
	_timer.start(maxf(delay_ms, 1) / 1000.0)


func _request_now(force := false) -> void:
	if not _valid() or (not settings.get_value("general/enabled") and not force):
		return
	if not _pred.is_empty() and not force:
		return
	if _ce.has_selection() or _ce.get_caret_count() > 1:
		return
	var caret := _caret()
	if not settings.get_value("general/suggest_in_comments") and _ce.is_in_comment(caret.x, caret.y) != -1:
		return
	var lines := _lines()
	var req: Dictionary = context.build(_path, lines, caret.x, caret.y, _open_texts())
	req.version = _ce.get_version()
	req.key = ("%s|%s|%s|%s" % [settings.get_value("server/backend"), settings.get_value("server/model"),
		settings.get_value("server/claude_thinking"), req.prompt]).hash()
	req.force = force
	if _cache.has(req.key):
		req.id = -1
		_handle_output(req, _cache[req.key], {cached = true})
		return
	var max_tokens: int = settings.get_value("server/max_output_tokens")
	req.sent_ms = Time.get_ticks_msec()
	req.id = client.start(req, max_tokens, req.stop)
	_req = req
	_set_status("thinking")


func _on_partial(id: int, text: String) -> void:
	if _req.is_empty() or id != _req.id or not _pred.is_empty() or not _still_valid(_req):
		return
	if _req.format == Context.Format.ZETA:
		# Usable as soon as two region markers have arrived.
		var z := Context.zeta_decode(_req, text)
		if not z.is_empty() and z != _req.window:
			_set_prediction(_req, z, true)
		return
	var full: String = _req.prefill + text
	var nl := full.rfind("\n")
	if nl < 0:
		return
	var done := full.substr(0, nl).split("\n")
	var target := _complete_partial(_req.window, done)
	if target.is_empty():
		return
	_set_prediction(_req, target, true)


func _on_finished(id: int, text: String, info: Dictionary) -> void:
	if _req.is_empty() or id != _req.id:
		return
	var req := _req
	_req = {}
	_set_status("idle")
	var full: String = req.prefill + text
	_cache[req.key] = full
	_cache_order.append(req.key)
	if _cache_order.size() > 64:
		_cache.erase(_cache_order.pop_front())
	_last_stats = "%d ms (first token %d ms), %d prompt + %d output tokens" % [
		info.get("total_ms", 0), info.get("first_token_ms", -1),
		info.get("prompt_eval_count", 0), info.get("eval_count", 0)]
	if info.has("cache_read"):
		_add_spend(info)
	_handle_output(req, full, info)


## Running token and cost totals for Claude requests (shown in the status tooltip).
func _add_spend(info: Dictionary) -> void:
	_last_stats += " (%d cached)" % info.cache_read
	_spend.requests += 1
	_spend.input += info.get("input_tokens", 0)
	_spend.cache_read += info.cache_read
	_spend.cache_write += info.get("cache_write", 0)
	_spend.output += info.get("eval_count", 0)
	var price = PRICES.get(str(settings.get_value("server/model")))
	if price != null:
		# Cache reads cost 0.1x the input price, 5-minute cache writes 1.25x.
		_spend.dollars += (info.get("input_tokens", 0) + info.cache_read * 0.1 + info.get("cache_write", 0) * 1.25) * price[0] / 1e6 \
			+ info.get("eval_count", 0) * price[1] / 1e6


func _on_failed(id: int, message: String) -> void:
	if not _req.is_empty() and id == _req.id:
		_req = {}
	_set_status("error", message)
	_log_line("ERROR: " + message)


func _handle_output(req: Dictionary, full: String, info: Dictionary) -> void:
	var target := PackedStringArray()
	if req.format == Context.Format.ZETA:
		target = Context.zeta_decode(req, full.replace(Context.ZETA_END, ""))
		if target == req.window:
			target = PackedStringArray()
	else:
		target = _clean_output(full, req.window, str(info.get("done_reason", "")) == "length")
	_log_request(req, full, info)
	if not _still_valid(req):
		return
	if not _pred.is_empty():
		if _pred.req_id == req.id and _pred.provisional:
			if target.is_empty():
				_clear_pred()
			else:
				_set_prediction(req, target, false)
		return
	if target.is_empty():
		return
	_set_prediction(req, target, false)


func _still_valid(req: Dictionary) -> bool:
	return _valid() and _path == req.path and _ce.get_version() == req.version


## The model's rewritten window as lines, or [] when it suggests nothing usable.
func _clean_output(full: String, window: PackedStringArray, truncated: bool) -> PackedStringArray:
	var text := full
	for t in Context.STOP_TOKENS:
		var i := text.find(t)
		if i >= 0:
			text = text.substr(0, i)
	text = text.replace("<|cursor|>", "")
	text = text.replace("\r", "").strip_edges(false, true)
	var out := text.split("\n")
	if text.is_empty():
		out = PackedStringArray()
	# Compare without the window's trailing blank lines, then put them back.
	var w := window.duplicate()
	var trailing := PackedStringArray()
	while not w.is_empty() and w[-1].strip_edges().is_empty():
		trailing.insert(0, w[-1])
		w.remove_at(w.size() - 1)
	if not out.is_empty() and not w.is_empty() and out[-1] == w[-1].strip_edges(false, true):
		out[-1] = w[-1]
	if truncated:
		out = _complete_partial(window, out)
		if out.is_empty():
			return PackedStringArray()
	else:
		out.append_array(trailing)
	if out == window:
		return PackedStringArray()
	# Throw away rewrites that delete most of the window: the model lost track.
	if window.size() >= 6 and out.size() < window.size() / 2:
		return PackedStringArray()
	return out


## For output that stopped early: when the last lines line up with the window again,
## assume the rest of the window is unchanged. Returns [] when it can't tell yet.
func _complete_partial(window: PackedStringArray, done: PackedStringArray) -> PackedStringArray:
	var hunks := Diff.diff_lines(window, done)
	if hunks.size() < 2:
		return PackedStringArray()
	var last: Dictionary = hunks[-1]
	if not last.new_lines.is_empty() or last.old_start + last.old_count != window.size():
		return PackedStringArray()
	var prev: Dictionary = hunks[-2]
	if prev.old_start + prev.old_count > last.old_start - 2:
		return PackedStringArray()
	var target := done.duplicate()
	target.append_array(window.slice(last.old_start))
	return target


# --- predictions -------------------------------------------------------------------

func _pred_key(path: String, start: int, target: PackedStringArray) -> String:
	return "%s:%d:%d" % [path, start, "\n".join(target).hash()]


func _set_prediction(req: Dictionary, target: PackedStringArray, provisional: bool) -> void:
	var key := _pred_key(req.path, req.start, target)
	if _rejected.has(key) and not req.get("force", false):
		return
	var lines := _lines()
	var start: int = req.start
	_pred = {
		path = req.path, start = start, tail = req.tail, target = target,
		provisional = provisional, req_id = req.id, key = key,
		before = lines[start - 1] if start > 0 else null,
		cost = 1 << 30,
	}
	var window = _pred_window(lines)
	if window == null:
		_pred = {}
		return
	if settings.get_value("checks/hide_unknown_calls"):
		target = _drop_unknown_calls(lines, start, window, target, provisional)
		_pred.target = target
	var hunks := Diff.diff_lines(window, target)
	if hunks.is_empty() or hunks.all(func(h): return _whitespace_only(window, h)):
		_pred = {}
		return
	_pred.cost = Diff.hunks_cost(window, hunks)
	_present(lines)


## `target` without the edits that call functions, or use members or nodes, that
## don't exist (the model guessed them). See symbols.gd.
func _drop_unknown_calls(lines: PackedStringArray, start: int, window: PackedStringArray,
		target: PackedStringArray, provisional: bool) -> PackedStringArray:
	var key := "%d:%d:%d" % [start, "\n".join(window).hash(), "\n".join(target).hash()]
	if _check_cache.has(key):
		return _check_cache[key]
	var r: Dictionary = symbols.filter_target(_path, lines, start, window, target)
	var out: PackedStringArray = r.target
	if r.dropped > 0 and not provisional:
		_hidden_count += r.dropped
		_hidden_last = r.problems[0].message
		for p in r.problems:
			_log_line("Hid a suggested edit at line %d: %s" % [p.line + 1, p.message])
		_update_status_button()
	if not provisional:
		_check_cache[key] = out
		if _check_cache.size() > 64:
			_check_cache.clear()
	return out


## The prediction's window in the current buffer, or null when edits moved its edges.
func _pred_window(lines: PackedStringArray):
	if _pred.is_empty() or _pred.path != _path:
		return null
	var start: int = _pred.start
	var end: int = lines.size() - _pred.tail
	if end < start or start > lines.size():
		return null
	if start > 0 and (start - 1 >= lines.size() or lines[start - 1] != _pred.before):
		return null
	return lines.slice(start, end)


func _typed_toward_prediction(lines: PackedStringArray) -> bool:
	var window = _pred_window(lines)
	if window == null:
		return false
	var caret := _last_caret.x
	if caret < _pred.start or caret > lines.size() - _pred.tail:
		return false
	var hunks := Diff.diff_lines(window, _pred.target)
	if hunks.is_empty():
		return false
	var cost := Diff.hunks_cost(window, hunks)
	if cost >= _pred.cost:
		return false
	_pred.cost = cost
	return true


func _present(lines: PackedStringArray) -> void:
	var window = _pred_window(lines)
	if window == null:
		_clear_pred()
		return
	var hunks: Array = []
	for h in Diff.merge_close(Diff.diff_lines(window, _pred.target), window, 1):
		if not _whitespace_only(window, h):
			hunks.append(h)
	if hunks.is_empty():
		_clear_pred()
		return
	var caret := _caret().x
	var best: Dictionary = {}
	var best_d := 1 << 30
	for h in hunks:
		var a: int = _pred.start + h.old_start
		var b: int = a + maxi(h.old_count, 1) - 1
		var d := 0
		if caret < a:
			d = a - caret
		elif caret > b:
			d = caret - b + 1  # slight preference for edits below the caret
		if d < best_d:
			best_d = d
			best = h
	var jump := best_d > int(settings.get_value("general/jump_distance_lines"))
	_hunk = {
		old_start = _pred.start + best.old_start,
		old_count = best.old_count,
		new_lines = best.new_lines,
		jump = jump,
	}
	overlay.show_view(_make_view(_hunk, lines))
	_set_status("suggestion")


func _make_view(h: Dictionary, lines: PackedStringArray) -> Dictionary:
	if h.jump:
		return {kind = "jump", jump_line = clampi(h.old_start, 0, lines.size() - 1)}
	if h.old_count == 0:
		return {kind = "block", line = h.old_start, new_lines = h.new_lines}
	var old_lines := lines.slice(h.old_start, h.old_start + h.old_count)
	var old_text := "\n".join(old_lines)
	var new_text := "\n".join(h.new_lines)
	var aff := Diff.common_affixes(old_text, new_text)
	if old_text.length() - aff.x - aff.y == 0:
		var ins := new_text.substr(aff.x, new_text.length() - aff.x - aff.y)
		var lc := _offset_to_lc(old_lines, aff.x)
		var parts := ins.split("\n")
		return {
			kind = "inline", ins_line = h.old_start + lc.x, ins_col = lc.y,
			ins_first = parts[0], ins_rest = parts.slice(1),
		}
	return {
		kind = "diff", line = h.old_start, old_lines = old_lines, new_lines = h.new_lines,
		ranges = Diff.word_ranges(old_text, new_text),
	}


## True when a hunk only changes blank lines or whitespace: not worth a suggestion.
static func _whitespace_only(window: PackedStringArray, h: Dictionary) -> bool:
	var a := "".join(window.slice(h.old_start, h.old_start + h.old_count))
	var b := "".join(h.new_lines)
	for ws in [" ", "\t"]:
		a = a.replace(ws, "")
		b = b.replace(ws, "")
	return a == b


static func _offset_to_lc(lines: PackedStringArray, offset: int) -> Vector2i:
	var acc := 0
	for i in lines.size():
		if offset <= acc + lines[i].length():
			return Vector2i(i, offset - acc)
		acc += lines[i].length() + 1
	return Vector2i(maxi(0, lines.size() - 1), lines[-1].length() if not lines.is_empty() else 0)


func _clear_pred() -> void:
	_pred = {}
	_hunk = {}
	if overlay:
		overlay.clear()
	if _status == "suggestion":
		_set_status("idle")


# --- accept / jump / dismiss ---------------------------------------------------------

func _accept(word_only := false) -> void:
	if _hunk.is_empty() or not _valid():
		return
	if _hunk.jump:
		_jump_to(_hunk)
		return
	var lines := _lines()
	var a: int = _hunk.old_start
	var b: int = a + _hunk.old_count
	var ra := maxi(0, a - 1)
	var rb := mini(lines.size(), b + 1)
	var old_region := lines.slice(ra, rb)
	var new_region := lines.slice(ra, a)
	new_region.append_array(_hunk.new_lines)
	new_region.append_array(lines.slice(b, rb))
	var old_text := "\n".join(old_region)
	var new_text := "\n".join(new_region)
	var aff := Diff.common_affixes(old_text, new_text)
	var rem_from := aff.x
	var rem_to := old_text.length() - aff.y
	var ins := new_text.substr(aff.x, new_text.length() - aff.x - aff.y)
	if word_only and rem_from == rem_to:
		ins = _next_word(ins)
	var f := _offset_to_lc(old_region, rem_from)
	var t := _offset_to_lc(old_region, rem_to)
	var fl := ra + f.x
	var fc := f.y
	_apply_before = lines
	_applying = true
	_ce.cancel_code_completion()
	_ce.begin_complex_operation()
	if rem_to > rem_from:
		_ce.remove_text(fl, fc, ra + t.x, t.y)
	if not ins.is_empty():
		_ce.insert_text(ins, fl, fc)
	_ce.end_complex_operation()
	# Caret goes to the end of the inserted text, before any trailing line breaks.
	var parts := ins.strip_edges(false, true).split("\n") if not ins.strip_edges().is_empty() else ins.split("\n")
	var el := fl + parts.size() - 1
	var ec := (fc if parts.size() == 1 else 0) + parts[-1].length()
	_ce.set_caret_line(el)
	_ce.set_caret_column(ec)
	_last_caret = _caret()
	overlay.clear()
	_hunk = {}


static func _next_word(s: String) -> String:
	var i := 0
	while i < s.length() and (s[i] == " " or s[i] == "\t" or s[i] == "\n"):
		i += 1
	var word := false
	while i < s.length():
		var c := s.unicode_at(i)
		var is_word := (c >= 48 and c <= 57) or (c >= 65 and c <= 90) or (c >= 97 and c <= 122) or c == 95 or c > 127
		if is_word:
			word = true
			i += 1
		elif not word:
			i += 1
			break
		else:
			break
	return s.substr(0, maxi(i, 1))


func _after_accept(lines: PackedStringArray) -> void:
	if _pred.is_empty():
		_schedule(0)
		return
	var window = _pred_window(lines)
	if window == null or Diff.diff_lines(window, _pred.target).is_empty():
		_clear_pred()
		_schedule(0)
		return
	_pred.cost = Diff.hunks_cost(window, Diff.diff_lines(window, _pred.target))
	_present(lines)


func _jump_to(h: Dictionary) -> void:
	var line := clampi(h.old_start, 0, _ce.get_line_count() - 1)
	var text := _ce.get_line(line)
	var col := _ce.get_first_non_whitespace_column(line) if not text.strip_edges().is_empty() else text.length()
	_ce.set_caret_line(line)
	_ce.set_caret_column(col)
	if not _ce.is_line_in_viewport(line):
		_ce.center_viewport_to_caret()
	_last_caret = _caret()
	_present(_lines())


func _dismiss() -> void:
	if not _pred.is_empty():
		_rejected[_pred.key] = Time.get_ticks_msec()
		if _rejected.size() > 200:
			_rejected.erase(_rejected.keys()[0])
	_timer.stop()
	client.cancel()
	_req = {}
	_clear_pred()


# --- keys --------------------------------------------------------------------------

## Connected to the CodeEdit's gui_input signal, which fires before the CodeEdit
## handles the key, so accept_event() keeps Tab from inserting an indent.
func _on_gui_input(event: InputEvent) -> void:
	if not event is InputEventKey or not event.pressed or not _valid():
		return
	var ev := event as InputEventKey
	if Settings.key_matches(ev, _keys.trigger):
		_dismiss()
		_request_now(true)
		_ce.accept_event()
		return
	if _hunk.is_empty():
		return
	if Settings.key_matches(ev, _keys.accept):
		_accept()
	elif Settings.key_matches(ev, _keys.accept_word):
		_accept(true)
	elif Settings.key_matches(ev, _keys.dismiss) and not ev.echo:
		_dismiss()
	else:
		return
	_ce.accept_event()


# --- status, server check, debug log ---------------------------------------------------

func _set_status(s: String, detail := "") -> void:
	_status = s
	_status_detail = detail
	_update_status_button()


func _update_status_button() -> void:
	if _status_btn == null:
		return
	var enabled: bool = settings.get_value("general/enabled")
	var dot := "●"
	var color := Color(0.6, 0.6, 0.6)
	var s := _status if enabled else "off"
	match s:
		"off":
			dot = "○"
		"thinking":
			color = Color(1.0, 0.8, 0.3)
		"suggestion":
			color = Color(0.4, 0.9, 0.5)
		"error":
			color = Color(1.0, 0.4, 0.4)
		_:
			color = Color(0.55, 0.7, 1.0)
	var pname: String = profiles.active if profiles else ""
	_status_btn.text = dot + " Next Edit: " + (pname.left(22) + "..." if pname.length() > 25 else pname)
	_status_btn.add_theme_color_override("font_color", color)
	_status_btn.add_theme_color_override("font_hover_color", color.lightened(0.2))
	var tip := "Next Edit (%s) — click for profiles and options\nProfile: %s\nModel: %s\nServer: %s" % [
		s, profiles.active if profiles else "", settings.get_value("server/model"), settings.get_value("server/url")]
	if not _last_stats.is_empty():
		tip += "\nLast request: " + _last_stats
	if _spend.requests > 0:
		tip += "\nClaude this session: %d requests, %d input (+%d cached) + %d output tokens%s" % [
			_spend.requests, _spend.input + _spend.cache_write, _spend.cache_read, _spend.output,
			", about $%.4f" % _spend.dollars if _spend.dollars > 0 else ""]
	if _hidden_count > 0:
		tip += "\nHid %d edit(s) that used functions, members or nodes that don't exist.\nLast: %s" % [_hidden_count, _hidden_last]
	if not _status_detail.is_empty():
		tip += "\n" + _status_detail
	_status_btn.tooltip_text = tip


func _check_server() -> void:
	_probe.cancel_request()
	var url: String = str(settings.get_value("server/url")).strip_edges().trim_suffix("/")
	var model: String = settings.get_value("server/model")
	if int(settings.get_value("server/backend")) == Client.Backend.ANTHROPIC:
		var auth: String = client.anthropic_auth_header()
		if auth.is_empty():
			_set_status("error", "No Claude API credentials. Either:\n- Editor Settings > Next Edit > Server > Anthropic Api Key\n- the ANTHROPIC_API_KEY environment variable\n- run: ant auth login")
			return
		_probe.request(url + "/v1/models/" + model, [auth, "anthropic-version: " + Client.ANTHROPIC_VERSION])
	elif int(settings.get_value("server/backend")) == Client.Backend.OLLAMA:
		# Loading the model with an empty prompt also warms it up for the first suggestion.
		# Same num_ctx as real requests, or Ollama reloads the model on every switch.
		var body := JSON.stringify({model = model, prompt = "", keep_alive = settings.get_value("server/keep_alive"),
			options = {num_ctx = settings.get_value("server/context_tokens")}})
		_probe.request(url + "/api/generate", ["Content-Type: application/json"], HTTPClient.METHOD_POST, body)
	else:
		var headers := PackedStringArray()
		var key: String = settings.get_value("server/api_key")
		if not key.is_empty():
			headers.append("Authorization: Bearer " + key)
		_probe.request(url + ("/models" if url.ends_with("/v1") else "/v1/models"), headers)


func _on_probe_done(result: int, code: int, _headers: PackedStringArray, body: PackedByteArray) -> void:
	var model: String = settings.get_value("server/model")
	if result != HTTPRequest.RESULT_SUCCESS:
		_set_status("error", "Cannot reach %s. Is the server running? (ollama serve)" % settings.get_value("server/url"))
		return
	if int(settings.get_value("server/backend")) == Client.Backend.ANTHROPIC and code in [401, 403]:
		_set_status("error", "The Claude API rejected the credentials (HTTP %d)." % code)
		return
	if code == 404 and int(settings.get_value("server/backend")) == Client.Backend.ANTHROPIC:
		_set_status("error", "Claude model not found: %s" % model)
		return
	if code == 404 and int(settings.get_value("server/backend")) == Client.Backend.OLLAMA:
		_set_status("error", "Model not found. Run: ollama pull %s" % model)
		return
	if code >= 400:
		_set_status("error", "Server answered HTTP %d: %s" % [code, body.get_string_from_utf8().left(200)])
		return
	if _status == "error":
		_set_status("idle")


func _set_dock(on: bool) -> void:
	if on and _dock == null:
		_dock = EditorDock.new()
		_dock.name = "NextEditLog"
		_dock.set_title("Next Edit")
		_dock.set_default_slot(EditorDock.DOCK_SLOT_BOTTOM)
		_log = TextEdit.new()
		_log.editable = false
		_log.custom_minimum_size = Vector2(0, 160)
		_log.add_theme_font_override("font", EditorInterface.get_editor_theme().get_font("source", "EditorFonts"))
		_dock.add_child(_log)
		add_dock(_dock)
	elif not on and _dock != null:
		remove_dock(_dock)
		_dock.queue_free()
		_dock = null
		_log = null


func _log_line(s: String) -> void:
	if _log:
		_log.text = s + "\n" + _log.text.left(20000)


func _log_request(req: Dictionary, output: String, info: Dictionary) -> void:
	if _log == null:
		return
	var head := "=== %s  %s  window %d-%d  %s\n" % [
		Time.get_time_string_from_system(), Context.rel_path(req.path), req.start + 1,
		req.start + req.window.size(), "cached" if info.get("cached", false) else _last_stats]
	var entry: String = head + "--- output ---\n" + output + "\n--- prompt ---\n" + req.prompt + "\n"
	_log.text = entry + "\n" + _log.text.left(20000)
	# Also keep the last request on disk, for comparing prompts outside the editor.
	var f := FileAccess.open("user://next_edit_last_request.txt", FileAccess.WRITE)
	if f:
		f.store_string(entry)
