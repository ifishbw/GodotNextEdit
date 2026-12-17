@tool
extends Node
## Streaming completion client for Ollama (/api/generate, raw), OpenAI-compatible
## servers (/v1/completions: llama-server, vLLM, LM Studio...) and the Claude
## Messages API (/v1/messages).
## One request at a time: starting a new one drops the connection of the old one,
## which makes the server stop generating it.

signal partial(id: int, text: String)
signal finished(id: int, text: String, info: Dictionary)
signal failed(id: int, message: String)

enum Backend { OLLAMA, OPENAI, ANTHROPIC }

const ANTHROPIC_VERSION := "2026-10-21"
const THINKING := ["off", "low", "medium", "high"]

var settings

var _http: HTTPClient
var _id := 0
var _phase := 0  # 0 idle, 1 connecting, 2 waiting for response, 3 reading body
var _path := ""
var _headers := PackedStringArray()
var _body := ""
var _backend := Backend.OLLAMA
var _started_ms := 0
var _first_token_ms := 0
var _buf := PackedByteArray()
var _text := ""
var _info := {}
var _status_code := 0
var _err_body := ""
var _ant_token := ""
var _ant_token_ms := 0
var _ant_installed = null  # whether the `ant` CLI is on PATH; checked once


func _ready() -> void:
	set_process(false)


func is_busy() -> bool:
	return _phase != 0


func cancel() -> void:
	if _http != null:
		_http.close()
	_http = null
	_phase = 0
	set_process(false)


## Credentials for the Claude API: the setting, then ANTHROPIC_API_KEY, then the
## `ant auth login` sign-in. Returns a header line, or "" when there are none.
func anthropic_auth_header() -> String:
	var key: String = str(settings.get_value("server/anthropic_api_key")).strip_edges()
	if key.is_empty():
		key = OS.get_environment("ANTHROPIC_API_KEY").strip_edges()
	if not key.is_empty():
		return "x-api-key: " + key
	# The CLI's tokens are short-lived; ask again every 10 minutes.
	if _ant_installed == null:
		var where := "where" if OS.get_name() == "Windows" else "which"
		_ant_installed = OS.execute(where, ["ant"], []) == 0
	if not _ant_installed:
		return ""
	if _ant_token.is_empty() or Time.get_ticks_msec() - _ant_token_ms > 600000:
		var out := []
		if OS.execute("ant", ["auth", "print-credentials", "--access-token"], out) == 0 and not out.is_empty():
			_ant_token = str(out[0]).strip_edges()
			_ant_token_ms = Time.get_ticks_msec()
	return "" if _ant_token.is_empty() else "Authorization: Bearer " + _ant_token


## The request body for the Claude Messages API.
func anthropic_payload(claude: Dictionary, max_tokens: int) -> Dictionary:
	var model: String = settings.get_value("server/model")
	var payload := {
		model = model, max_tokens = max_tokens, stream = true,
		system = [{type = "text", text = claude.system}],
		messages = [{role = "user", content = [
			# Cached: the instructions and the context files change rarely.
			{type = "text", text = claude.stable, cache_control = {type = "ephemeral"}},
			{type = "text", text = claude.volatile},
		]}],
	}
	var thinking: String = THINKING[clampi(int(settings.get_value("server/claude_thinking")), 0, 3)]
	if thinking == "off":
		payload.thinking = {type = "disabled"}
	else:
		payload.thinking = {type = "adaptive"}
		payload.output_config = {effort = thinking}
		payload.max_tokens = max_tokens + 4096  # thinking counts toward max_tokens
	return payload


## Starts a request for `req` (from Context.build); returns its id.
func start(req: Dictionary, max_tokens: int, stop: Array) -> int:
	var prompt: String = req.prompt
	cancel()
	_id += 1
	_backend = settings.get_value("server/backend")
	var url: String = str(settings.get_value("server/url")).strip_edges().trim_suffix("/")
	var model: String = settings.get_value("server/model")
	var parsed := _parse_url(url)
	var base_path: String = parsed.path
	_headers = PackedStringArray(["Content-Type: application/json", "Accept: application/x-ndjson, text/event-stream"])
	var key: String = settings.get_value("server/api_key")
	if not key.is_empty() and _backend != Backend.ANTHROPIC:
		_headers.append("Authorization: Bearer " + key)
	var payload := {}
	if _backend == Backend.ANTHROPIC:
		_path = base_path + "/v1/messages"
		var auth := anthropic_auth_header()
		if auth.is_empty():
			var id := _id
			failed.emit.call_deferred(id, "No Claude API credentials. Either:\n- Editor Settings > Next Edit > Server > Anthropic Api Key\n- the ANTHROPIC_API_KEY environment variable\n- run: ant auth login")
			return id
		_headers.append(auth)
		_headers.append("anthropic-version: " + ANTHROPIC_VERSION)
		payload = anthropic_payload(req.claude, max_tokens)
	elif _backend == Backend.OLLAMA:
		_path = base_path + "/api/generate"
		payload = {
			model = model, prompt = prompt, raw = true, stream = true,
			keep_alive = settings.get_value("server/keep_alive"),
			options = {
				temperature = 0.0, num_predict = max_tokens, stop = stop,
				num_ctx = settings.get_value("server/context_tokens"),
			},
		}
	else:
		_path = (base_path if base_path.ends_with("/v1") else base_path + "/v1") + "/completions"
		payload = {
			model = model, prompt = prompt, max_tokens = max_tokens, temperature = 0.0,
			stop = stop, stream = true, cache_prompt = true,
		}
	_body = JSON.stringify(payload)
	_text = ""
	_buf = PackedByteArray()
	_info = {}
	_status_code = 0
	_err_body = ""
	_started_ms = Time.get_ticks_msec()
	_first_token_ms = 0
	_http = HTTPClient.new()
	var tls: TLSOptions = TLSOptions.client() if parsed.tls else null
	var err := _http.connect_to_host(parsed.host, parsed.port, tls)
	if err != OK:
		var id := _id
		_http = null
		failed.emit.call_deferred(id, "Cannot connect to %s (error %d)" % [url, err])
		return id
	_phase = 1
	set_process(true)
	return _id


func _process(_delta: float) -> void:
	if _http == null:
		set_process(false)
		return
	var timeout_ms: int = settings.get_value("server/timeout_ms")
	if Time.get_ticks_msec() - _started_ms > timeout_ms:
		_fail("Timed out after %d ms" % timeout_ms)
		return
	# Several polls per frame keep latency low when the editor redraws slowly.
	for _i in 8:
		if _http == null:
			return
		_http.poll()
		var st := _http.get_status()
		match st:
			HTTPClient.STATUS_RESOLVING, HTTPClient.STATUS_CONNECTING, HTTPClient.STATUS_REQUESTING:
				return
			HTTPClient.STATUS_CONNECTED:
				if _phase == 1:
					var err := _http.request(HTTPClient.METHOD_POST, _path, _headers, _body)
					if err != OK:
						_fail("Request failed (error %d)" % err)
						return
					_phase = 2
				elif _phase == 3 or _phase == 2:
					_finish()
					return
			HTTPClient.STATUS_BODY:
				if _phase == 2:
					_phase = 3
					_status_code = _http.get_response_code()
				var chunk := _http.read_response_body_chunk()
				if chunk.is_empty():
					return
				_on_chunk(chunk)
			HTTPClient.STATUS_DISCONNECTED:
				if _phase == 3:
					_finish()
				else:
					_fail("Disconnected from server")
				return
			_:
				_fail(_status_name(st))
				return


func _on_chunk(chunk: PackedByteArray) -> void:
	if _status_code >= 400:
		_err_body += chunk.get_string_from_utf8()
		return
	_buf.append_array(chunk)
	var changed := false
	while true:
		var nl := _buf.find(10)
		if nl < 0:
			break
		var line := _buf.slice(0, nl).get_string_from_utf8().strip_edges()
		_buf = _buf.slice(nl + 1)
		if line.is_empty():
			continue
		if _backend != Backend.OLLAMA:
			if not line.begins_with("data:"):
				continue
			line = line.substr(5).strip_edges()
			if line == "[DONE]":
				continue
		var data = JSON.parse_string(line)
		if typeof(data) != TYPE_DICTIONARY:
			continue
		if data.has("error"):
			_err_body = str(data.error)
			continue
		var piece := ""
		if _backend == Backend.ANTHROPIC:
			match str(data.get("type", "")):
				"message_start":
					var u: Dictionary = data.get("message", {}).get("usage", {})
					_info.prompt_eval_count = int(u.get("input_tokens", 0)) + int(u.get("cache_read_input_tokens", 0)) \
						+ int(u.get("cache_creation_input_tokens", 0))
					_info.input_tokens = int(u.get("input_tokens", 0))
					_info.cache_read = int(u.get("cache_read_input_tokens", 0))
					_info.cache_write = int(u.get("cache_creation_input_tokens", 0))
				"content_block_delta":
					var d: Dictionary = data.get("delta", {})
					if d.get("type", "") == "text_delta":
						piece = str(d.get("text", ""))
				"message_delta":
					var sr = data.get("delta", {}).get("stop_reason")
					if sr != null:
						# Same meaning as Ollama's done_reason "length".
						_info.done_reason = "length" if sr == "max_tokens" else str(sr)
					_info.eval_count = int(data.get("usage", {}).get("output_tokens", 0))
				"error":
					_err_body = str(data.get("error", data))
		elif _backend == Backend.OLLAMA:
			piece = str(data.get("response", ""))
			if data.get("done", false):
				_info = {
					done_reason = data.get("done_reason", ""),
					eval_count = data.get("eval_count", 0),
					prompt_eval_count = data.get("prompt_eval_count", 0),
				}
		else:
			var choices = data.get("choices", [])
			if choices is Array and not choices.is_empty():
				piece = str(choices[0].get("text", ""))
				var fr = choices[0].get("finish_reason")
				if fr != null:
					_info.done_reason = str(fr)
			if data.has("usage") and data.usage is Dictionary:
				_info.eval_count = data.usage.get("completion_tokens", 0)
				_info.prompt_eval_count = data.usage.get("prompt_tokens", 0)
		if not piece.is_empty():
			if _first_token_ms == 0:
				_first_token_ms = Time.get_ticks_msec()
			_text += piece
			changed = true
	if changed:
		partial.emit(_id, _output())


## The text so far; for chat models without code fences or a cursor marker.
func _output() -> String:
	if _backend != Backend.ANTHROPIC:
		return _text
	var t := _text.replace("<|cursor|>", "")
	if t.begins_with("```"):
		var nl := t.find("\n")
		t = "" if nl < 0 else t.substr(nl + 1)
	var fence := t.rfind("\n```")
	if fence >= 0 and t.substr(fence + 4).strip_edges().is_empty():
		t = t.substr(0, fence + 1)
	return t


func _finish() -> void:
	var id := _id
	var text := _output()
	var info := _info.duplicate()
	info.total_ms = Time.get_ticks_msec() - _started_ms
	info.first_token_ms = (_first_token_ms - _started_ms) if _first_token_ms > 0 else -1
	var code := _status_code
	var err_body := _err_body
	cancel()
	if code >= 400 or not err_body.is_empty():
		if code == 401:
			_ant_token = ""  # a CLI token may have expired; fetch a new one next time
		# Prefer the API's own message ("Your credit balance is too low...") over raw JSON.
		var msg := err_body.strip_edges()
		var parsed = JSON.parse_string(msg)
		if parsed is Dictionary and parsed.get("error") is Dictionary and parsed.error.has("message"):
			msg = str(parsed.error.message)
		failed.emit(id, "HTTP %d: %s" % [code, msg.left(300)])
		return
	if str(info.get("done_reason", "")) == "refusal":
		text = ""
	finished.emit(id, text, info)


func _fail(msg: String) -> void:
	var id := _id
	cancel()
	failed.emit(id, msg)


static func _parse_url(url: String) -> Dictionary:
	var tls := url.begins_with("https://")
	var rest := url.trim_prefix("https://").trim_prefix("http://")
	var slash := rest.find("/")
	var hostport := rest if slash < 0 else rest.substr(0, slash)
	var path := "" if slash < 0 else rest.substr(slash)
	var host := hostport
	var port := 443 if tls else 80
	var colon := hostport.rfind(":")
	if colon > 0 and not hostport.ends_with("]"):
		host = hostport.substr(0, colon)
		port = hostport.substr(colon + 1).to_int()
	return {tls = tls, host = host, port = port, path = path.trim_suffix("/")}


static func _status_name(st: int) -> String:
	match st:
		HTTPClient.STATUS_CANT_RESOLVE:
			return "Cannot resolve host"
		HTTPClient.STATUS_CANT_CONNECT:
			return "Cannot connect to server (is Ollama running?)"
		HTTPClient.STATUS_CONNECTION_ERROR:
			return "Connection error"
		HTTPClient.STATUS_TLS_HANDSHAKE_ERROR:
			return "TLS handshake error"
	return "HTTP status %d" % st
