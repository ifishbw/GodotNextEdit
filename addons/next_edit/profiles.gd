@tool
extends RefCounted
## Model profiles: named sets of the server, prompt and check settings, so you can
## switch between, say, the local Sweep model and Claude Haiku from the status menu.
## The active profile follows every change you make in Editor Settings. Profiles are
## saved for all projects in the editor's config folder (next_edit_profiles.json).
## API keys are never stored in profiles.

const Settings = preload("settings.gd")

const SCOPED := ["server/", "prompt/", "checks/", "general/debounce_ms"]
const EXCLUDED := ["server/api_key", "server/anthropic_api_key"]
const LOCAL := "Sweep 1.5B (local)"
const HAIKU := "Claude Haiku 5.5"
const SWEEP2 := "Sweep 2 7B (local)"
const ZETA := "Zeta 2.1 (local)"
## Bump when BUILTIN gains profiles, so existing profile files get the new ones.
const BUILTIN_VERSION := 2
## Built-in profiles, as changes from the defaults in settings.gd.
const BUILTIN := {
	LOCAL: {},
	HAIKU: {
		"server/backend": 2,
		"server/url": "https://api.anthropic.com",
		"server/model": "claude-haiku-5-5",
		"server/timeout_ms": 20000,
		"server/max_output_tokens": 1024,
		"server/context_tokens": 24000,
		"server/claude_thinking": 0,
		"prompt/api_max_chars": 8000,
		"prompt/max_related_files": 10,
		"prompt/related_file_max_chars": 6000,
		"checks/hide_unknown_calls": true,
		"general/debounce_ms": 250,
	},
	# Q4_K_M: about 5 GB of VRAM with a 6k context.
	SWEEP2: {
		"server/model": "hf.co/henrik3/sweep-next-edit-v2-7B-GGUF:Q4_K_M",
		"server/context_tokens": 6144,
		"server/timeout_ms": 30000,
		"prompt/format": 1,
	},
	# imatrix Q3_K_M: about 4.8 GB of VRAM. Zeta was trained on prompts of up to 4096 tokens.
	ZETA: {
		"server/model": "hf.co/mradermacher/zeta-2.1-i1-GGUF:Q3_K_M",
		"server/timeout_ms": 30000,
		"server/context_tokens": 4864,
		"server/max_output_tokens": 768,
		"prompt/format": 2,
	},
}

var settings
var data := {}  # name -> {setting key: value}
var active := ""
var _path := ""


func _init(p_settings, path := "") -> void:
	settings = p_settings
	_path = path if path != "" else EditorInterface.get_editor_paths().get_config_dir().path_join("next_edit_profiles.json")
	if FileAccess.file_exists(_path):
		var parsed = JSON.parse_string(FileAccess.get_file_as_string(_path))
		if parsed is Dictionary and parsed.get("profiles") is Dictionary:
			for name in parsed.profiles:
				data[name] = _typed(parsed.profiles[name])  # JSON numbers come back as floats
			active = str(parsed.get("active", ""))
			if int(parsed.get("builtin_version", 1)) < BUILTIN_VERSION and not data.is_empty():
				for name in BUILTIN:
					if not data.has(name):
						var values := defaults()
						values.merge(BUILTIN[name], true)
						data[name] = values
				_write()
	if data.is_empty():
		for name in BUILTIN:
			var values := defaults()
			values.merge(BUILTIN[name], true)
			data[name] = values
		# Keep what the settings are now as the profile they belong to.
		active = HAIKU if int(settings.get_value("server/backend")) == 2 else LOCAL
		data[active] = capture()
		_write()
	if not data.has(active):
		active = data.keys()[0]


static func scoped_keys() -> PackedStringArray:
	var out := PackedStringArray()
	for d in Settings.DEFS:
		var k: String = d[0]
		if EXCLUDED.has(k):
			continue
		for s in SCOPED:
			if k.begins_with(s):
				out.append(k)
				break
	return out


static func defaults() -> Dictionary:
	var out := {}
	var keys := scoped_keys()
	for d in Settings.DEFS:
		if keys.has(d[0]):
			out[d[0]] = d[1]
	return out


## `values` with each setting converted to its type in settings.gd.
static func _typed(values: Dictionary) -> Dictionary:
	var out := {}
	for d in Settings.DEFS:
		if values.has(d[0]):
			out[d[0]] = type_convert(values[d[0]], d[2])
	return out


func names() -> Array:
	return data.keys()


## The current settings, as a profile.
func capture() -> Dictionary:
	var out := {}
	for k in scoped_keys():
		out[k] = settings.get_value(k)
	return out


## Stores the current settings in the active profile. Returns true if they changed.
func save_active() -> bool:
	var now := capture()
	if data.get(active, {}) == now:
		return false
	data[active] = now
	_write()
	return true


## Applies a profile's settings.
func switch_to(name: String) -> void:
	if not data.has(name):
		return
	active = name
	var values := defaults()
	values.merge(data[name], true)
	for k in values:
		if settings.get_value(k) != values[k]:
			settings.set_value(k, values[k])
	_write()


## A new profile with the current settings; it becomes the active one.
func create(name: String) -> void:
	name = name.strip_edges()
	if name.is_empty():
		return
	data[name] = capture()
	active = name
	_write()


func remove(name: String) -> void:
	if data.size() <= 1 or not data.has(name):
		return
	data.erase(name)
	if active == name:
		switch_to(data.keys()[0])
	_write()


func _write() -> void:
	var f := FileAccess.open(_path, FileAccess.WRITE)
	if f:
		f.store_string(JSON.stringify({active = active, builtin_version = BUILTIN_VERSION, profiles = data}, "\t"))
