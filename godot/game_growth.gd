extends Node
## Autoload as GameGrowth. Call configure() after the game's analytics opt-in.

signal configuration_changed
signal session_checkpoint(payload: Dictionary, active: bool)

const SAVE_PATH := "user://game_growth.json"
const CAMPAIGN_KEYS := ["utm_source", "utm_campaign", "utm_content", "utm_medium", "utm_term"]
const QUEUE_LIMIT := 500
const HISTORY_SECONDS := 30 * 86400
const RECEIPT_LIMIT := 32
const RECEIPT_RETRY_MS := 15000
const SESSION_CHECKPOINT_SECONDS := 5.0

var web_session_end_delivery := false

var _endpoint := ""
var _context: Dictionary = {}
var _config_request: HTTPRequest
var _remote_values: Dictionary = {}
var _assignments: Dictionary = {}
var _sent_exposures: Dictionary = {}
var _key := ""
var _web := false
var _android_sdk: Variant
var _unconfirmed := {}
var _receipt_request: HTTPRequest
var _checking: Array = []
var _next_check_ms := 0
var _check_delay_ms := RECEIPT_RETRY_MS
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
	if OS.has_feature("android") and not OS.has_feature("editor"):
		_receipt_request = HTTPRequest.new()
		_receipt_request.timeout = 8.0
		_receipt_request.max_redirects = 0
		add_child(_receipt_request)
		_receipt_request.request_completed.connect(_received_receipts)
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
	_session_timer.ignore_time_scale = true
	_session_timer.wait_time = SESSION_CHECKPOINT_SECONDS
	add_child(_session_timer)
	_session_timer.timeout.connect(_checkpoint_session)


## Call after consent, then begin_session() once the player reaches the game.
## android_referrer is the decoded Play Install Referrer query string, if available.
## player_id may be a server-issued opaque ID shared with your payment backend.
## country is an optional two-letter country code from your game or backend.
func configure(dsn: String, build: String, android_referrer := "", player_id := "", country := "", context := {}) -> bool:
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
	if not _web and Engine.has_singleton("JavaClassWrapper"):
		_android_sdk = Engine.get_singleton("JavaClassWrapper").wrap("io.sentry.Sentry")
	_context = context.duplicate()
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
	var interrupted := _load_state(_endpoint.sha256_text())
	if not player_id.is_empty() and player_id != _player_id:
		_unconfirmed.clear()
		interrupted = {}
		_player_id = player_id
	if _player_id.is_empty():
		_player_id = _id()
	var tags := _parse_query(referrer)
	for key in CAMPAIGN_KEYS:
		if tags.has(key):
			_context[key] = _label(tags[key])
	_campaign = str(_context.get("utm_campaign", ""))
	if _web:
		_source = str(_context.get("utm_source", ""))
		if _source.is_empty():
			_source = str(_context.get("marketing.referrer", ""))
		if _source.is_empty():
			_source = "direct"
	else:
		_source = install_source(str(_context.get("installer", "")))
		if _source == "unknown" and _context.get("package_source") in [3, 4]:
			_source = "package-installer"
	var user := SentryUser.new()
	user.id = _player_id
	user.ip_address = str(_context.get("ip_address", ""))
	SentrySDK.set_user(user)
	if interrupted.is_empty():
		_save()
	else:
		_log_boundary(interrupted)
	_flush()
	refresh_configuration()
	return true


static func install_source(installer: String) -> String:
	match installer:
		"com.android.vending": return "google-play"
		"com.farsitel.bazaar": return "cafebazaar"
		"com.android.shell": return "adb"
		"": return "unknown"
		_: return "package-installer" if installer.ends_with(".packageinstaller") else installer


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
		"player": _player_context(),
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
	start["sentry.environment"] = "production"
	_session_end = start.duplicate()
	_session_end["kind"] = "session_end"
	_session_end["event_id"] = _id()
	_session_timer.start()
	_next_check_ms = 0
	_check_delay_ms = RECEIPT_RETRY_MS
	_log_boundary(start)
	session_checkpoint.emit(_session_end, true)


func _exit_tree() -> void:
	# Android can tear down the SDK before the tree. Save for the next launch
	# if neither the pause notification nor the explicit quit path ran.
	if not _web and not _session_end.is_empty():
		_update_session_end()
		_save()


func _log_boundary(payload: Dictionary) -> void:
	# A flush schedules transport but cannot confirm ingestion (including HTTP 503).
	if not _web:
		if _unconfirmed.size() >= RECEIPT_LIMIT:
			_unconfirmed.erase(_unconfirmed.keys().front())
		_unconfirmed[payload.event_id] = payload
	_save()
	_log(payload)
	_flush_session_logs()


func _flush_session_logs() -> void:
	if _android_sdk != null:
		# Schedule the Android SDK's batch now without waiting for network I/O.
		_android_sdk.flush(0)


func end_session() -> void:
	if _session_id.is_empty():
		return
	_update_session_end()
	var closed := _session_end
	_session_id = ""
	_session_end = {}
	_session_timer.stop()
	if not _web or not web_session_end_delivery:
		_log_boundary(closed)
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
		_check_receipts()
	session_checkpoint.emit(_session_end, true)


func _check_receipts() -> void:
	if _receipt_request == null or _unconfirmed.is_empty() or not _checking.is_empty():
		return
	if Time.get_ticks_msec() < _next_check_ms:
		return
	# Snapshot these IDs so a late response cannot replay a newer session.
	_checking = _unconfirmed.keys()
	var body := {"platform": _platform, "player_id": _player_id, "event_ids": _checking}
	_next_check_ms = Time.get_ticks_msec() + _check_delay_ms
	_check_delay_ms = mini(_check_delay_ms * 2, 300000)
	if _receipt_request.request(_endpoint + "/sessions/receipts", _headers(),
			HTTPClient.METHOD_POST, JSON.stringify(body)) != OK:
		_checking = []


func _received_receipts(result: int, status: int, _headers: PackedStringArray, body: PackedByteArray) -> void:
	var checked := _checking
	_checking = []
	if result != HTTPRequest.RESULT_SUCCESS or status != 200 or checked.is_empty():
		return
	var received = JSON.parse_string(body.get_string_from_utf8())
	if not received is Array:
		return
	var replayed := false
	for event_id in checked:
		if event_id in received:
			_unconfirmed.erase(event_id)
		elif _unconfirmed.has(event_id):
			_log(_unconfirmed[event_id])
			replayed = true
	if replayed:
		_flush_session_logs()
	_save()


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


func tutorial_event(kind: String) -> void:
	if kind in ["tutorial_start", "tutorial_complete", "tutorial_skip"]:
		_track(kind)


func level_started(level_id: String, subcategory: Variant = null) -> void:
	progression("START", level_id, null, null, subcategory)


func level_completed(level_id: String, subcategory: Variant = null) -> void:
	progression("COMPLETE", level_id, null, null, subcategory)


func level_failed(level_id: String, subcategory: Variant = null) -> void:
	progression("FAIL", level_id, null, null, subcategory)


## Stops collection and clears local queued data and the generated player ID.
func disable() -> void:
	_endpoint = ""
	_context.clear()
	SentrySDK.remove_user()
	_key = ""
	_player_id = ""
	_session_id = ""
	_session_end = {}
	_session_timer.stop()
	_android_sdk = null
	if _receipt_request != null:
		_receipt_request.cancel_request()
	_checking = []
	_unconfirmed.clear()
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
	var session := previous_session if not previous_session.is_empty() else _session_id
	if _endpoint.is_empty() or session.is_empty():
		return
	var payload := _event(kind, session)
	payload.merge(details)
	_log(payload)


func _event(kind: String, session: String) -> Dictionary:
	var payload := _context.duplicate()
	payload.merge({
		"event_id": _id(), "player_id": _player_id, "session_id": session,
		"platform": _platform, "kind": kind, "occurred_at": int(Time.get_unix_time_from_system()),
		"source": _source, "campaign": _campaign, "build": _build, "duration_s": 0,
		"app.platform": _platform, "telemetry.source": "gameplay",
	}, true)
	payload.merge({"device": _device, "os": _os, "browser": _browser, "country": _country, "language": _language})
	return payload


func _log(payload: Dictionary) -> void:
	var fields := {}
	for key in payload:
		var value: Variant = payload[key]
		if value != null:
			fields[key] = JSON.stringify(value) if value is Array or value is Dictionary else value
	SentrySDK.logger.info(payload.kind, [], fields)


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
	payload.erase("occurred_at")
	var endpoint := _endpoint + "/experiments/expose" + ("/ack" if _web else "")
	var result := _request.request(endpoint, _headers(), HTTPClient.METHOD_POST, JSON.stringify(payload))
	if result == OK:
		_sending = true
	else:
		_schedule_retry()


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
	var file := FileAccess.open(SAVE_PATH + ".tmp", FileAccess.WRITE)
	if file != null:
		file.store_string(JSON.stringify({
			"scope": _endpoint.sha256_text(), "player_id": _player_id, "queue": _queue,
			"unconfirmed": _unconfirmed.values(), "session_end": _session_end if not _web else null
		}))
		file.close()
		DirAccess.rename_absolute(ProjectSettings.globalize_path(SAVE_PATH + ".tmp"), ProjectSettings.globalize_path(SAVE_PATH))


func _load_state(scope: String) -> Dictionary:
	if not FileAccess.file_exists(SAVE_PATH):
		return {}
	var state = JSON.parse_string(FileAccess.get_file_as_string(SAVE_PATH))
	if not state is Dictionary or state.get("scope") != scope:
		return {}
	_player_id = str(state.get("player_id", ""))
	var events = state.get("queue", [])
	var checkpoint = state.get("session_end")
	var earliest := int(Time.get_unix_time_from_system()) - HISTORY_SECONDS
	if events is Array:
		for entry in events.slice(-QUEUE_LIMIT):
			if entry is Dictionary and int(entry.get("occurred_at", 0)) >= earliest \
					and entry.has("experiment_key"):
				entry["occurred_at"] = int(entry["occurred_at"])
				_queue.append(entry)
	if _web:
		return {}
	var pending = state.get("unconfirmed", [])
	if pending is Array:
		for event in pending.slice(-RECEIPT_LIMIT):
			if _valid_boundary(event, earliest):
				_unconfirmed[event.event_id] = event
	if _valid_boundary(checkpoint, earliest) and checkpoint.kind == "session_end":
		return checkpoint
	return {}


func _valid_boundary(event: Variant, earliest: int) -> bool:
	if not event is Dictionary or event.get("kind") not in ["session_start", "session_end"] \
			or event.get("platform") != _platform or event.get("player_id") != _player_id \
			or not event.get("event_id") is String or not event.get("session_id") is String \
			or int(event.get("occurred_at", 0)) < earliest:
		return false
	# Restore integer attributes after the JSON round trip.
	event["occurred_at"] = int(event.occurred_at)
	event["duration_s"] = int(event.get("duration_s", 0))
	return true


static func campaign_referrer(query: String) -> String:
	var tags := _parse_query(query)
	var pairs: PackedStringArray = []
	for key in CAMPAIGN_KEYS:
		if tags.has(key):
			pairs.append(key + "=" + _label(tags[key]).uri_encode())
	return "&".join(pairs)


static func _parse_query(query: String) -> Dictionary:
	var tags := {}
	for pair in query.split("&", false):
		var fields := pair.split("=", true, 1)
		if fields.size() == 2:
			tags[fields[0].uri_decode()] = fields[1].replace("+", " ").uri_decode()
	return tags


func _id() -> String:
	return Crypto.new().generate_random_bytes(16).hex_encode()


static func _label(value: String) -> String:
	var result := value.left(120).strip_edges()
	while result.to_utf8_buffer().size() > 120:
		result = result.left(-1)
	return result
