extends Node
## Autoload as GameGrowth. Call configure() after the game's analytics opt-in.

signal configuration_changed
signal session_checkpoint(payload: Dictionary, active: bool)

const SAVE_PATH := "user://game_growth.json"
const QUEUE_LIMIT := 500
const HISTORY_SECONDS := 30 * 86400
const SESSION_CHECKPOINT_SECONDS := 10.0
const EVENT_KINDS := ["session_start", "session_end", "tutorial_start", "tutorial_complete",
	"progression"]

var external_session_end_delivery := false

var _endpoint := ""
var _log_endpoint := ""
var _config_request: HTTPRequest
var _remote_values: Dictionary = {}
var _assignments: Dictionary = {}
var _sent_exposures: Dictionary = {}
var _key := ""
var _web := false
var _platform := ""
var _session_id := ""
var _session_started_ms := 0
var _session_started_at := 0
var _session_end: Dictionary = {}
var _session_timer: Timer
var _build := ""
var _device := ""
var _country := ""
var _language := ""
var _os := ""
var _browser := ""
var _source := ""
var _campaign := ""
var _player_id := ""
var _queue: Array[Dictionary] = []
var _request: HTTPRequest
var _retry: Timer
var _sending := false
var _retry_seconds := 1.0


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	_request = HTTPRequest.new()
	_request.timeout = 15.0
	_request.max_redirects = 0
	add_child(_request)
	_request.request_completed.connect(_completed)
	_config_request = HTTPRequest.new()
	_config_request.timeout = 5.0
	_config_request.max_redirects = 0
	add_child(_config_request)
	_config_request.request_completed.connect(_received_config)
	_retry = Timer.new()
	_retry.one_shot = true
	add_child(_retry)
	_retry.timeout.connect(_flush)
	_session_timer = Timer.new()
	_session_timer.wait_time = SESSION_CHECKPOINT_SECONDS
	add_child(_session_timer)
	_session_timer.timeout.connect(_checkpoint_session)


## Call after consent, then begin_session() once the player reaches the game.
## android_referrer is the decoded Play Install Referrer query string, if available.
## player_id may be a server-issued opaque ID shared with your payment backend.
## country is an optional two-letter country code from your game or backend.
func configure(dsn: String, build: String, android_referrer := "", player_id := "", country := "") -> bool:
	if not _endpoint.is_empty():
		return false
	_web = OS.has_feature("web")
	if not _web and OS.get_name() != "Android":
		return false
	_platform = "web" if _web else "android"
	var parser := RegEx.create_from_string("^(https?)://([A-Fa-f0-9]{32})@([^/?#]+)((?:/[^?#]*)?)/([0-9]+)/?$")
	var parsed := parser.search(dsn)
	if parsed == null:
		return false
	_key = parsed.get_string(2)
	_endpoint = "%s://%s%s/api/projects/%s/plugins/game-growth" % [
		parsed.get_string(1), parsed.get_string(3), parsed.get_string(4), parsed.get_string(5)
	]
	_log_endpoint = "%s://%s%s/api/%s/envelope/?sentry_key=%s&sentry_version=7" % [
		parsed.get_string(1), parsed.get_string(3), parsed.get_string(4), parsed.get_string(5), _key
	]
	_build = _label(build)
	_os = _label(OS.get_name() + " " + OS.get_version())
	_device = "" if _web else _label(OS.get_model_name())
	_country = country.strip_edges().to_upper()
	_language = _label(OS.get_locale())
	var referrer := android_referrer
	if _web:
		var navigator := JavaScriptBridge.get_interface("navigator")
		if navigator != null and navigator.language is String:
			_language = _label(navigator.language)
		var location = JavaScriptBridge.get_interface("location")
		if location != null:
			referrer = str(location.search).trim_prefix("?")
		var family = JavaScriptBridge.eval(
			"navigator.userAgent.includes('Edg/')?'Edge':navigator.userAgent.includes('Firefox/')?'Firefox':navigator.userAgent.includes('Chrome/')?'Chrome':navigator.userAgent.includes('Safari/')?'Safari':'Other'"
		)
		if family is String:
			_browser = family
	_load_state(_endpoint.sha256_text())
	if not player_id.is_empty():
		_player_id = player_id
	if _player_id.is_empty():
		_player_id = _id()
	var tags := _parse_query(referrer)
	_source = _label(str(tags.get("utm_source", "")))
	_campaign = _label(str(tags.get("utm_campaign", "")))
	_save()
	_flush()
	refresh_configuration()
	return true


func is_configured() -> bool:
	return not _endpoint.is_empty()


func player_id() -> String:
	return _player_id


func session_id() -> String:
	return _session_id


func get_remote_value(key: String, fallback: Variant) -> Variant:
	var value: Variant = _remote_values.get(key, fallback)
	if fallback is int and value is float and absf(value) <= 9007199254740991.0 and value == floorf(value):
		return int(value)
	if fallback is float and value is int:
		return float(value)
	return value if typeof(value) == typeof(fallback) else fallback


## Call only when a resolved value actually affects the player.
func expose(key: String) -> void:
	if _endpoint.is_empty() or not _assignments.has(key):
		return
	var assignment: Dictionary = _assignments[key]
	var experiment := str(assignment.get("experiment_key", ""))
	var variant := str(assignment.get("variant", ""))
	if experiment.is_empty() or _sent_exposures.has(experiment):
		return
	_sent_exposures[experiment] = true
	_enqueue({
		"_route": "/experiments/expose", "player": _player_context(),
		"experiment_key": experiment, "variant": variant,
		"occurred_at": int(Time.get_unix_time_from_system())
	})


func refresh_configuration() -> void:
	if not _endpoint.is_empty():
		_config_request.request(_endpoint + "/config/evaluate", _headers(), HTTPClient.METHOD_POST, JSON.stringify(_player_context()))


func _received_config(result: int, status: int, _response_headers: PackedStringArray, body: PackedByteArray) -> void:
	if result != HTTPRequest.RESULT_SUCCESS or status != 200 or _endpoint.is_empty():
		return
	var configuration = JSON.parse_string(body.get_string_from_utf8())
	if not configuration is Dictionary:
		return
	var values = configuration.get("values")
	var assignments = configuration.get("assignments")
	if values is Dictionary and assignments is Dictionary:
		_remote_values = values
		_assignments = assignments
		configuration_changed.emit()


func _headers() -> PackedStringArray:
	return PackedStringArray(["Content-Type: application/json", "X-Rustrak-Key: " + _key])


func _player_context() -> Dictionary:
	return {"player_id": _player_id, "platform": _platform, "build": _build}


func begin_session() -> void:
	if _endpoint.is_empty() or not _session_id.is_empty():
		return
	_session_id = _id()
	_session_started_ms = Time.get_ticks_msec()
	_session_started_at = int(Time.get_unix_time_from_system())
	var start := _event("session_start", _session_id)
	start["occurred_at"] = _session_started_at
	_session_end = start.duplicate()
	_session_end["kind"] = "session_end"
	_session_end["event_id"] = _id()
	_session_timer.start()
	_enqueue(start)
	session_checkpoint.emit(_session_end, true)


func end_session() -> void:
	if _session_id.is_empty():
		return
	_update_session_end()
	var closed := _session_end
	_session_id = ""
	_session_end = {}
	_session_timer.stop()
	if not external_session_end_delivery:
		_enqueue(closed)
	session_checkpoint.emit(closed, false)


func _update_session_end() -> void:
	var elapsed := maxi(floori((Time.get_ticks_msec() - _session_started_ms) / 1000.0), 0)
	_session_end["occurred_at"] = _session_started_at + elapsed
	_session_end["duration_s"] = mini(elapsed, 86400)


func _checkpoint_session() -> void:
	if _session_end.is_empty():
		return
	_update_session_end()
	if not _web:
		_save()
	session_checkpoint.emit(_session_end, true)


func tutorial_started() -> void:
	_track("tutorial_start")


func tutorial_completed() -> void:
	_track("tutorial_complete")


func progression(status: String, category: String, value: Variant = null,
		result: Variant = null, subcategory: Variant = null, attempt_id := "",
		previous_session := "", attributes := {}) -> void:
	var details: Dictionary = attributes.duplicate()
	details.merge({
		"status": status, "category": category, "value": value,
		"result": result, "subcategory": subcategory,
		"attempt_id": attempt_id if not attempt_id.is_empty() else null,
	}, true)
	_track("progression", details, previous_session)


func level_started(level_id: String, subcategory: Variant = null) -> void:
	progression("START", level_id, null, null, subcategory)


func level_completed(level_id: String, subcategory: Variant = null) -> void:
	progression("COMPLETE", level_id, null, null, subcategory)


func level_failed(level_id: String, subcategory: Variant = null) -> void:
	progression("FAIL", level_id, null, null, subcategory)


## Stops collection and clears local queued data and the generated player ID.
func disable() -> void:
	_endpoint = ""
	_log_endpoint = ""
	_key = ""
	_player_id = ""
	_session_id = ""
	_session_end = {}
	_session_timer.stop()
	_retry.stop()
	_request.cancel_request()
	_config_request.cancel_request()
	_remote_values.clear()
	_assignments.clear()
	_sent_exposures.clear()
	_sending = false
	_queue.clear()
	for path in [SAVE_PATH, SAVE_PATH + ".tmp"]:
		if FileAccess.file_exists(path):
			DirAccess.remove_absolute(ProjectSettings.globalize_path(path))


func _track(kind: String, details := {}, previous_session := "") -> void:
	var session := _session_id if not _session_id.is_empty() else previous_session
	if _endpoint.is_empty() or session.is_empty():
		return
	var payload := _event(kind, session)
	payload.merge(details)
	_enqueue(payload)


func _event(kind: String, session: String) -> Dictionary:
	return {
		"event_id": _id(), "player_id": _player_id, "session_id": session,
		"platform": _platform, "kind": kind, "occurred_at": int(Time.get_unix_time_from_system()),
		"source": _source, "campaign": _campaign, "build": _build,
		"device": _device, "os": _os, "browser": _browser, "country": _country,
		"language": _language, "duration_s": 0
	}


func _enqueue(payload: Dictionary) -> void:
	if _queue.size() >= QUEUE_LIMIT:
		# Preserve the in-flight event until its response arrives.
		_queue.remove_at(1 if _sending else 0)
	_queue.append(payload)
	_save()
	_flush()


func _flush() -> void:
	if _sending or _endpoint.is_empty() or not _retry.is_stopped() or _queue.is_empty():
		return
	var payload: Dictionary = _queue.front().duplicate()
	var route: String = payload.get("_route", "")
	payload.erase("_route")
	var result: Error
	if route == "/experiments/expose":
		payload.erase("occurred_at")
		var endpoint := _endpoint + route + ("/ack" if _web else "")
		result = _request.request(endpoint, _headers(), HTTPClient.METHOD_POST, JSON.stringify(payload))
	else:
		result = _request.request(_log_endpoint, ["Content-Type: text/plain;charset=UTF-8"],
			HTTPClient.METHOD_POST, _gameplay_envelope(payload))

	if result == OK:
		_sending = true
	else:
		_schedule_retry()


func _gameplay_envelope(payload: Dictionary) -> String:
	var attributes := {}
	for name in payload:
		var value: Variant = payload[name]
		var kind: String
		match typeof(value):
			TYPE_STRING: kind = "string"
			TYPE_INT: kind = "integer"
			TYPE_FLOAT:
				if value == floor(value) and abs(value) < 9007199254740992:
					value = int(value)
					kind = "integer"
				else:
					kind = "double"
			TYPE_BOOL: kind = "boolean"
			TYPE_ARRAY: kind = "array"
			TYPE_DICTIONARY: kind = "object"
			_: continue
		attributes[name] = {"type": kind, "value": value}
	attributes["app.platform"] = attributes["platform"]
	attributes["telemetry.source"] = {"type": "string", "value": "gameplay"}
	var event_id := str(payload["event_id"])
	return "\n".join([
		JSON.stringify({"event_id": event_id}),
		JSON.stringify({"type": "log"}),
		JSON.stringify({"items": [{
			"timestamp": payload["occurred_at"], "trace_id": event_id,
			"level": "info", "body": payload["kind"], "attributes": attributes
		}]}),
	])


func _completed(_result: int, status: int, _headers: PackedStringArray, _body: PackedByteArray) -> void:
	_sending = false
	if _endpoint.is_empty() or _queue.is_empty():
		return
	if status == 200 or status == 204 or status == 400:
		_queue.pop_front()
		_retry_seconds = 1.0
		_save()
		call_deferred("_flush")
	else:
		_schedule_retry()


func _schedule_retry() -> void:
	_retry.start(_retry_seconds)
	_retry_seconds = minf(_retry_seconds * 2.0, 60.0)


func _save() -> void:
	if not _web and not _session_end.is_empty():
		_update_session_end()
	var file := FileAccess.open(SAVE_PATH + ".tmp", FileAccess.WRITE)
	if file != null:
		file.store_string(JSON.stringify({
			"scope": _endpoint.sha256_text(), "player_id": _player_id, "queue": _queue,
			"session_end": _session_end if not _web and not external_session_end_delivery else null
		}))
		file.close()
		DirAccess.rename_absolute(ProjectSettings.globalize_path(SAVE_PATH + ".tmp"), ProjectSettings.globalize_path(SAVE_PATH))


func _load_state(scope: String) -> void:
	if not FileAccess.file_exists(SAVE_PATH):
		return
	var state = JSON.parse_string(FileAccess.get_file_as_string(SAVE_PATH))
	if not state is Dictionary or state.get("scope") not in [scope, (_endpoint + "/events").sha256_text()]:
		return
	_player_id = str(state.get("player_id", ""))
	var events = state.get("queue", [])
	var checkpoint = state.get("session_end")
	if not _web and events is Array and checkpoint is Dictionary and checkpoint.get("kind") == "session_end":
		events.append(checkpoint)
	var earliest := int(Time.get_unix_time_from_system()) - HISTORY_SECONDS
	if events is Array:
		for entry in events.slice(-QUEUE_LIMIT):
			if entry is Dictionary and int(entry.get("occurred_at", 0)) >= earliest \
					and (entry.get("kind") in EVENT_KINDS or entry.get("_route") == "/experiments/expose"):
				entry["occurred_at"] = int(entry["occurred_at"])
				if entry.has("duration_s"):
					entry["duration_s"] = int(entry["duration_s"])
				_queue.append(entry)


func _parse_query(query: String) -> Dictionary:
	var tags := {}
	for pair in query.split("&", false):
		var fields := pair.split("=", true, 1)
		if fields.size() == 2:
			tags[fields[0].uri_decode()] = fields[1].replace("+", " ").uri_decode()
	return tags


func _id() -> String:
	return Crypto.new().generate_random_bytes(16).hex_encode()


func _label(value: String) -> String:
	var result := value.strip_edges()
	while result.to_utf8_buffer().size() > 120:
		result = result.left(-1)
	return result
