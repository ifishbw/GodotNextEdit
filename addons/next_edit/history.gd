@tool
extends RefCounted
## Tracks recent edits across scripts, in the shape Sweep Next-Edit was trained on:
## a list of `original:` / `updated:` blocks, plus the file state from before the
## most recent change (the prompt's `original/` section).
##
## Edits are grouped into bursts: keystrokes close in time and place form one
## change. A pause, or an edit far from the last one, closes the burst.

const Diff = preload("diff.gd")

const PAUSE_MS := 1500
const PROXIMITY_LINES := 8
const MAX_ENTRIES := 12
const MAX_AGE_MS := 10 * 60 * 1000
const CONTEXT_LINES := 1

## Finalized changes, oldest first: {path, original: String, updated: String, line: int, time: int}
var entries: Array = []

## path -> {base: PackedStringArray, prev_base: PackedStringArray, last: PackedStringArray,
##          burst: bool, last_ms: int, burst_line: int}
var _files := {}


## Starts tracking a file (or resyncs it when it changed outside of our view).
func track(path: String, lines: PackedStringArray) -> void:
	var f = _files.get(path)
	if f == null:
		_files[path] = {base = lines, prev_base = lines, last = lines, burst = false, last_ms = 0, burst_line = -1}
	elif f.last != lines and not f.burst:
		f.base = lines
		f.prev_base = lines
		f.last = lines


## Call after every user edit with the new file contents.
func observe(path: String, lines: PackedStringArray, caret_line: int) -> void:
	var f = _files.get(path)
	if f == null:
		track(path, lines)
		return
	var now := Time.get_ticks_msec()
	if f.burst and (now - f.last_ms > PAUSE_MS or absi(caret_line - f.burst_line) > PROXIMITY_LINES):
		_finalize(path, f)
	if not f.burst:
		f.burst = true
		f.prev_base = f.base
	f.last = lines
	f.last_ms = now
	f.burst_line = caret_line


## Records an accepted prediction as its own change.
func record_accept(path: String, before: PackedStringArray, after: PackedStringArray, caret_line: int) -> void:
	var f = _files.get(path)
	if f == null:
		track(path, before)
		f = _files[path]
	if f.burst:
		f.last = before
		_finalize(path, f)
	f.base = before
	f.prev_base = before
	f.last = after
	f.burst = true
	f.burst_line = caret_line
	f.last_ms = Time.get_ticks_msec()
	_finalize(path, f)


## File contents from before the most recent change to `path`.
func original_lines(path: String, current: PackedStringArray) -> PackedStringArray:
	var f = _files.get(path)
	if f == null:
		return current
	if f.burst:
		return f.base
	return f.prev_base


## Recent changes, oldest first, including the burst in progress.
## Returns Array of {path, original, updated}.
func recent_changes(max_count: int) -> Array:
	var now := Time.get_ticks_msec()
	while not entries.is_empty() and now - entries[0].time > MAX_AGE_MS:
		entries.pop_front()
	var out: Array = entries.duplicate()
	for path in _files:
		var f = _files[path]
		if f.burst:
			out.append_array(_hunks_to_entries(path, f.base, f.last, f.last_ms))
	out.sort_custom(func(x, y): return x.time < y.time)
	if out.size() > max_count:
		out = out.slice(out.size() - max_count)
	return out


func last_edit_ms(path: String) -> int:
	var f = _files.get(path)
	return 0 if f == null else f.last_ms


func forget(path: String) -> void:
	_files.erase(path)


func _finalize(path: String, f: Dictionary) -> void:
	entries.append_array(_hunks_to_entries(path, f.base, f.last, f.last_ms))
	while entries.size() > MAX_ENTRIES:
		entries.pop_front()
	f.prev_base = f.base
	f.base = f.last
	f.burst = false


func _hunks_to_entries(path: String, a: PackedStringArray, b: PackedStringArray, time: int) -> Array:
	var out: Array = []
	if a == b:
		return out
	var hunks := Diff.merge_close(Diff.diff_lines(a, b), a, PROXIMITY_LINES)
	var shift := 0
	for h in hunks:
		var s0: int = maxi(0, h.old_start - CONTEXT_LINES)
		var e0: int = mini(a.size(), h.old_start + h.old_count + CONTEXT_LINES)
		var orig := a.slice(s0, e0)
		var upd := PackedStringArray()
		upd.append_array(a.slice(s0, h.old_start))
		upd.append_array(h.new_lines)
		upd.append_array(a.slice(h.old_start + h.old_count, e0))
		out.append({
			path = path,
			original = "\n".join(orig),
			updated = "\n".join(upd),
			line = h.old_start + shift,
			time = time,
		})
		shift += h.new_lines.size() - h.old_count
	return out
