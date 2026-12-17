@tool
extends RefCounted
## What members GDScript types have, for two jobs:
##   1. api_block(): signature stubs of the classes a script uses, so the model sees
##      the real method names and arguments instead of guessing them.
##   2. check(): finds calls and member accesses in suggested lines that don't exist
##      (`health.take_damage()` when HealthComponent only has damage(), `$Player`
##      when the scene has no such node), so those edits are never shown.
## User scripts are parsed from their text (unsaved editor buffers count); engine
## classes come from ClassDB. Anything it can't resolve is treated as valid.

const GDSCRIPT_FUNCS := ["Color8", "assert", "char", "convert", "dict_to_inst", "get_stack",
	"inst_to_dict", "is_instance_of", "len", "load", "preload", "print_debug", "print_stack",
	"range", "type_exists", "ord"]
const UTILITY_FUNCS := "sin cos tan sinh cosh tanh asin acos atan atan2 asinh acosh atanh sqrt fmod fposmod posmod floor floorf floori ceil ceilf ceili round roundf roundi abs absf absi sign signf signi snapped snappedf snappedi pow log exp is_nan is_inf is_equal_approx is_zero_approx is_finite ease step_decimals lerp lerpf cubic_interpolate cubic_interpolate_angle cubic_interpolate_in_time cubic_interpolate_angle_in_time bezier_interpolate bezier_derivative angle_difference lerp_angle inverse_lerp remap smoothstep move_toward rotate_toward deg_to_rad rad_to_deg linear_to_db db_to_linear wrap wrapi wrapf max maxi maxf min mini minf clamp clampi clampf nearest_po2 pingpong randomize randi randf randi_range randf_range randfn seed rand_from_seed weakref typeof type_convert str error_string type_string print print_rich printerr printt prints printraw print_verbose push_error push_warning var_to_str str_to_var var_to_bytes bytes_to_var var_to_bytes_with_objects bytes_to_var_with_objects hash instance_from_id is_instance_id_valid is_instance_valid rid_allocate_id rid_from_int64 is_same"
const KEYWORDS := ["if", "elif", "else", "for", "while", "match", "when", "return", "and", "or",
	"not", "in", "is", "as", "await", "super", "self", "func", "var", "const", "signal", "static",
	"class", "class_name", "extends", "enum", "pass", "break", "continue", "breakpoint", "true",
	"false", "null", "void", "yield"]
const BUILTIN_TYPES := ["Variant", "bool", "int", "float", "String", "Vector2", "Vector2i", "Rect2",
	"Rect2i", "Vector3", "Vector3i", "Transform2D", "Vector4", "Vector4i", "Plane", "Quaternion",
	"AABB", "Basis", "Transform3D", "Projection", "Color", "StringName", "NodePath", "RID",
	"Callable", "Signal", "Dictionary", "Array", "PackedByteArray", "PackedInt32Array",
	"PackedInt64Array", "PackedFloat32Array", "PackedFloat64Array", "PackedStringArray",
	"PackedVector2Array", "PackedVector3Array", "PackedColorArray", "PackedVector4Array"]
## Engine classes too general to list in stubs; a class's stub stops before these.
const GENERIC_BASES := ["Object", "RefCounted", "Resource", "Node", "CanvasItem", "Node2D", "Node3D",
	"Control", "CollisionObject2D", "CollisionObject3D"]
const Diff = preload("diff.gd")
const DECL_WORDS := ["func", "signal", "var", "const", "class", "class_name", "enum", "extends"]

var _utility := {}
var _builtin := {}
var _keywords := {}
var _classes := {}    # class_name -> script path
var _autoloads := {}  # autoload name -> script path
var _singletons := {}
var _scripts := {}    # path -> {hash, info}
var _engine := {}     # engine class -> member cache
var _scene_scripts := {}  # script path -> [scene paths]; empty until scanned
var _scanned := false
var _open_texts := {}
var _scene_cache := {}  # script path -> scene_nodes() result, cleared by refresh()
var _stub_cache := {}   # engine class -> stub text

var _func_re := RegEx.create_from_string("^(static\\s+)?func\\s+(\\w+)\\s*\\((.*)\\)\\s*(?:->\\s*([\\w\\.\\[\\]]+))?")
var _var_re := RegEx.create_from_string("^(?:@\\w+(?:\\([^)]*\\))?\\s*)*(?:static\\s+)?var\\s+(\\w+)\\s*(?::\\s*([\\w\\.\\[\\]]+))?\\s*(:?=)?\\s*(.*)$")
var _const_re := RegEx.create_from_string("^(?:static\\s+)?const\\s+(\\w+)\\s*(?::\\s*([\\w\\.]+))?\\s*:?=\\s*(.*)$")
var _signal_re := RegEx.create_from_string("^signal\\s+(\\w+)\\s*(\\(.*\\))?")
var _enum_re := RegEx.create_from_string("^enum\\s+(\\w+)")
var _inner_re := RegEx.create_from_string("^class\\s+(\\w+)")
var _extends_re := RegEx.create_from_string("(?:^|\\s)extends\\s+(\"[^\"]+\"|'[^']+'|[\\w\\.]+)")
var _cname_re := RegEx.create_from_string("^class_name\\s+(\\w+)")
var _new_re := RegEx.create_from_string("^([A-Za-z_]\\w*)\\.new\\(")
var _as_re := RegEx.create_from_string("\\bas\\s+([A-Za-z_]\\w*)\\s*$")
var _node_re := RegEx.create_from_string("^(?:\\$(\"[^\"]+\"|'[^']+'|[\\w/]+)|%(\\w+)|get_node(?:_or_null)?\\(\\s*[\"']([^\"']+)[\"']\\s*\\))\\s*$")
var _is_re := RegEx.create_from_string("^\\s*(?:if|elif|while)\\s+(?:not\\s+)?\\(?\\s*(\\w+)\\s+is\\s+([A-Za-z_]\\w*)")
var _for_re := RegEx.create_from_string("^for\\s+(\\w+)\\s*(?::\\s*([\\w\\.]+))?\\s+in\\b")


func _init() -> void:
	for f in UTILITY_FUNCS.split(" "):
		_utility[f] = true
	for f in GDSCRIPT_FUNCS:
		_utility[f] = true
	for t in BUILTIN_TYPES:
		_builtin[t] = true
	for k in KEYWORDS:
		_keywords[k] = true
	for s in Engine.get_singleton_list():
		_singletons[s] = true


## Call before each prompt or check: picks up new class_names, autoloads and buffers.
func refresh(open_texts: Dictionary) -> void:
	_open_texts = open_texts
	_scene_cache.clear()
	_classes.clear()
	for c in ProjectSettings.get_global_class_list():
		_classes[c["class"]] = c["path"]
	_autoloads.clear()
	for prop in ProjectSettings.get_property_list():
		var name: String = prop.name
		if name.begins_with("autoload/"):
			var v := str(ProjectSettings.get_setting(name)).trim_prefix("*")
			if v.ends_with(".gd"):
				_autoloads[name.trim_prefix("autoload/")] = v


## Forget which scenes use which scripts (call when the file system changes).
func invalidate_scenes() -> void:
	_scanned = false
	_scene_scripts.clear()


# --- user scripts --------------------------------------------------------------------

func _text_of(path: String) -> String:
	if _open_texts.has(path):
		return _open_texts[path]
	if FileAccess.file_exists(path):
		return FileAccess.get_file_as_string(path)
	return ""


## Parsed top-level declarations of a script, or {} when it can't be read.
func script_info(path: String, text = null) -> Dictionary:
	if text == null:
		text = _text_of(path)
	if text.is_empty():
		return {}
	var h: int = text.hash()
	var c = _scripts.get(path)
	if c != null and c.hash == h:
		return c.info
	var info := parse(text)
	info.path = path
	_scripts[path] = {hash = h, info = info}
	return info


## Top-level declarations of GDScript source.
## members: name -> type string ("" when unknown); stub: signature-only source.
func parse(text: String) -> Dictionary:
	var info := {base = "", cname = "", members = {}, funcs = {}, stub = PackedStringArray()}
	var lines := text.split("\n")
	var i := 0
	while i < lines.size():
		var line := lines[i].strip_edges(false, true)
		i += 1
		if line.is_empty() or line[0] == "\t" or line[0] == " " or line[0] == "#":
			continue
		# Join a declaration whose parentheses continue on the next lines.
		var decl := line.begins_with("func") or line.begins_with("static func") or line.begins_with("signal")
		while decl and line.count("(") > line.count(")") and i < lines.size():
			line += " " + lines[i].strip_edges()
			i += 1
		var m := _cname_re.search(line)
		if m:
			info.cname = m.get_string(1)
		m = _extends_re.search(line)
		if m and (line.begins_with("extends") or line.begins_with("class_name")):
			info.base = m.get_string(1).trim_prefix("\"").trim_suffix("\"").trim_prefix("'").trim_suffix("'")
			info.stub.append(line.trim_suffix(":"))
			continue
		if info.cname != "" and line.begins_with("class_name"):
			info.stub.append(line)
			continue
		m = _func_re.search(line)
		if m:
			var name := m.get_string(2)
			info.members[name] = m.get_string(4)
			info.funcs[name] = true
			var sig := "%sfunc %s(%s)" % [m.get_string(1), name, m.get_string(3).strip_edges()]
			if m.get_string(4) != "":
				sig += " -> " + m.get_string(4)
			if not name.begins_with("_") or name.begins_with("_on_"):
				info.stub.append(sig)
			continue
		m = _var_re.search(line)
		if m:
			var t := m.get_string(2)
			if t == "":
				t = infer(m.get_string(4))
			info.members[m.get_string(1)] = t
			var v := "var " + m.get_string(1)
			if t != "" and not t.begins_with("$") and not t.begins_with("%"):
				v += ": " + t
			info.stub.append(v)
			continue
		m = _const_re.search(line)
		if m:
			info.members[m.get_string(1)] = m.get_string(2)
			info.stub.append(line)
			continue
		m = _signal_re.search(line)
		if m:
			info.members[m.get_string(1)] = ""
			info.stub.append(line)
			continue
		m = _enum_re.search(line)
		if m:
			info.members[m.get_string(1)] = ""
			info.stub.append(line if line.contains("}") else line + " ... }")
			continue
		m = _inner_re.search(line)
		if m:
			info.members[m.get_string(1)] = ""
			info.stub.append(line.trim_suffix(":"))
	return info


## A type string for an initializer expression: "Timer" for `Timer.new()`, "$Path"
## for `$Path`, "%Name" for `%Name`, a builtin for literals; "" when unknown.
func infer(init: String) -> String:
	init = init.strip_edges()
	var c := init.find("#")
	if c >= 0 and not init.contains("\""):
		init = init.substr(0, c).strip_edges()
	if init.is_empty():
		return ""
	var m := _new_re.search(init)
	if m:
		return m.get_string(1)
	m = _as_re.search(init)
	if m:
		return m.get_string(1)
	m = _node_re.search(init)
	if m:
		if m.get_string(2) != "":
			return "%" + m.get_string(2)
		var p := m.get_string(1) if m.get_string(1) != "" else m.get_string(3)
		return "$" + p.trim_prefix("\"").trim_suffix("\"").trim_prefix("'").trim_suffix("'")
	var paren := init.find("(")
	if paren > 0 and _builtin.has(init.substr(0, paren)):
		return init.substr(0, paren)
	if init.is_valid_int():
		return "int"
	if init.is_valid_float():
		return "float"
	if init[0] == "\"" or init[0] == "'":
		return "String"
	if init == "true" or init == "false":
		return "bool"
	if init[0] == "[":
		return "Array"
	if init[0] == "{":
		return "Dictionary"
	return ""


# --- types -----------------------------------------------------------------------------
# A type is {script = path} or {engine = class}; `exact` marks types we know for sure
# (declared, or read from the scene) as opposed to an engine return type that may be
# a subclass at run time; `static` marks a class name used as a value.

## Resolves a type string written in the script at `owner`.
func resolve(t: String, owner: String) -> Dictionary:
	if t.is_empty() or _builtin.has(t):
		return {}
	if t.begins_with("$") or t.begins_with("%"):
		return node_type(owner, t)
	if t.begins_with("res://"):
		return {script = t, exact = true}
	if _classes.has(t):
		return {script = _classes[t], exact = true}
	if ClassDB.class_exists(t):
		return {engine = t, exact = true}
	return {}


## The type a script extends.
func base_of(info: Dictionary) -> Dictionary:
	var e: String = info.get("base", "")
	if e.is_empty():
		return {engine = "RefCounted", exact = true}
	if e.begins_with("res://") or e.ends_with(".gd"):
		return {script = e if e.begins_with("res://") else info.path.get_base_dir().path_join(e), exact = true}
	return resolve(e, info.get("path", ""))


## The engine class at the bottom of a type, or "".
func engine_base(t: Dictionary, depth := 0) -> String:
	if t.has("engine"):
		return t.engine
	if t.has("script") and depth < 16:
		var info := script_info(t.script)
		if not info.is_empty():
			return engine_base(base_of(info), depth + 1)
	return ""


## true / false, or null when it can't tell.
func has_member(t: Dictionary, name: String, depth := 0):
	if t.has("script"):
		var info := script_info(t.script)
		if info.is_empty() or depth > 16:
			return null
		if info.members.has(name) or (name == "new" and t.get("is_static", false)):
			return true
		var b := base_of(info)
		if b.is_empty():
			return null
		b.is_static = t.get("is_static", false)
		return has_member(b, name, depth + 1)
	if t.has("engine"):
		var c: String = t.engine
		if not ClassDB.class_exists(c):
			return null
		if name == "new" and t.get("is_static", false):
			return true
		return ClassDB.class_has_method(c, name) or ClassDB.class_has_signal(c, name) \
			or _engine_members(c).props.has(name) or ClassDB.class_has_integer_constant(c, name) \
			or ClassDB.class_has_enum(c, name)
	return null


## The type of `t.name` (or of the value `t.name()` returns), or {}.
func member_type(t: Dictionary, name: String, depth := 0) -> Dictionary:
	if t.has("script"):
		var info := script_info(t.script)
		if info.is_empty() or depth > 16:
			return {}
		if info.members.has(name):
			return resolve(info.members[name], t.script)
		return member_type(base_of(info), name, depth + 1)
	if t.has("engine"):
		var cls: String = _engine_members(t.engine).types.get(name, "")
		if cls.is_empty():
			return {}
		# The engine only promises the declared class; it may be a subclass.
		return {engine = cls, exact = ClassDB.get_inheriters_from_class(cls).is_empty()}
	return {}


func _engine_members(c: String) -> Dictionary:
	if _engine.has(c):
		return _engine[c]
	var props := {}
	var types := {}
	for p in ClassDB.class_get_property_list(c):
		if p.usage & (PROPERTY_USAGE_CATEGORY | PROPERTY_USAGE_GROUP | PROPERTY_USAGE_SUBGROUP):
			continue
		props[p.name] = true
		if p.type == TYPE_OBJECT:
			var pc: String = p.class_name if str(p.class_name) != "" else p.hint_string
			if ClassDB.class_exists(pc):
				types[p.name] = pc
	for m in ClassDB.class_get_method_list(c):
		var r: Dictionary = m["return"]
		if r.type == TYPE_OBJECT and ClassDB.class_exists(r.class_name):
			types[m.name] = str(r.class_name)
	var e := {props = props, types = types}
	_engine[c] = e
	return e


# --- scenes ----------------------------------------------------------------------------

## Nodes of the scenes that use `script_path`, as {path relative to the scripted
## node: {type, script}}, plus `partial` when instanced scenes hide some nodes.
## Prefers the scene open in the editor, so unsaved changes count. [] when unknown.
func scene_nodes(script_path: String) -> Array:
	if _scene_cache.has(script_path):
		return _scene_cache[script_path]
	var out := []
	_scene_cache[script_path] = out
	var live := _live_scene_nodes(script_path)
	if not live.is_empty():
		out.append(live)
	for scene in _scenes_using(script_path):
		if not live.is_empty() and scene == live.scene:
			continue
		var s := _packed_scene_nodes(scene, script_path)
		if not s.is_empty():
			out.append(s)
	return out


func _live_scene_nodes(script_path: String) -> Dictionary:
	if not Engine.is_editor_hint():
		return {}
	var root := EditorInterface.get_edited_scene_root()
	if root == null:
		return {}
	var owner := _find_scripted(root, script_path)
	if owner == null:
		return {}
	var nodes := {}
	_walk_live(owner, owner, nodes)
	return {scene = root.scene_file_path, nodes = nodes, partial = false, root_name = root.name}


func _find_scripted(n: Node, script_path: String) -> Node:
	var s = n.get_script()
	if s is Script and s.resource_path == script_path:
		return n
	for c in n.get_children():
		var f := _find_scripted(c, script_path)
		if f:
			return f
	return null


func _walk_live(n: Node, owner: Node, nodes: Dictionary) -> void:
	if nodes.size() > 500:
		return
	var s = n.get_script()
	nodes[str(owner.get_path_to(n))] = {type = n.get_class(), script = s.resource_path if s is Script else ""}
	for c in n.get_children():
		if not c.name.begins_with("@"):
			_walk_live(c, owner, nodes)


func _scenes_using(script_path: String) -> Array:
	if not _scanned:
		_scanned = true
		_scene_scripts.clear()
		_scan_dir("res://", 0)
	return _scene_scripts.get(script_path, [])


func _scan_dir(dir: String, depth: int) -> void:
	if depth > 12:
		return
	var d := DirAccess.open(dir)
	if d == null:
		return
	for f in d.get_files():
		if f.ends_with(".tscn"):
			var path := dir.path_join(f)
			var text := FileAccess.get_file_as_string(path)
			for line in text.split("\n"):
				if line.begins_with("[ext_resource") and line.contains("type=\"Script\""):
					var a := line.find("path=\"")
					if a >= 0:
						var p := line.substr(a + 6, line.find("\"", a + 6) - a - 6)
						if not _scene_scripts.has(p):
							_scene_scripts[p] = []
						_scene_scripts[p].append(path)
	for sub in d.get_directories():
		if not sub.begins_with(".") and sub != "addons":
			_scan_dir(dir.path_join(sub), depth + 1)


func _packed_scene_nodes(scene: String, script_path: String) -> Dictionary:
	var ps = ResourceLoader.load(scene, "PackedScene")
	if not ps is PackedScene:
		return {}
	var st: SceneState = ps.get_state()
	var all := {}
	var owner_path := ""
	var partial := false
	for i in st.get_node_count():
		var p := str(st.get_node_path(i)).trim_prefix("./")
		var type := str(st.get_node_type(i))
		var script := ""
		for j in st.get_node_property_count(i):
			if st.get_node_property_name(i, j) == &"script":
				var v = st.get_node_property_value(i, j)
				if v is Script:
					script = v.resource_path
		var inst = st.get_node_instance(i)
		if inst is PackedScene:
			partial = true
			var ist: SceneState = inst.get_state()
			if type.is_empty() and ist.get_node_count() > 0:
				type = str(ist.get_node_type(0))
			if script.is_empty() and ist.get_node_count() > 0:
				for j in ist.get_node_property_count(0):
					if ist.get_node_property_name(0, j) == &"script":
						var v = ist.get_node_property_value(0, j)
						if v is Script:
							script = v.resource_path
		if type.is_empty():
			partial = true
			continue
		all[p] = {type = type, script = script, instance = inst is PackedScene}
		if script == script_path and owner_path.is_empty():
			owner_path = p
	if owner_path.is_empty():
		return {}
	var nodes := {}
	for p in all:
		var rel := ""
		if owner_path == ".":
			rel = p
		elif p == owner_path:
			rel = "."
		elif p.begins_with(owner_path + "/"):
			rel = p.substr(owner_path.length() + 1)
		else:
			continue
		nodes[rel] = all[p]
	return {scene = scene, nodes = nodes, partial = partial, root_name = scene.get_file().get_basename()}


## The type of the node `$Path` / `%Name` (as written in `script_path`), or {} if
## unknown. {missing = true} when every scene using the script lacks it.
func node_type(script_path: String, ref: String) -> Dictionary:
	var scenes := scene_nodes(script_path)
	if scenes.is_empty():
		return {}
	var unique := ref.begins_with("%")
	var path := ref.substr(1)
	if path.begins_with("../") or path.begins_with("/"):
		return {}
	var maybe := false
	for s in scenes:
		var found = null
		if unique:
			for p in s.nodes:
				if p.get_file() == path:
					found = s.nodes[p]
		else:
			found = s.nodes.get(path)
		if found != null:
			if found.script != "":
				return {script = found.script, exact = true}
			return {engine = found.type, exact = true}
		# Under an instanced child it may still exist: instances hide their own nodes.
		if unique and s.partial:
			maybe = true
		var parts := path.split("/")
		for k in range(1, parts.size()):
			var head := "/".join(parts.slice(0, k))
			if s.nodes.has(head) and s.nodes[head].get("instance", false):
				maybe = true
	return {} if maybe else {missing = true, scene = scenes[0].scene}


## The scene tree of the scene using `script_path`, for the prompt. "" when none.
func scene_tree_text(script_path: String) -> String:
	var scenes := scene_nodes(script_path)
	if scenes.is_empty():
		return ""
	var s: Dictionary = scenes[0]
	var paths: Array = s.nodes.keys()
	paths.sort()
	var out := PackedStringArray()
	for p: String in paths:
		var n: Dictionary = s.nodes[p]
		var depth: int = 0 if p == "." else p.count("/") + 1
		var line: String = "  ".repeat(depth) + (s.root_name if p == "." else p.get_file()) + " (" + n.type + ")"
		if n.script != "":
			line += " script=" + n.script.trim_prefix("res://")
		if p == ".":
			line += "  # this script"
		out.append(line)
		if out.size() >= 200:
			break
	return "\n".join(out)


# --- prompt stubs ----------------------------------------------------------------------

## Signature stubs of the classes the script at `path` uses, most relevant last.
## Scripts in `skip` (already in the prompt in full) get no stub.
func api_blocks(path: String, text: String, caret_line: int, skip: Dictionary, max_chars: int) -> Array:
	var info := script_info(path, text)
	if info.is_empty():
		return []
	# Types in order of relevance: the base class, then by distance from the caret.
	var wanted := []
	var base := base_of(info)
	if not base.is_empty():
		wanted.append(base)
	var refs := []  # [distance, type string]
	var lines := text.split("\n")
	var ident := RegEx.create_from_string("\\$[\\w/]+|%\\w+|\\b[A-Z][A-Za-z0-9_]*\\b|:\\s*([A-Z][A-Za-z0-9_]*)")
	for i in lines.size():
		var l := lines[i]
		if l.strip_edges().begins_with("#"):
			continue
		for m in ident.search_all(l):
			var s := m.get_string(1) if m.get_string(1) != "" else m.get_string(0)
			refs.append([absi(i - caret_line), s])
	for name in info.members:
		var t: String = info.members[name]
		if t != "":
			refs.append([1 << 20, t])
	var best := {}
	for r in refs:
		if not best.has(r[1]) or r[0] < best[r[1]]:
			best[r[1]] = r[0]
	refs.clear()
	for k in best:
		refs.append([best[k], k])
	refs.sort_custom(func(a, b): return a[0] < b[0])
	for r in refs:
		var t := resolve(r[1], path)
		if not t.is_empty() and not t.has("missing"):
			wanted.append(t)
	var blocks := []
	var seen := {}
	var used := 0
	for t in wanted:
		var key := str(t.get("script", t.get("engine", "")))
		if seen.has(key) or key == path:
			continue
		seen[key] = true
		var block := ""
		if t.has("script"):
			if skip.has(t.script):
				continue
			var si := script_info(t.script)
			if si.is_empty():
				continue
			block = "\n".join(si.stub) + "\n"
			key = t.script.trim_prefix("res://")
			# Its engine base is worth a stub too.
			var eb := engine_base(t)
			if eb != "" and not seen.has(eb):
				wanted.append({engine = eb})
		else:
			block = engine_stub(t.engine)
			key = "godot/" + t.engine + ".gd"
		if block.strip_edges().is_empty():
			continue
		if used + block.length() > max_chars:
			continue
		used += block.length()
		blocks.append([key, block])
		if blocks.size() >= 24:
			break
	blocks.reverse()
	return blocks


## Members an engine class adds on top of the generic bases (Node, Node2D, ...).
func engine_stub(c: String) -> String:
	if _stub_cache.has(c):
		return _stub_cache[c]
	var out := PackedStringArray()
	var cls := c
	var guard := 0
	while cls != "" and not GENERIC_BASES.has(cls) and guard < 6:
		guard += 1
		var parent := str(ClassDB.get_parent_class(cls))
		out.append("# Godot built-in class %s, extends %s" % [cls, parent])
		var accessors := {}
		for p in ClassDB.class_get_property_list(cls, true):
			if p.usage & (PROPERTY_USAGE_CATEGORY | PROPERTY_USAGE_GROUP | PROPERTY_USAGE_SUBGROUP):
				continue
			out.append("var %s: %s" % [p.name, _type_name(p)])
			accessors[str(ClassDB.class_get_property_getter(cls, p.name))] = true
			accessors[str(ClassDB.class_get_property_setter(cls, p.name))] = true
		for s in ClassDB.class_get_signal_list(cls, true):
			out.append("signal %s(%s)" % [s.name, _args(s)])
		for m in ClassDB.class_get_method_list(cls, true):
			if m.name.begins_with("_") or accessors.has(m.name):
				continue
			var r: Dictionary = m["return"]
			var ret := "void"
			if r.type != TYPE_NIL or r.usage & PROPERTY_USAGE_NIL_IS_VARIANT:
				ret = _type_name(r)
			var pre := "static " if m.flags & METHOD_FLAG_STATIC else ""
			out.append("%sfunc %s(%s) -> %s" % [pre, m.name, _args(m), ret])
		cls = parent
	var text := "\n".join(out) + "\n"
	_stub_cache[c] = text
	return text


func _type_name(p: Dictionary) -> String:
	if p.type == TYPE_OBJECT:
		return str(p.class_name) if str(p.class_name) != "" else (p.hint_string if p.hint_string != "" else "Object")
	if p.type == TYPE_NIL:
		return "Variant"
	if p.type == TYPE_INT and str(p.class_name) != "":
		return str(p.class_name)
	return type_string(p.type)


func _args(m: Dictionary) -> String:
	var parts := PackedStringArray()
	var args: Array = m.args
	var defs: Array = m.get("default_args", [])
	for i in args.size():
		var s := "%s: %s" % [args[i].name, _type_name(args[i])]
		var d := i - (args.size() - defs.size())
		if d >= 0:
			s += " = " + var_to_str(defs[d])
		parts.append(s)
	if m.get("flags", 0) & METHOD_FLAG_VARARG:
		parts.append("...")
	return ", ".join(parts)


# --- checking suggestions -----------------------------------------------------------

## `target` (the model's rewrite of lines[start, start + window.size())) without the
## hunks that have problems. Returns {target, problems, dropped (hunk count)}.
func filter_target(path: String, lines: PackedStringArray, start: int, window: PackedStringArray,
		target: PackedStringArray) -> Dictionary:
	var hunks := Diff.diff_lines(window, target)
	var new_lines := lines.slice(0, start)
	new_lines.append_array(target)
	new_lines.append_array(lines.slice(start + window.size()))
	var changed := []
	var owner := []
	var delta := 0
	for k in hunks.size():
		var h: Dictionary = hunks[k]
		var ns: int = start + h.old_start + delta
		for j in h.new_lines.size():
			changed.append(ns + j)
			owner.append(k)
		delta += h.new_lines.size() - h.old_count
	var problems := check(path, "\n".join(lines), new_lines, changed)
	if problems.is_empty():
		return {target = target, problems = problems, dropped = 0}
	var bad := {}
	for p in problems:
		bad[owner[changed.find(p.line)]] = true
	var kept := []
	for k in hunks.size():
		if not bad.has(k):
			kept.append(hunks[k])
	return {target = Diff.apply_hunks(window, kept), problems = problems, dropped = bad.size()}


## Problems in lines `changed` (indexes into `new_lines`, the file with the suggestion
## applied). Code that already appears in `old_text` is never reported.
## Returns [{line, message}].
func check(path: String, old_text: String, new_lines: PackedStringArray, changed: Array) -> Array:
	var new_text := "\n".join(new_lines)
	var saved_texts := _open_texts
	_open_texts = saved_texts.duplicate()
	_open_texts[path] = new_text
	var self_info := script_info(path, new_text)
	var problems := []
	for li in changed:
		if li < 0 or li >= new_lines.size():
			continue
		var line: String = new_lines[li]
		var stripped := line.strip_edges()
		if stripped.is_empty() or stripped.begins_with("#") or old_text.contains(line):
			continue
		var locals = _locals(new_lines, li)
		if locals == null:
			continue  # inside an inner class: `self` is not this script
		for p in _check_line(path, self_info, locals, line, old_text):
			problems.append({line = li, message = p})
	_open_texts = saved_texts
	return problems


## Locals in scope at line `li`: parameters of the enclosing function, `var`s above
## it, loop variables, and `if x is T` narrowing. name -> type string ("" unknown).
func _locals(lines: PackedStringArray, li: int):
	var out := {}
	var start := li
	while start > 0:
		start -= 1
		var s := lines[start].strip_edges()
		if lines[start].begins_with("class ") or (_indent(lines[start]) == 0 and s.begins_with("class ")):
			return null
		if s.begins_with("func ") or s.begins_with("static func "):
			if _indent(lines[start]) > 0:
				return null
			var m := _func_re.search(s)
			if m:
				for a in _split_args(m.get_string(3)):
					var nm := a.get_slice(":", 0).get_slice("=", 0).strip_edges()
					var t := a.get_slice(":", 1).get_slice("=", 0).strip_edges() if a.contains(":") and not a.contains(":=") else ""
					if nm != "":
						out[nm] = t
			break
	var narrowed := {}  # name -> [type, indent of the `if`]
	for i in range(start + 1, li + 1):
		var raw := lines[i]
		var s := raw.strip_edges()
		if s.is_empty():
			continue
		# A line at or left of an `if` ends the block it narrowed.
		var ind := _indent(raw)
		for k in narrowed.keys():
			if ind <= narrowed[k][1]:
				narrowed.erase(k)
		var m := _var_re.search(s)
		if m:
			var t := m.get_string(2)
			out[m.get_string(1)] = t if t != "" else infer(m.get_string(4))
			continue
		m = _for_re.search(s)
		if m:
			out[m.get_string(1)] = m.get_string(2)
		# `if x is T:` narrows x in the block below it.
		m = _is_re.search(raw)
		if m and i < li and not s.contains(" or ") and not s.contains("not "):
			narrowed[m.get_string(1)] = [m.get_string(2), ind]
	for k in narrowed:
		out[k] = narrowed[k][0]
	return out


func _indent(s: String) -> int:
	var n := 0
	while n < s.length() and (s[n] == "\t" or s[n] == " "):
		n += 1
	return n


func _split_args(s: String) -> PackedStringArray:
	var out := PackedStringArray()
	var depth := 0
	var cur := ""
	for ch in s:
		if ch == "(" or ch == "[" or ch == "{":
			depth += 1
		elif ch == ")" or ch == "]" or ch == "}":
			depth -= 1
		if ch == "," and depth == 0:
			out.append(cur.strip_edges())
			cur = ""
		else:
			cur += ch
	if cur.strip_edges() != "":
		out.append(cur.strip_edges())
	return out


## Tokens: {k: "id" | "node" | "uniq" | "str" | "num" | "op", s, a (start), b (end)}.
func _tokens(line: String) -> Array:
	var out := []
	var i := 0
	var n := line.length()
	while i < n:
		var ch := line[i]
		if ch == "#":
			break
		if ch == " " or ch == "\t":
			i += 1
			continue
		var a := i
		if ch == "\"" or ch == "'":
			var q := ch
			i += 1
			while i < n and line[i] != q:
				if line[i] == "\\":
					i += 1
				i += 1
			i += 1
			out.append({k = "str", s = line.substr(a + 1, i - a - 2), a = a, b = i})
			continue
		if (ch == "&" or ch == "^") and i + 1 < n and (line[i + 1] == "\"" or line[i + 1] == "'"):
			i += 1
			continue
		if _is_ident_start(ch):
			while i < n and _is_ident_char(line[i]):
				i += 1
			out.append({k = "id", s = line.substr(a, i - a), a = a, b = i})
			continue
		if ch.is_valid_int():
			while i < n and (_is_ident_char(line[i]) or line[i] == "."):
				i += 1
			out.append({k = "num", s = line.substr(a, i - a), a = a, b = i})
			continue
		if ch == "$" and i + 1 < n:
			i += 1
			if line[i] == "\"" or line[i] == "'":
				var q := line[i]
				var e := line.find(q, i + 1)
				if e < 0:
					break
				out.append({k = "node", s = line.substr(i + 1, e - i - 1), a = a, b = e + 1})
				i = e + 1
			else:
				while i < n and (_is_ident_char(line[i]) or line[i] == "/"):
					i += 1
				out.append({k = "node", s = line.substr(a + 1, i - a - 1), a = a, b = i})
			continue
		if ch == "%" and i + 1 < n and _is_ident_start(line[i + 1]):
			var prev: Dictionary = out[-1] if not out.is_empty() else {}
			var operand: bool = not prev.is_empty() and (prev.k in ["id", "num", "str", "node", "uniq"] or prev.s in [")", "]"])
			if not operand:
				i += 1
				while i < n and _is_ident_char(line[i]):
					i += 1
				out.append({k = "uniq", s = line.substr(a + 1, i - a - 1), a = a, b = i})
				continue
		out.append({k = "op", s = ch, a = a, b = i + 1})
		i += 1
	return out


static func _is_ident_start(ch: String) -> bool:
	return ch == "_" or (ch >= "a" and ch <= "z") or (ch >= "A" and ch <= "Z")


static func _is_ident_char(ch: String) -> bool:
	return _is_ident_start(ch) or (ch >= "0" and ch <= "9")


func _check_line(path: String, self_info: Dictionary, locals: Dictionary, line: String, old_text: String) -> Array:
	var problems := []
	var toks := _tokens(line)
	var self_t := {script = path, exact = true}
	var i := 0
	while i < toks.size():
		var t: Dictionary = toks[i]
		var prev: Dictionary = toks[i - 1] if i > 0 else {}
		var is_head: bool = t.k in ["id", "node", "uniq"] and not (not prev.is_empty() and prev.k == "op" and prev.s == ".")
		if not is_head or (not prev.is_empty() and ((prev.k == "id" and prev.s in DECL_WORDS) or prev.s == "@")):
			i += 1
			continue
		var calls: bool = i + 1 < toks.size() and toks[i + 1].s == "("
		var cur := {}
		var label := ""
		var j := i + 1
		if t.k == "node" or t.k == "uniq":
			var ref: String = ("$" if t.k == "node" else "%") + t.s
			cur = node_type(path, ref)
			label = ref
			if cur.has("missing"):
				if not old_text.contains(ref):
					problems.append("%s: no such node in %s" % [ref, cur.scene.get_file()])
				cur = {}
		elif t.s == "get_node" or t.s == "get_node_or_null":
			if i + 3 < toks.size() and toks[i + 1].s == "(" and toks[i + 2].k == "str" and toks[i + 3].s == ")":
				var ref: String = "$" + toks[i + 2].s
				cur = node_type(path, ref)
				label = "get_node(\"%s\")" % toks[i + 2].s
				if cur.has("missing"):
					if not old_text.contains(label):
						problems.append("%s: no such node in %s" % [label, cur.scene.get_file()])
					cur = {}
				j = i + 4
		elif _keywords.has(t.s) and t.s != "self" and t.s != "super":
			i += 1
			continue
		elif t.s == "self":
			cur = self_t
			label = "self"
		elif t.s == "super":
			cur = base_of(self_info)
			label = "super"
		elif locals.has(t.s):
			cur = resolve(locals[t.s], path)
			label = t.s
		elif calls:
			# A bare call: own function, inherited, global, constructor or cast.
			var known: bool = self_info.members.has(t.s) or _utility.has(t.s) or _builtin.has(t.s) \
				or ClassDB.class_exists(t.s) or _classes.has(t.s)
			if not known:
				var h = has_member(base_of(self_info), t.s)
				if h == false and not old_text.contains(t.s + "("):
					problems.append("%s(): no such function in this script or %s" % [t.s, _type_label(base_of(self_info))])
					i += 1
					continue
			cur = member_type(self_t, t.s) if self_info.members.has(t.s) else member_type(base_of(self_info), t.s)
			label = t.s + "()"
		elif self_info.members.has(t.s):
			cur = resolve(self_info.members[t.s], path)
			label = t.s
		elif _autoloads.has(t.s):
			cur = {script = _autoloads[t.s], exact = true}
			label = t.s
		elif _classes.has(t.s):
			cur = {script = _classes[t.s], exact = true, is_static = true}
			label = t.s
		elif _singletons.has(t.s):
			cur = {engine = t.s, exact = true}
			label = t.s
		elif ClassDB.class_exists(t.s):
			cur = {engine = t.s, exact = true, is_static = true}
			label = t.s
		else:
			var b := base_of(self_info)
			var h = has_member(b, t.s)
			if h == true:
				cur = member_type(b, t.s)
				label = t.s
			elif h == false and i + 3 < toks.size() and toks[i + 1].s == "." and toks[i + 2].s in ["emit", "connect"] \
					and toks[i + 3].s == "(" and not _builtin.has(t.s) and not old_text.contains(t.s + "."):
				problems.append("%s.%s(): no signal '%s' in this script or %s" % [t.s, toks[i + 2].s, t.s, _type_label(b)])
			elif h == false and i + 1 < toks.size() and toks[i + 1].s == "." and _looks_like_class(t.s) \
					and not _builtin.has(t.s) and not old_text.contains(t.s + "."):
				# `Queue.free()`: a capitalized name before a dot is a class, autoload or
				# constant, and none of those exists.
				problems.append("%s: no class, autoload, singleton or constant with this name" % t.s)
		# emit_signal("name") / connect("name", ...) on self with a literal name.
		if (t.s == "emit_signal" or t.s == "connect") and calls and i + 2 < toks.size() and toks[i + 2].k == "str" \
				and (prev.is_empty() or prev.s != ".") and not self_info.members.has(toks[i + 2].s) \
				and has_member(base_of(self_info), toks[i + 2].s) == false and not old_text.contains("\"" + toks[i + 2].s + "\""):
			problems.append("%s(\"%s\"): no signal '%s' in this script or %s" % [t.s, toks[i + 2].s, toks[i + 2].s, _type_label(base_of(self_info))])
		# Skip the head's own call arguments.
		if j == i + 1 and calls:
			j = _skip_parens(toks, i + 1)
		# Walk `.member` links while the type is known for sure.
		while not cur.is_empty() and cur.get("exact", false) and j + 1 < toks.size() and toks[j].s == "." and toks[j + 1].k == "id":
			var name: String = toks[j + 1].s
			var h = has_member(cur, name)
			if h == false:
				var chain := line.substr(t.a, toks[j + 1].b - t.a)
				if not old_text.contains(chain) and not old_text.contains("." + name):
					var call: bool = j + 2 < toks.size() and toks[j + 2].s == "("
					problems.append("%s: %s has no %s '%s'" % [chain + ("()" if call else ""), _type_label(cur), "method" if call else "member", name])
				break
			if h == null:
				break
			cur = member_type(cur, name)
			label += "." + name
			j += 2
			if j < toks.size() and toks[j].s == "(":
				j = _skip_parens(toks, j)
				if j < 0:
					break
		i += 1
	return problems


## CamelCase, like a class name (not an ALL_CAPS constant).
static func _looks_like_class(id: String) -> bool:
	return id.length() > 1 and id[0] >= "A" and id[0] <= "Z" and id.to_upper() != id


func _skip_parens(toks: Array, j: int) -> int:
	var depth := 0
	while j < toks.size():
		if toks[j].s == "(":
			depth += 1
		elif toks[j].s == ")":
			depth -= 1
			if depth == 0:
				return j + 1
		j += 1
	return toks.size()


func _type_label(t: Dictionary) -> String:
	if t.has("engine"):
		return t.engine
	if t.has("script"):
		var info := script_info(t.script)
		if not info.is_empty() and info.cname != "":
			return info.cname
		return t.script.get_file()
	return "?"
