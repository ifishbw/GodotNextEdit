@tool
extends Control
## Draws the current suggestion over a CodeEdit, Cursor-style:
##  - inline: grey ghost text at the insertion point (the rest of the line shifts right)
##  - block:  new lines as ghost text below the line they follow
##  - diff:   removed text highlighted red in the buffer, the new version in a box
##            beside it with added text highlighted green
##  - jump:   a "Tab to jump" pill at the next edit's line, or at the edge of the
##            view when the edit is off screen

const Diff = preload("diff.gd")

var ce: CodeEdit
var ghost_alpha := 0.5
var show_hints := true

## Current view, or {} for nothing. Keys: kind, line, old_lines, new_lines, jump_line
var view := {}

const ADD_BG := Color(0.25, 0.8, 0.4, 0.30)
const DEL_BG := Color(1.0, 0.3, 0.3, 0.30)
const PILL_BG := Color(0.23, 0.42, 0.85, 0.95)
const BOX_BORDER := Color(0.4, 0.6, 1.0, 0.7)


func _init() -> void:
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	set_anchors_preset(Control.PRESET_FULL_RECT)
	focus_mode = Control.FOCUS_NONE


func attach(p_ce: CodeEdit) -> void:
	if ce == p_ce:
		return
	detach()
	ce = p_ce
	ce.add_child(self, false, Node.INTERNAL_MODE_BACK)
	set_anchors_preset(Control.PRESET_FULL_RECT)
	offset_left = 0
	offset_top = 0
	offset_right = 0
	offset_bottom = 0
	ce.draw.connect(queue_redraw)


func detach() -> void:
	if ce != null and is_instance_valid(ce):
		if ce.draw.is_connected(queue_redraw):
			ce.draw.disconnect(queue_redraw)
		if get_parent() == ce:
			ce.remove_child(self)
	ce = null


func show_view(v: Dictionary) -> void:
	view = v
	queue_redraw()


func clear() -> void:
	if not view.is_empty():
		view = {}
		queue_redraw()


func has_view() -> bool:
	return not view.is_empty()


# --- geometry -------------------------------------------------------------------

func _font() -> Font:
	return ce.get_theme_font("font")


func _fs() -> int:
	return ce.get_theme_font_size("font_size")


func _char_w() -> float:
	return _font().get_char_size(77, _fs()).x


func _text_left() -> float:
	var sb := ce.get_theme_stylebox("normal")
	return ce.get_total_gutter_width() + (sb.get_margin(SIDE_LEFT) if sb else 0.0) - ce.get_h_scroll()


func _view_right() -> float:
	var r := size.x
	if ce.is_drawing_minimap():
		r -= ce.get_minimap_width()
	var vs := ce.get_v_scroll_bar()
	if vs and vs.visible:
		r -= vs.size.x
	return r


## Top y of a line, or NAN when it is not on screen.
func _line_y(line: int) -> float:
	if line < 0 or line >= ce.get_line_count():
		return NAN
	if not ce.is_line_in_viewport(line):
		return NAN
	var r := ce.get_rect_at_line_column(line, 0)
	if r.position.x >= 0 and r.size.y > 0:
		return float(r.position.y)
	var sb := ce.get_theme_stylebox("normal")
	var top := sb.get_margin(SIDE_TOP) if sb else 0.0
	var idx := ce.get_visible_line_count_in_range(0, line) - 1
	var y := top + (idx - ce.get_v_scroll()) * ce.get_line_height()
	if y < -ce.get_line_height() or y > size.y:
		return NAN
	return y


func _expand_tabs(s: String, start_vcol := 0) -> String:
	if s.find("\t") < 0:
		return s
	var tab := ce.get_tab_size()
	var out := ""
	var v := start_vcol
	for ch in s:
		if ch == "\t":
			var n := tab - (v % tab)
			out += " ".repeat(n)
			v += n
		else:
			out += ch
			v += 1
	return out


func _vcol(s: String, col: int) -> int:
	return _expand_tabs(s.substr(0, col)).length()


## x of a column of a buffer line.
func _x_at(line: int, col: int) -> float:
	var text := ce.get_line(line)
	col = clampi(col, 0, text.length())
	if col < text.length():
		var r := ce.get_rect_at_line_column(line, col)
		if r.position.x >= 0 and r.size.y > 0:
			return float(r.position.x)
	return _text_left() + _font().get_string_size(_expand_tabs(text.substr(0, col)), HORIZONTAL_ALIGNMENT_LEFT, -1, _fs()).x


func _baseline(y: float) -> float:
	var f := _font()
	var fs := _fs()
	var lh := float(ce.get_line_height())
	return y + (lh - (f.get_ascent(fs) + f.get_descent(fs))) * 0.5 + f.get_ascent(fs)


## The editor's background: the script editor paints it with the "normal" stylebox.
func _editor_bg() -> Color:
	var sb := ce.get_theme_stylebox("normal")
	if sb is StyleBoxFlat:
		return Color((sb as StyleBoxFlat).bg_color, 1.0)
	var c := ce.get_theme_color("background_color")
	return Color(c, 1.0) if c.a > 0.0 else Color(0.12, 0.12, 0.14)


func _bg_for_line(line: int) -> Color:
	var bg := _editor_bg()
	if ce.highlight_current_line and line == ce.get_caret_line():
		var cl := ce.get_theme_color("current_line_color")
		bg = bg.blend(cl)
	return Color(bg, 1.0)


func _text_w(s: String) -> float:
	return _font().get_string_size(s, HORIZONTAL_ALIGNMENT_LEFT, -1, _fs()).x


# --- drawing --------------------------------------------------------------------

func _draw() -> void:
	if view.is_empty() or ce == null:
		return
	var font_color := ce.get_theme_color("font_color")
	var ghost := Color(font_color, ghost_alpha)
	match view.kind:
		"inline":
			_draw_inline(view, ghost, font_color)
		"block":
			_draw_block(view.line, view.new_lines, ghost)
			_hint_after_block(view.line, view.new_lines, "Tab")
		"diff":
			_draw_diff(view, font_color)
		"jump":
			_draw_jump(view.jump_line)


func _draw_inline(v: Dictionary, ghost: Color, font_color: Color) -> void:
	var line: int = v.ins_line
	var col: int = v.ins_col
	var y := _line_y(line)
	if is_nan(y):
		return
	var text := ce.get_line(line)
	var lh := float(ce.get_line_height())
	var x := _x_at(line, col)
	var first: String = v.ins_first
	var rest_lines: PackedStringArray = v.ins_rest
	var tail := text.substr(col)
	var vc := _vcol(text, col)
	var first_exp := _expand_tabs(first, vc)
	var bl := _baseline(y)
	var f := _font()
	var fs := _fs()
	# Mask the rest of the line, then draw ghost + shifted tail.
	if not tail.is_empty():
		draw_rect(Rect2(x + 1, y, _view_right() - x - 1, lh), _bg_for_line(line))
	draw_string(f, Vector2(x, bl), first_exp, HORIZONTAL_ALIGNMENT_LEFT, -1, fs, ghost)
	var x_after := x + _text_w(first_exp)
	if rest_lines.is_empty():
		if not tail.is_empty():
			draw_string(f, Vector2(x_after, bl), _expand_tabs(tail, vc + first_exp.length()), HORIZONTAL_ALIGNMENT_LEFT, -1, fs, font_color)
		_hint(Vector2(x_after + (_text_w(_expand_tabs(tail)) if not tail.is_empty() else 0.0) + _char_w(), y), "Tab")
	else:
		# Multi-line insertion: the tail moves to the end of the last new line.
		var block := rest_lines.duplicate()
		_draw_block(line + 1, block, ghost, tail)
		_hint_after_block(line + 1, block, "Tab", tail)


func _draw_block(at_line: int, lines: PackedStringArray, ghost: Color, tail := "") -> void:
	var lh := float(ce.get_line_height())
	var y0: float
	if at_line < ce.get_line_count():
		y0 = _line_y(at_line)
	else:
		y0 = _line_y(at_line - 1)
		if not is_nan(y0):
			y0 += lh
	if is_nan(y0):
		return
	var f := _font()
	var fs := _fs()
	var left := _text_left()
	var w := 0.0
	for l in lines:
		w = maxf(w, _text_w(_expand_tabs(l)))
	var right := _view_right()
	var bg := _editor_bg()
	draw_rect(Rect2(left - 2, y0, right - left + 2, lh * lines.size()), bg)
	draw_rect(Rect2(left - 3, y0, 2, lh * lines.size()), Color(ghost, ghost.a * 0.8))
	var font_color := ce.get_theme_color("font_color")
	for i in lines.size():
		var y := y0 + i * lh
		var s := _expand_tabs(lines[i])
		draw_string(f, Vector2(left, _baseline(y)), s, HORIZONTAL_ALIGNMENT_LEFT, -1, fs, ghost)
		if i == lines.size() - 1 and not tail.is_empty():
			draw_string(f, Vector2(left + _text_w(s), _baseline(y)), _expand_tabs(tail, s.length()), HORIZONTAL_ALIGNMENT_LEFT, -1, fs, font_color)


func _hint_after_block(at_line: int, lines: PackedStringArray, label: String, tail := "") -> void:
	if lines.is_empty():
		return
	var lh := float(ce.get_line_height())
	var y0 := _line_y(mini(at_line, ce.get_line_count() - 1))
	if is_nan(y0):
		return
	if at_line >= ce.get_line_count():
		y0 += lh
	var last := _expand_tabs(lines[-1]) + _expand_tabs(tail)
	_hint(Vector2(_text_left() + _text_w(last) + _char_w(), y0 + (lines.size() - 1) * lh), label)


func _draw_diff(v: Dictionary, font_color: Color) -> void:
	var line0: int = v.line
	var old_lines: PackedStringArray = v.old_lines
	var new_lines: PackedStringArray = v.new_lines
	var lh := float(ce.get_line_height())
	var f := _font()
	var fs := _fs()
	# Red highlight over removed text in the buffer.
	var old_text := "\n".join(old_lines)
	var new_text := "\n".join(new_lines)
	var wr: Dictionary = v.ranges
	for r in wr.del:
		_highlight_text_range(line0, old_lines, r.x, r.y, DEL_BG)
	var max_right := 0.0
	var y_top := NAN
	for i in old_lines.size():
		var y := _line_y(line0 + i)
		if is_nan(y):
			continue
		if is_nan(y_top):
			y_top = y
		max_right = maxf(max_right, _x_at(line0 + i, old_lines[i].length()))
	if is_nan(y_top):
		return
	if wr.ins.is_empty():
		# Pure deletion: the highlight says it all.
		_hint(Vector2(max_right + _char_w() * 2, y_top), "Tab")
		return
	# Box with the new version.
	var exp_lines := PackedStringArray()
	var w := 0.0
	for l in new_lines:
		var e := _expand_tabs(l)
		exp_lines.append(e)
		w = maxf(w, _text_w(e))
	var pad := 6.0
	var box_w := w + pad * 2
	var box_h := lh * new_lines.size() + 4
	var bx := max_right + _char_w() * 3
	var by := y_top
	if bx + box_w > _view_right():
		# No room on the right: put it under the changed lines.
		bx = maxf(_text_left(), _view_right() - box_w - 4)
		var last_y := _line_y(line0 + old_lines.size() - 1)
		by = (last_y if not is_nan(last_y) else y_top) + lh + 2
	by = clampf(by, 0, maxf(0, size.y - box_h))
	var bg := _editor_bg().lightened(0.06)
	draw_rect(Rect2(bx, by, box_w, box_h), bg)
	draw_rect(Rect2(bx, by, box_w, box_h), BOX_BORDER, false, 1.0)
	# Green highlight over added text.
	var starts := PackedInt32Array()
	var acc := 0
	for l in new_lines:
		starts.append(acc)
		acc += l.length() + 1
	for r in wr.ins:
		for i in new_lines.size():
			var ls: int = starts[i]
			var le: int = ls + new_lines[i].length()
			var a := maxi(r.x, ls)
			var b := mini(r.y, le)
			if a < b or (a == b and r.x <= ls and r.y > le):
				var xa := _text_w(_expand_tabs(new_lines[i].substr(0, a - ls)))
				var xb := _text_w(_expand_tabs(new_lines[i].substr(0, b - ls)))
				if b <= a:
					xb = xa + _char_w() * 0.5
				draw_rect(Rect2(bx + pad + xa, by + 2 + i * lh, xb - xa, lh), ADD_BG)
	for i in exp_lines.size():
		draw_string(f, Vector2(bx + pad, _baseline(by + 2 + i * lh)), exp_lines[i], HORIZONTAL_ALIGNMENT_LEFT, -1, fs, font_color)
	_hint(Vector2(bx + box_w + 4, by), "Tab")


## Highlights the character range [from, to) of "\n".join(lines) where lines start at line0.
func _highlight_text_range(line0: int, lines: PackedStringArray, from: int, to: int, color: Color) -> void:
	var lh := float(ce.get_line_height())
	var acc := 0
	for i in lines.size():
		var ls := acc
		var le := acc + lines[i].length()
		acc = le + 1
		var a := maxi(from, ls)
		var b := mini(to, le)
		var whole_newline := from <= le and to > le  # the line break itself is removed
		if a > b or (a == b and not whole_newline):
			continue
		var y := _line_y(line0 + i)
		if is_nan(y):
			continue
		var xa := _x_at(line0 + i, a - ls)
		var xb := _x_at(line0 + i, b - ls)
		if whole_newline:
			xb += _char_w() * 0.6
			if a == ls and b == le:
				# The whole line goes: mark the full row so empty lines show too.
				xa = minf(xa, _text_left())
				xb = maxf(xb, _text_left() + _char_w() * 40)
		draw_rect(Rect2(xa, y, maxf(xb - xa, 2.0), lh), color)


func _draw_jump(target: int) -> void:
	var first := ce.get_first_visible_line()
	var last := ce.get_last_full_visible_line()
	var lh := float(ce.get_line_height())
	if target >= first and target <= last:
		var y := _line_y(target)
		if is_nan(y):
			return
		var x := _x_at(target, ce.get_line(target).length()) + _char_w() * 2
		draw_rect(Rect2(_text_left() - 3, y, 2, lh), PILL_BG)
		_hint(Vector2(x, y), "⇥ Tab to jump here", true)
	else:
		var up := target < first
		var label := ("↑" if up else "↓") + " Tab to jump to line %d" % (target + 1)
		var w := _pill_size(label).x
		var x := (_text_left() + _view_right()) * 0.5 - w * 0.5
		var y := 4.0 if up else size.y - lh - 6.0
		var hs := ce.get_h_scroll_bar()
		if not up and hs and hs.visible:
			y -= hs.size.y
		_hint(Vector2(x, y), label, true)


func _pill_size(label: String) -> Vector2:
	var fs := maxi(8, int(_fs() * 0.8))
	var s := _font().get_string_size(label, HORIZONTAL_ALIGNMENT_LEFT, -1, fs)
	return Vector2(s.x + 10, ce.get_line_height() - 2)


func _hint(pos: Vector2, label: String, force := false) -> void:
	if not show_hints and not force:
		return
	var fs := maxi(8, int(_fs() * 0.8))
	var f := _font()
	var sz := _pill_size(label)
	var r := Rect2(pos + Vector2(0, 1), sz)
	if r.end.x > _view_right():
		r.position.x = maxf(_text_left(), _view_right() - sz.x - 2)
	var sb := StyleBoxFlat.new()
	sb.bg_color = PILL_BG
	sb.set_corner_radius_all(4)
	draw_style_box(sb, r)
	var bl := r.position.y + (r.size.y - (f.get_ascent(fs) + f.get_descent(fs))) * 0.5 + f.get_ascent(fs)
	draw_string(f, Vector2(r.position.x + 5, bl), label, HORIZONTAL_ALIGNMENT_LEFT, -1, fs, Color.WHITE)
