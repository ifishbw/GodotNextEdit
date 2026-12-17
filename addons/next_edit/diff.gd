@tool
extends RefCounted
## Line and word diff helpers used by the next-edit plugin.
##
## A hunk is a Dictionary:
##   old_start: int                 index of the first replaced line in the old lines
##   old_count: int                 number of old lines replaced (0 = pure insertion)
##   new_lines: PackedStringArray   replacement lines


## Line diff of `a` -> `b`. Returns an Array of hunks ordered by old_start.
static func diff_lines(a: PackedStringArray, b: PackedStringArray) -> Array:
	var hunks: Array = []
	var n := a.size()
	var m := b.size()
	var pre := 0
	while pre < n and pre < m and a[pre] == b[pre]:
		pre += 1
	var suf := 0
	while suf < n - pre and suf < m - pre and a[n - 1 - suf] == b[m - 1 - suf]:
		suf += 1
	var am := a.slice(pre, n - suf)
	var bm := b.slice(pre, m - suf)
	var N := am.size()
	var M := bm.size()
	if N == 0 and M == 0:
		return hunks
	if N == 0 or M == 0 or N * M > 160000:
		hunks.append({old_start = pre, old_count = N, new_lines = bm})
		return hunks
	var W := M + 1
	var dp := PackedInt32Array()
	dp.resize((N + 1) * W)
	for i in range(N - 1, -1, -1):
		for j in range(M - 1, -1, -1):
			if am[i] == bm[j]:
				dp[i * W + j] = dp[(i + 1) * W + j + 1] + 1
			else:
				dp[i * W + j] = maxi(dp[(i + 1) * W + j], dp[i * W + j + 1])
	var i := 0
	var j := 0
	var open := false
	var c_start := 0
	var c_count := 0
	var c_new := PackedStringArray()
	while i < N or j < M:
		if i < N and j < M and am[i] == bm[j]:
			if open:
				hunks.append({old_start = c_start, old_count = c_count, new_lines = c_new})
				open = false
			i += 1
			j += 1
			continue
		if not open:
			open = true
			c_start = pre + i
			c_count = 0
			c_new = PackedStringArray()
		if i < N and (j >= M or dp[(i + 1) * W + j] >= dp[i * W + j + 1]):
			c_count += 1
			i += 1
		else:
			c_new.append(bm[j])
			j += 1
	if open:
		hunks.append({old_start = c_start, old_count = c_count, new_lines = c_new})
	return hunks


## Merges hunks separated by at most `gap` unchanged lines. `a` is the old lines.
static func merge_close(hunks: Array, a: PackedStringArray, gap: int) -> Array:
	if hunks.size() < 2:
		return hunks
	var out: Array = [hunks[0].duplicate(true)]
	for k in range(1, hunks.size()):
		var h: Dictionary = hunks[k]
		var last: Dictionary = out[-1]
		var last_end: int = last.old_start + last.old_count
		if h.old_start - last_end <= gap:
			var nl: PackedStringArray = last.new_lines
			for x in range(last_end, h.old_start):
				nl.append(a[x])
			nl.append_array(h.new_lines)
			last.new_lines = nl
			last.old_count = h.old_start + h.old_count - last.old_start
		else:
			out.append(h.duplicate(true))
	return out


## Applies hunks (relative to `a`) and returns the new lines.
static func apply_hunks(a: PackedStringArray, hunks: Array) -> PackedStringArray:
	var out := PackedStringArray()
	var pos := 0
	for h in hunks:
		for x in range(pos, h.old_start):
			out.append(a[x])
		out.append_array(h.new_lines)
		pos = h.old_start + h.old_count
	for x in range(pos, a.size()):
		out.append(a[x])
	return out


## Size of a set of hunks, in changed characters (used to tell whether typing
## moved the buffer toward the prediction).
static func hunks_cost(a: PackedStringArray, hunks: Array) -> int:
	var cost := 0
	for h in hunks:
		var old_text := "\n".join(a.slice(h.old_start, h.old_start + h.old_count))
		var new_text := "\n".join(h.new_lines)
		var c := common_affixes(old_text, new_text)
		cost += old_text.length() - c.x - c.y + new_text.length() - c.x - c.y
		if h.old_count == 0:
			cost += 1
	return cost


## Returns Vector2i(common_prefix_len, common_suffix_len) of two strings, not overlapping.
static func common_affixes(s: String, t: String) -> Vector2i:
	var n := mini(s.length(), t.length())
	var p := 0
	while p < n and s.unicode_at(p) == t.unicode_at(p):
		p += 1
	var q := 0
	while q < n - p and s.unicode_at(s.length() - 1 - q) == t.unicode_at(t.length() - 1 - q):
		q += 1
	return Vector2i(p, q)


static var _tok_re: RegEx

static func _tokens(s: String) -> PackedStringArray:
	if _tok_re == null:
		_tok_re = RegEx.create_from_string("\\w+|\\s+|[^\\w\\s]")
	var out := PackedStringArray()
	for m in _tok_re.search_all(s):
		out.append(m.get_string())
	return out


## Word-level diff of two texts. Returns {del = [Vector2i(from, to)...] in `s`,
## ins = [Vector2i(from, to)...] in `t`} as character ranges.
static func word_ranges(s: String, t: String) -> Dictionary:
	var dels: Array = []
	var ins: Array = []
	var aff := common_affixes(s, t)
	var s_mid := s.substr(aff.x, s.length() - aff.x - aff.y)
	var t_mid := t.substr(aff.x, t.length() - aff.x - aff.y)
	if s_mid.is_empty() and t_mid.is_empty():
		return {del = dels, ins = ins}
	var a := _tokens(s_mid)
	var b := _tokens(t_mid)
	var N := a.size()
	var M := b.size()
	if N == 0 or M == 0 or N * M > 90000:
		if not s_mid.is_empty():
			dels.append(Vector2i(aff.x, aff.x + s_mid.length()))
		if not t_mid.is_empty():
			ins.append(Vector2i(aff.x, aff.x + t_mid.length()))
		return {del = dels, ins = ins}
	var W := M + 1
	var dp := PackedInt32Array()
	dp.resize((N + 1) * W)
	for i in range(N - 1, -1, -1):
		for j in range(M - 1, -1, -1):
			if a[i] == b[j]:
				dp[i * W + j] = dp[(i + 1) * W + j + 1] + 1
			else:
				dp[i * W + j] = maxi(dp[(i + 1) * W + j], dp[i * W + j + 1])
	var i := 0
	var j := 0
	var si := aff.x
	var tj := aff.x
	while i < N or j < M:
		if i < N and j < M and a[i] == b[j]:
			si += a[i].length()
			tj += b[j].length()
			i += 1
			j += 1
		elif i < N and (j >= M or dp[(i + 1) * W + j] >= dp[i * W + j + 1]):
			_push_range(dels, si, si + a[i].length())
			si += a[i].length()
			i += 1
		else:
			_push_range(ins, tj, tj + b[j].length())
			tj += b[j].length()
			j += 1
	return {del = dels, ins = ins}


static func _push_range(arr: Array, from: int, to: int) -> void:
	if not arr.is_empty() and arr[-1].y == from:
		arr[-1] = Vector2i(arr[-1].x, to)
	else:
		arr.append(Vector2i(from, to))
