@tool
extends RefCounted
## Builds next-edit prompts in each model's training format:
##   Sweep 1.5B   sweepai/sweep-next-edit-1.5B run_model.py (layout below)
##   Sweep 2 7B   sweepai/sweep-next-edit-v2-7B inference.py: the same layout, plus line
##                ranges in the section headers, a <|cursor|> marker, "path:start:end"
##                diff headers and a prefill of the window above the cursor
##   Zeta 2.1     Zed's V0318SeedMultiRegions format (zed crates/zeta_prompt): see _build_zeta
##
## Sweep layout:
##   <|file_sep|>godot/{Class}.gd        signature stubs of the engine classes and scripts
##   {stub}                              the file uses (real method names and arguments)
##   <|file_sep|>{related file}          broad context: scripts it references, recently
##   {contents}                          used scripts, the scene tree the script is in,
##   ...                                 the current file around the cursor
##   <|file_sep|>{file}.diff             recent changes, oldest first
##   original:
##   {before}
##   updated:
##   {after}
##   <|file_sep|>original/{file}         the edit window before the most recent change
##   <|file_sep|>current/{file}          the edit window now
##   <|file_sep|>updated/{file}          the model writes the rewritten window here

const Diff = preload("diff.gd")
const Symbols = preload("symbols.gd")

enum Format { SWEEP, SWEEP_V2, ZETA }

const SEP := "<|file_sep|>"
const ZETA_END := "<[end▁of▁sentence]>"
const ZETA_CURSOR := "<|user_cursor|>"
## Zed's V0318 limits: editable region ~350 tokens, ~150 more for context, 4096 in all,
## regions of 6 to 16 lines, at most 6 edit-history events, 3 bytes per token.
const ZETA_EDITABLE_TOKENS := 350
const ZETA_CONTEXT_TOKENS := 150
const ZETA_MAX_PROMPT_TOKENS := 4096
const ZETA_MIN_BLOCK := 6
const ZETA_MAX_BLOCK := 16
const ZETA_MAX_EVENTS := 6
const STOP_TOKENS := ["<|file_sep|>", "</s>", "<|endoftext|>"]
const CLAUDE_CURSOR := "<|cursor|>"
## Instructions for chat models (Claude). Stable, so it is cached with the context.
const CLAUDE_SYSTEM := """You predict the next edit for a programmer working in the Godot 4 editor (GDScript).

You get context files, the programmer's recent edits as before/after pairs, and an editable window of the current file: as it was before their latest change, and as it is now, with <|cursor|> marking the caret.

Rewrite the window so it contains the edit they are in the middle of, completed: finish the line being typed, carry a rename or signature change through to the other lines that need it, fill in the body they started. Follow the direction of the recent edits. Change nothing the edits don't call for, and if nothing needs changing, return the window as it is now.

Only call functions, and only use members, signals and node paths, that exist in the context files, the scene tree, or the Godot 4 API. Never invent them. Keep the indentation exactly (GDScript uses tabs).

Reply with the full rewritten window and nothing else: no explanation, no code fences, no <|cursor|> marker."""
const CHARS_PER_TOKEN := 3.2

var settings
var history
var symbols

## Script paths in most-recently-focused order.
var recent_paths: PackedStringArray = []

var _class_re := RegEx.create_from_string("\\b([A-Z][A-Za-z0-9_]+)\\b")
var _res_re := RegEx.create_from_string("[\"'](res://[^\"']+\\.(?:gd|cs|gdshader|tres|tscn))[\"']")
var _decl_re := RegEx.create_from_string("^(?:@\\w+(?:\\([^)]*\\))?\\s*)*(?:static\\s+)?(?:class_name|extends|signal|const|var|func|enum|class)\\b")


func _init(p_settings, p_history, p_symbols = null) -> void:
	settings = p_settings
	history = p_history
	symbols = p_symbols if p_symbols != null else Symbols.new()


func note_focus(path: String) -> void:
	var i := recent_paths.find(path)
	if i >= 0:
		recent_paths.remove_at(i)
	recent_paths.insert(0, path)
	if recent_paths.size() > 30:
		recent_paths.resize(30)


static func rel_path(path: String) -> String:
	return path.trim_prefix("res://")


static func sanitize(s: String) -> String:
	for t in STOP_TOKENS:
		s = s.replace(t, "")
	return s


## Builds a request for `lines` with the caret at (caret_line, caret_col).
## `open_texts` maps script paths to unsaved editor text.
func build(path: String, lines: PackedStringArray, caret_line: int, caret_col: int, open_texts: Dictionary) -> Dictionary:
	var n := lines.size()
	symbols.refresh(open_texts)
	var fmt := int(settings.get_value("prompt/format"))
	if fmt == Format.ZETA:
		return _build_zeta(path, lines, caret_line, caret_col, open_texts)
	var v2 := fmt == Format.SWEEP_V2
	var above: int = settings.get_value("prompt/window_lines_above")
	var below: int = settings.get_value("prompt/window_lines_below")
	var start := maxi(0, caret_line - above)
	var end := mini(n, caret_line + below + 1)
	# Keep the window size constant near the start and end of the file.
	var want := above + below + 1
	if end - start < want:
		if start == 0:
			end = mini(n, want)
		else:
			start = maxi(0, end - want)
	var cur_window := lines.slice(start, end)
	var file := rel_path(path)

	# original/: same window, in the file as it was before the most recent change.
	var orig_lines: PackedStringArray = history.original_lines(path, lines)
	var orig_window := _map_window(orig_lines, lines, start, end)

	var max_ctx_tokens: int = settings.get_value("server/context_tokens")
	var max_out: int = settings.get_value("server/max_output_tokens")
	var budget_chars := int((max_ctx_tokens - max_out - 64) * CHARS_PER_TOKEN)

	# Core sections, always present.
	var cur_text := "\n".join(cur_window)
	var cursor_marker: bool = settings.get_value("prompt/cursor_marker") or v2
	var cur_section_text := cur_text
	if cursor_marker:
		var off := 0
		for i in range(caret_line - start):
			off += cur_window[i].length() + 1
		off += mini(caret_col, cur_window[caret_line - start].length()) if caret_line - start < cur_window.size() else 0
		cur_section_text = cur_text.substr(0, off) + "<|cursor|>" + cur_text.substr(off)

	# Optional prefill: lines far enough above the cursor are copied verbatim into
	# updated/, so the model only writes from there on (faster, but those lines
	# can no longer be edited).
	var prefill := ""
	var lock: int = settings.get_value("prompt/lock_lines_above_cursor")
	if lock >= 0 and int(settings.get_value("server/backend")) != 2:
		var locked := maxi(0, caret_line - start - lock)
		if locked > 0:
			prefill = "\n".join(cur_window.slice(0, locked)) + "\n"
	elif v2:
		prefill = _v2_prefill(cur_window, orig_window, caret_line - start, caret_col)

	var core := ""
	if v2:
		# Sections carry the window's line range; each body is followed by a blank line.
		var rng := ":%d:%d" % [start + 1, end]
		core += SEP + "original/" + file + rng + "\n" + sanitize("\n".join(orig_window)) + "\n\n"
		core += SEP + "current/" + file + rng + "\n" + sanitize(cur_section_text) + "\n\n"
		core += SEP + "updated/" + file + rng + "\n" + prefill
	else:
		core += SEP + "original/" + file + "\n" + sanitize("\n".join(orig_window)) + "\n"
		core += SEP + "current/" + file + "\n" + sanitize(cur_section_text) + "\n"
		core += SEP + "updated/" + file + "\n" + prefill
	budget_chars -= core.length()

	# Recent changes.
	var diffs_text := ""
	var max_diffs: int = settings.get_value("prompt/max_recent_diffs")
	if max_diffs > 0:
		var parts := PackedStringArray()
		for e in history.recent_changes(max_diffs):
			var block := ""
			if v2:
				var first: int = maxi(0, int(e.get("line", 0)) - history.CONTEXT_LINES) + 1
				block = SEP + "%s:%d:%d\noriginal:\n%s\nupdated:\n%s\n" % [rel_path(e.path), first,
					first + e.updated.count("\n"), _limit_lines(sanitize(e.original), 40), _limit_lines(sanitize(e.updated), 40)]
			else:
				block = SEP + rel_path(e.path) + ".diff\noriginal:\n" + _limit_lines(sanitize(e.original), 40) \
					+ "\nupdated:\n" + _limit_lines(sanitize(e.updated), 40) + "\n"
			parts.append(block)
		# Drop the oldest first when over budget.
		var total := 0
		var kept := PackedStringArray()
		for i in range(parts.size() - 1, -1, -1):
			if total + parts[i].length() > budget_chars * 0.35:
				break
			total += parts[i].length()
			kept.insert(0, parts[i])
		diffs_text = "".join(kept)
	budget_chars -= diffs_text.length()

	# Current file around the cursor.
	var file_ctx_lines: int = settings.get_value("prompt/file_context_lines")
	var file_block := ""
	if file_ctx_lines > 0 and n > 0:
		var half := file_ctx_lines / 2
		var fs := maxi(0, caret_line - half)
		var fe := mini(n, caret_line + half + 1)
		var body := "\n".join(lines.slice(fs, fe))
		while body.length() > budget_chars * 0.6 and fe - fs > end - start + 10:
			fs = mini(fs + 10, start)
			fe = maxi(fe - 10, end)
			body = "\n".join(lines.slice(fs, fe))
		file_block = SEP + file + "\n" + sanitize(body) + "\n"
	budget_chars -= file_block.length()

	# Signature stubs get their share first, then related files and the scene tree,
	# then stubs for whatever the related files didn't already show in full.
	var api_max: int = settings.get_value("prompt/api_max_chars")
	var api_share := mini(api_max, int(budget_chars * 0.4))
	var rel: Array = _related_blocks(path, lines, open_texts, budget_chars - api_share)
	var related: String = rel[0]
	budget_chars -= related.length()
	var api := ""
	if api_max > 0:
		var text := "\n".join(lines)
		for b in symbols.api_blocks(path, text, caret_line, rel[1], mini(api_max, budget_chars - 64)):
			api += SEP + b[0] + "\n" + sanitize(b[1])

	var prompt := api + related + file_block + diffs_text + core
	if v2:
		# inference.py's template: file, "\n", the diffs joined by newlines, "\n", windows.
		prompt = api + related + file_block + "\n" + diffs_text.trim_suffix("\n") + "\n" + core

	# The same context for chat models: the stable part first, so it can be cached.
	var cur_marked := cur_text
	var coff := 0
	for i in range(caret_line - start):
		coff += cur_window[i].length() + 1
	if caret_line - start < cur_window.size():
		coff += mini(caret_col, cur_window[caret_line - start].length())
	cur_marked = cur_text.substr(0, coff) + CLAUDE_CURSOR + cur_text.substr(coff)
	var claude := {
		system = CLAUDE_SYSTEM,
		stable = "<context_files>\n" + _tagged(api + related, "file") + "</context_files>",
		volatile = "<current_file>\n" + _tagged(file_block, "file") + "</current_file>\n" \
			+ "<recent_edits>\n" + _tagged(diffs_text, "edit") + "</recent_edits>\n" \
			+ "<window_before_latest_change path=\"%s\">\n%s\n</window_before_latest_change>\n" % [file, sanitize("\n".join(orig_window))] \
			+ "<window_now path=\"%s\">\n%s\n</window_now>\n\n" % [file, sanitize(cur_marked)] \
			+ "Reply with the rewritten window_now (%d lines now) and nothing else." % cur_window.size(),
	}
	return {
		prompt = prompt,
		claude = claude,
		format = fmt,
		stop = STOP_TOKENS,
		prefill = prefill,
		start = start,
		tail = n - end,
		window = cur_window,
		caret_line = caret_line,
		caret_col = caret_col,
		path = path,
	}


## Sweep 2's prefill: the window above the cursor line, which the model then can't
## change. After an edit above the cursor, only the first line (and blank lines after it).
static func _v2_prefill(cur: PackedStringArray, orig: PackedStringArray, k: int, caret_col: int) -> String:
	if k <= 0 or k > cur.size():
		return ""
	var changed_above := orig.size() < k or orig.slice(0, k) != cur.slice(0, k)
	if not changed_above:
		return "\n".join(cur.slice(0, k)) + "\n"
	var out := cur[0] + "\n"
	var i := 1
	while i < k and cur[i].is_empty():
		out += "\n"
		i += 1
	return out


# --- Zeta 2.1 -----------------------------------------------------------------------
# Adapted from Zed (zed-industries/zed, crates/zeta_prompt), Copyright Zed Industries,
# GPL-3.0-or-later. See LICENSE.
# Zed's V0318SeedMultiRegions format (Seed-Coder FIM, suffix first):
#   <[fim-suffix]>{context after the editable region}
#   <[fim-prefix]><filename>{related file}
#   {excerpt}
#   ...
#   <filename>edit_history
#   --- a/{path}
#   +++ b/{path}
#   @@ ... @@ (unified diff)
#   <filename>{path}
#   {context before}<|marker_1|>{region 1}<|marker_2|>{region 2, with <|user_cursor|>}<|marker_3|>
#   <[fim-middle]>
# The model answers "<|marker_i|>{new text}<|marker_j|>" for the regions it rewrites
# (a repeated marker means no edit), then <[end▁of▁sentence]>.

func _build_zeta(path: String, lines: PackedStringArray, caret_line: int, caret_col: int, open_texts: Dictionary) -> Dictionary:
	var n := lines.size()
	var file := rel_path(path)
	var cl := clampi(caret_line, 0, maxi(0, n - 1))
	# Editable region: whole lines around the cursor, up to ~350 tokens (3 bytes each).
	var r := _grow_lines(lines, cl, cl + 1, ZETA_EDITABLE_TOKENS * 3)
	var ea: int = r.x
	var eb: int = r.y
	# Context: ~150 tokens more around it.
	var c := _grow_lines(lines, ea, eb, (ZETA_EDITABLE_TOKENS + ZETA_CONTEXT_TOKENS) * 3)
	var editable := "\n".join(lines.slice(ea, eb))
	var cursor := 0
	for i in range(ea, cl):
		cursor += lines[i].length() + 1
	cursor += mini(caret_col, lines[cl].length()) if cl < n else 0
	var offsets := zeta_marker_offsets(editable)

	var cur := "<filename>" + file + "\n"
	if c.x < ea:
		cur += "\n".join(lines.slice(c.x, ea)) + "\n"
	for i in offsets.size():
		cur += "<|marker_%d|>" % (i + 1)
		if i + 1 < offsets.size():
			var block := editable.substr(offsets[i], offsets[i + 1] - offsets[i])
			if cursor >= offsets[i] and cursor <= offsets[i + 1] and not cur.contains(ZETA_CURSOR):
				block = block.insert(cursor - offsets[i], ZETA_CURSOR)
			cur += block
	if not cur.ends_with("\n"):
		cur += "\n"
	var suffix := "<[fim-suffix]>"
	if eb < c.y:
		suffix += "\n" + "\n".join(lines.slice(eb, c.y))
	if not suffix.ends_with("\n"):
		suffix += "\n"

	var ctx_tokens := int(settings.get_value("server/context_tokens")) - int(settings.get_value("server/max_output_tokens"))
	var budget := int(mini(ZETA_MAX_PROMPT_TOKENS, ctx_tokens) * 0.9) * 3 \
		- (suffix.length() + cur.length() + "<[fim-prefix]><[fim-middle]>".length())
	var hist := _zeta_history(budget)
	budget -= hist.length() + 1
	var related := _zeta_related(path, lines, open_texts, budget)

	var prompt := suffix + "<[fim-prefix]>"
	if not related.is_empty():
		prompt += related + "\n"
	if not hist.is_empty():
		prompt += hist + "\n"
	prompt += cur + "<[fim-middle]>"
	return {
		prompt = prompt, format = Format.ZETA, stop = [ZETA_END], prefill = "",
		start = ea, tail = n - eb, window = lines.slice(ea, eb),
		caret_line = caret_line, caret_col = caret_col, path = path,
		zeta = {editable = editable, offsets = offsets},
		claude = {system = "", stable = "", volatile = ""},
	}


## Grows the line range [a, b) a line at a time, below first, then above, while the
## text stays within `max_bytes`.
static func _grow_lines(lines: PackedStringArray, a: int, b: int, max_bytes: int) -> Vector2i:
	var size := 0
	for i in range(a, b):
		size += lines[i].to_utf8_buffer().size() + 1
	var grew := true
	while grew:
		grew = false
		if b < lines.size() and size + lines[b].to_utf8_buffer().size() + 1 <= max_bytes:
			size += lines[b].to_utf8_buffer().size() + 1
			b += 1
			grew = true
		if a > 0 and size + lines[a - 1].to_utf8_buffer().size() + 1 <= max_bytes:
			a -= 1
			size += lines[a].to_utf8_buffer().size() + 1
			grew = true
	return Vector2i(a, b)


## Character offsets of the region markers in `text` (Zed's compute_marker_offsets_v0318):
## always 0 and the end; in between, line starts after blank lines, 6 to 16 lines apart,
## nudged off closing lines like "}" or "return".
static func zeta_marker_offsets(text: String, min_block := ZETA_MIN_BLOCK, max_block := ZETA_MAX_BLOCK) -> PackedInt32Array:
	if text.is_empty():
		return PackedInt32Array([0, 0])
	var starts := PackedInt32Array()
	var blank := []
	var good := []
	var off := 0
	for line in text.split("\n"):
		var t := line.strip_edges()
		starts.append(off)
		blank.append(t.is_empty())
		good.append(not t.is_empty() and not _structural_tail(t))
		off += line.length() + 1
	# "abc\n" splits into ["abc", ""]: drop the phantom last line, as Zed does.
	if text.ends_with("\n") and starts.size() > 1:
		starts.resize(starts.size() - 1)
		blank.pop_back()
		good.pop_back()
	var offsets := PackedInt32Array([0])
	var last := 0
	var i := 0
	var count := starts.size()
	while i < count:
		var gap := i - last
		if gap >= min_block and not blank[i] and i > 0 and blank[i - 1]:
			var target := i if good[i] else _good_start(good, i)
			if count - target >= min_block and starts[target] > offsets[-1]:
				offsets.append(starts[target])
				last = target
				i = target + 1
				continue
		if gap >= max_block:
			var target := _good_start(good, i)
			if starts[target] > offsets[-1]:
				offsets.append(starts[target])
				last = target
				i = target + 1
				continue
		i += 1
	if offsets[-1] != text.length():
		offsets.append(text.length())
	return offsets


static func _structural_tail(t: String) -> bool:
	if t.begins_with("}") or t.begins_with("]") or t.begins_with(")"):
		return true
	return t.trim_suffix(";") in ["break", "continue", "return", "throw", "end"]


static func _good_start(good: Array, from: int) -> int:
	for i in range(from, mini(good.size(), from + 5)):
		if good[i]:
			return i
	return from


## The window rewritten by Zeta's output, or [] when the output can't be used yet.
static func zeta_decode(req: Dictionary, output: String) -> PackedStringArray:
	var editable: String = req.zeta.editable
	var offsets: PackedInt32Array = req.zeta.offsets
	var re := RegEx.create_from_string("<\\|marker_(\\d+)\\|>")
	var tags := re.search_all(output)
	if tags.size() < 2:
		return PackedStringArray()
	var first := tags[0].get_string(1).to_int()
	var last := tags[-1].get_string(1).to_int()
	if first == last:
		return req.window  # no edit
	if first < 1 or last > offsets.size() or first > last:
		return PackedStringArray()
	var middle := ""
	for i in tags.size() - 1:
		middle += output.substr(tags[i].get_end(), tags[i + 1].get_start() - tags[i].get_end())
	middle = middle.replace(ZETA_CURSOR, "")
	var a: int = offsets[first - 1]
	var b: int = offsets[last - 1]
	# The region ends at the end of a line without its newline, but the model tends to
	# put one before the closing marker; that would add a blank line.
	if b == editable.length() and middle.ends_with("\n") and not editable.substr(a, b - a).ends_with("\n"):
		middle = middle.left(-1)
	var result := editable.substr(0, a) + middle + editable.substr(b)
	return result.split("\n")


## The recent changes as unified diffs under "<filename>edit_history", newest kept first.
func _zeta_history(max_bytes: int) -> String:
	var events := PackedStringArray()
	var used := "<filename>edit_history\n".length()
	var changes: Array = history.recent_changes(ZETA_MAX_EVENTS)
	for k in range(changes.size() - 1, -1, -1):
		var e: Dictionary = changes[k]
		var ev := _unified(rel_path(e.path), e.original.split("\n"), e.updated.split("\n"),
			maxi(0, int(e.get("line", 0)) - history.CONTEXT_LINES) + 1)
		if used + ev.length() > max_bytes:
			break
		used += ev.length()
		events.insert(0, ev)
	if events.is_empty():
		return ""
	return "<filename>edit_history\n" + "".join(events)


static func _unified(file: String, a: PackedStringArray, b: PackedStringArray, line: int) -> String:
	var out := "--- a/%s\n+++ b/%s\n@@ -%d,%d +%d,%d @@\n" % [file, file, line, a.size(), line, b.size()]
	var i := 0
	for h in Diff.diff_lines(a, b):
		while i < h.old_start:
			out += " " + a[i] + "\n"
			i += 1
		for k in h.old_count:
			out += "-" + a[h.old_start + k] + "\n"
		for nl in h.new_lines:
			out += "+" + nl + "\n"
		i = h.old_start + h.old_count
	while i < a.size():
		out += " " + a[i] + "\n"
		i += 1
	return out


## Related files as "<filename>path\n{excerpt}", most relevant last: the scene tree,
## referenced scripts (declarations if long), and the current file's outline.
func _zeta_related(path: String, lines: PackedStringArray, open_texts: Dictionary, max_bytes: int) -> String:
	var blocks: Array = []
	var used := 0
	var outline := _excerpt("\n".join(lines), 2000, true)
	var current := "<filename>" + rel_path(path) + "\n" + outline + ("\n" if not outline.is_empty() else "") + "...\n"
	if current.length() < max_bytes:
		blocks.append(current)
		used += current.length()
	var rel: Array = _related_blocks(path, lines, open_texts, max_bytes - used)
	for chunk in str(rel[0]).split(SEP, false):
		var block := "<filename>" + chunk
		if not block.ends_with("\n"):
			block += "\n"
		if used + block.length() > max_bytes:
			continue
		used += block.length()
		blocks.insert(0, block)
	return "".join(blocks)


## Sweep-format blocks ("<|file_sep|>path\ncontents") as <tag path="...">contents</tag>.
static func _tagged(text: String, tag: String) -> String:
	var out := ""
	for chunk in text.split(SEP, false):
		var nl := chunk.find("\n")
		var path := chunk if nl < 0 else chunk.substr(0, nl)
		var body := "" if nl < 0 else chunk.substr(nl + 1)
		if tag == "edit":
			path = path.trim_suffix(".diff")
		out += "<%s path=\"%s\">\n%s</%s>\n" % [tag, path, body, tag]
	return out


## Maps the window [start, end) of `cur` onto `orig`, widening it so it covers a
## change that crosses its edges.
func _map_window(orig: PackedStringArray, cur: PackedStringArray, start: int, end: int) -> PackedStringArray:
	if orig == cur:
		return cur.slice(start, end)
	var n := cur.size()
	var no := orig.size()
	var pre := 0
	while pre < n and pre < no and cur[pre] == orig[pre]:
		pre += 1
	var suf := 0
	while suf < n - pre and suf < no - pre and cur[n - 1 - suf] == orig[no - 1 - suf]:
		suf += 1
	var ms: int
	if start <= pre:
		ms = start
	elif start >= n - suf:
		ms = start - n + no
	else:
		ms = pre
	var me: int
	if end <= pre:
		me = end
	elif end >= n - suf:
		me = end - n + no
	else:
		me = no - suf
	ms = clampi(ms, 0, no)
	me = clampi(me, ms, no)
	return orig.slice(ms, me)


static func _limit_lines(s: String, max_lines: int) -> String:
	var ls := s.split("\n")
	if ls.size() <= max_lines:
		return s
	var head := max_lines / 2
	var tail := max_lines - head - 1
	var out := ls.slice(0, head)
	out.append("...")
	out.append_array(ls.slice(ls.size() - tail))
	return "\n".join(out)


func _read_text(path: String, open_texts: Dictionary) -> String:
	if open_texts.has(path):
		return open_texts[path]
	if FileAccess.file_exists(path):
		return FileAccess.get_file_as_string(path)
	return ""


## A file's text, or its declarations only when it is too long.
func _excerpt(text: String, max_chars: int, outline := false) -> String:
	if text.length() <= max_chars and not outline:
		return text
	var out := PackedStringArray()
	var size := 0
	for line in text.split("\n"):
		var l := line.strip_edges(false, true)
		if l.is_empty() or l.begins_with("\t") or l.begins_with(" "):
			continue
		if _decl_re.search(l) == null:
			continue
		if size + l.length() + 1 > max_chars:
			break
		out.append(l)
		size += l.length() + 1
	return "\n".join(out)


## [prompt text, {path: true} for scripts included in full].
func _related_blocks(path: String, lines: PackedStringArray, open_texts: Dictionary, budget_chars: int) -> Array:
	var max_files: int = settings.get_value("prompt/max_related_files")
	var max_chars: int = settings.get_value("prompt/related_file_max_chars")
	var candidates := PackedStringArray()

	var text := "\n".join(lines)
	# 1. Scripts this one references: preload/load/extends paths, global classes, autoloads.
	for m in _res_re.search_all(text):
		var p := m.get_string(1)
		if p.ends_with(".gd") or p.ends_with(".cs") or p.ends_with(".gdshader"):
			_add_unique(candidates, p)
	var classes := {}
	for c in ProjectSettings.get_global_class_list():
		classes[c["class"]] = c["path"]
	var autoloads := {}
	for prop in ProjectSettings.get_property_list():
		var name: String = prop.name
		if name.begins_with("autoload/"):
			var v := str(ProjectSettings.get_setting(name)).trim_prefix("*")
			if v.ends_with(".gd"):
				autoloads[name.trim_prefix("autoload/")] = v
	var seen_ids := {}
	for m in _class_re.search_all(text):
		var id := m.get_string(1)
		if seen_ids.has(id):
			continue
		seen_ids[id] = true
		if classes.has(id):
			_add_unique(candidates, classes[id])
		elif autoloads.has(id):
			_add_unique(candidates, autoloads[id])
	# 2. Scripts edited recently, then scripts focused recently.
	for e in history.entries:
		_add_unique(candidates, e.path)
	for p in recent_paths:
		_add_unique(candidates, p)

	var blocks := PackedStringArray()
	var full := {}
	var used := 0
	var count := 0
	var limit := budget_chars - 64
	# Scene tree first: it is short and helps with $NodePath and signal names.
	if settings.get_value("prompt/include_scene_tree"):
		var scene_block := _scene_block(path)
		if not scene_block.is_empty() and scene_block.length() < limit:
			blocks.append(scene_block)
			used += scene_block.length()
	for p in candidates:
		if p == path or count >= max_files:
			continue
		var body := _read_text(p, open_texts)
		if body.is_empty():
			continue
		var whole := body.length() <= max_chars
		body = sanitize(_excerpt(body, max_chars))
		var block := SEP + rel_path(p) + "\n" + body + "\n"
		if used + block.length() > limit:
			continue
		if whole:
			full[p] = true
		blocks.append(block)
		used += block.length()
		count += 1
	# Least relevant first, so the most relevant sit closest to the edit.
	blocks.reverse()
	return ["".join(blocks), full]


func _add_unique(arr: PackedStringArray, p: String) -> void:
	if not p.is_empty() and not arr.has(p):
		arr.append(p)


## The node tree of a scene that uses the script (the open scene if it does, else
## one found on disk).
func _scene_block(script_path: String) -> String:
	var scenes: Array = symbols.scene_nodes(script_path)
	if scenes.is_empty():
		return ""
	var tree: String = symbols.scene_tree_text(script_path)
	if tree.is_empty():
		return ""
	return SEP + rel_path(scenes[0].scene) + "\n" + tree + "\n"
