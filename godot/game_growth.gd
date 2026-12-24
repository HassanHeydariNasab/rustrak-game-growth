extends Node
## Autoload as GameGrowth. Call configure() after the game's analytics opt-in.

signal configuration_changed
signal session_checkpoint(payload: Dictionary, active: bool)

const SAVE_PATH := "user://game_growth.json"
const TEST_SAVE_PATH := "user://game_growth_test.json"
const CAMPAIGN_KEYS := ["utm_source", "utm_campaign", "utm_content", "utm_medium", "utm_term"]
const QUEUE_LIMIT := 500
const HISTORY_SECONDS := 30 * 86400
const RECEIPT_LIMIT := 32
const RECEIPT_RETRY_MS := 15000
const SESSION_CHECKPOINT_SECONDS := 5.0

var web_session_end_delivery := false

var _endpoint := ""
var _context: Dictionary = {}
var _save_path := SAVE_PATH
var _config_request: HTTPRequest
var _remote_values: Dictionary = {}
var _assignments: Dictionary = {}
var _sent_exposures: Dictionary = {}
var _key := ""
var _web := false
var _android_sdk: Variant
var _unconfirmed := {}
var _receipt_request: HTTPRequest
var _receipt_timer: Timer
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
	_receipt_request = HTTPRequest.new()
	_receipt_request.timeout = 8.0
	_receipt_request.max_redirects = 0
	_receipt_request.body_size_limit = 8192
	add_child(_receipt_request)
	_receipt_request.request_completed.connect(_received_receipts)
	_receipt_timer = Timer.new()
	_receipt_timer.ignore_time_scale = true
	_receipt_timer.wait_time = SESSION_CHECKPOINT_SECONDS
	add_child(_receipt_timer)
	_receipt_timer.timeout.connect(_check_receipts)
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
## configured_player_id may be a server-issued opaque ID shared with your payment backend.
## country is an optional two-letter country code from your game or backend.
func configure(dsn: String, build: String, android_referrer := "", configured_player_id := "", country := "", context := {}) -> bool:
	if not _endpoint.is_empty():
		return false
	_platform = platform_name(OS.get_name(), OS.has_feature("editor"))
	if _platform.is_empty():
		return false
	_web = _platform == "web"
	var parser := RegEx.create_from_string("^(https?)://([A-Fa-f0-9]{32})@([^/?#]+)((?:/[^?#]*)?)/([0-9]+)/?$")
	var parsed := parser.search(dsn)
	if parsed == null:
		return false
	_key = parsed.get_string(2)
	_endpoint = "%s://%s%s/api/projects/%s/plugins/game-growth" % [
		parsed.get_string(1), parsed.get_string(3), parsed.get_string(4), parsed.get_string(5)
	]
	if _platform == "android" and Engine.has_singleton("JavaClassWrapper"):
		_android_sdk = Engine.get_singleton("JavaClassWrapper").wrap("io.sentry.Sentry")
	_context = context.duplicate()
	_save_path = TEST_SAVE_PATH if _context.get("sentry.environment") == "test" else SAVE_PATH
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
	if _web and OS.has_feature("web") and configured_player_id.is_empty():
		# Persist the generated browser identity independently of asynchronous
		# user:// filesystem synchronization, so the outbox can be recovered.
		var stored_player = JavaScriptBridge.eval("try { localStorage.getItem(%s); } catch { null; }" % JSON.stringify(_web_player_key()))
		if stored_player is String and _valid_id(stored_player):
			configured_player_id = stored_player
	if not configured_player_id.is_empty() and configured_player_id != _player_id:
		_unconfirmed.clear()
		_queue.clear()
		interrupted = {}
		_player_id = configured_player_id
	if _player_id.is_empty():
		_player_id = _id()
	if _web and OS.has_feature("web"):
		JavaScriptBridge.eval("try { localStorage.setItem(%s, %s); } catch {}" % [
			JSON.stringify(_web_player_key()), JSON.stringify(_player_id)])
	_restore_web_events()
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
	elif _platform == "android":
		_source = install_source(str(_context.get("installer", "")))
		if _source == "unknown" and _context.get("package_source") in [3, 4]:
			_source = "package-installer"
	else:
		_source = "editor" if _platform == "editor" else "direct"
	var user := SentryUser.new()
	user.id = _player_id
	user.ip_address = str(_context.get("ip_address", ""))
	SentrySDK.set_user(user)
	if interrupted.is_empty():
		_save()
	else:
		_send_event(interrupted)
	_receipt_timer.start()
	_next_check_ms = 0
	_check_delay_ms = RECEIPT_RETRY_MS
	_flush()
	refresh_configuration()
	return true


static func platform_name(os_name: String, editor: bool) -> String:
	if editor:
		return "editor"
	match os_name.to_lower():
		"android", "web", "ios", "windows", "macos", "linux", "visionos":
			return os_name.to_lower()
		"freebsd", "netbsd", "openbsd", "bsd":
			return "bsd"
		_:
			return ""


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
	_session_end = start.duplicate()
	_session_end["kind"] = "session_end"
	_session_end["event_id"] = _id()
	_session_timer.start()
	_send_event(start)
	session_checkpoint.emit(_session_end, true)


func _exit_tree() -> void:
	# Android can tear down the SDK before the tree. Save for the next launch
	# if neither the pause notification nor the explicit quit path ran.
	if not _web and not _session_end.is_empty():
		if _platform != "android" and SentrySDK.is_enabled():
			end_session()
		else:
			_update_session_end()
			_save()


func _send_event(payload: Dictionary) -> void:
	# SDK transport flushes are not database acknowledgements.
	_unconfirmed[payload.event_id] = payload.duplicate(true)
	_store_web_event(payload)
	_save()
	_log(payload)
	_flush_logs()


func _flush_logs() -> void:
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
		_send_event(closed)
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


func _check_receipts() -> void:
	if _endpoint.is_empty() or _receipt_request == null or not _checking.is_empty():
		return
	if Time.get_ticks_msec() < _next_check_ms:
		return
	var earliest := int(Time.get_unix_time_from_system()) - HISTORY_SECONDS
	var expired := false
	for event_id in _unconfirmed.keys():
		if int(_unconfirmed[event_id].occurred_at) < earliest:
			_forget_event(event_id)
			expired = true
	if expired:
		_save()
	if _unconfirmed.is_empty():
		return
	_checking = _next_receipt_batch()
	var body := {"platform": _platform, "player_id": _player_id, "event_ids": _checking}
	_next_check_ms = Time.get_ticks_msec() + _check_delay_ms
	_check_delay_ms = mini(_check_delay_ms * 2, 300000)
	if _receipt_request.request(_endpoint + "/events/receipts", _headers(),
			HTTPClient.METHOD_POST, JSON.stringify(body)) != OK:
		_checking = []


func _next_receipt_batch() -> Array:
	# Rotate each bounded batch so a missing event cannot starve later events.
	var batch := _unconfirmed.keys().slice(0, RECEIPT_LIMIT)
	for event_id in batch:
		var pending: Dictionary = _unconfirmed[event_id]
		_unconfirmed.erase(event_id)
		_unconfirmed[event_id] = pending
	return batch


func _received_receipts(result: int, status: int, _response_headers: PackedStringArray, body: PackedByteArray) -> void:
	var checked := _checking
	_checking = []
	if result != HTTPRequest.RESULT_SUCCESS or status != 200 or checked.is_empty() or _endpoint.is_empty():
		return
	var received = JSON.parse_string(body.get_string_from_utf8())
	if not received is Array:
		return
	for event_id in received:
		if not event_id is String or not event_id in checked:
			return
	var replayed := false
	for event_id in checked:
		if event_id in received:
			_forget_event(event_id)
		elif _unconfirmed.has(event_id):
			_log(_unconfirmed[event_id])
			replayed = true
	if replayed:
		_flush_logs()
	if not received.is_empty() or _unconfirmed.size() > RECEIPT_LIMIT:
		_check_delay_ms = RECEIPT_RETRY_MS
		_next_check_ms = Time.get_ticks_msec() + (1000 if _unconfirmed.size() > RECEIPT_LIMIT else RECEIPT_RETRY_MS)
	_save()


func _forget_event(event_id: String) -> void:
	_unconfirmed.erase(event_id)
	if _web and OS.has_feature("web"):
		JavaScriptBridge.eval("try { localStorage.removeItem(%s); } catch {}" % JSON.stringify(_web_event_prefix() + event_id))


func _web_player_key() -> String:
	return "game-growth.player." + _endpoint.sha256_text()


func _web_event_prefix() -> String:
	return "game-growth.events.%s.%s." % [_endpoint.sha256_text(), _player_id.sha256_text()]


func _store_web_event(payload: Dictionary) -> void:
	if _web and OS.has_feature("web"):
		# Per-event storage avoids different tabs replacing each other's queue.
		JavaScriptBridge.eval("try { localStorage.setItem(%s, %s); } catch {}" % [
			JSON.stringify(_web_event_prefix() + payload.event_id), JSON.stringify(JSON.stringify(payload))])


func _restore_web_events() -> void:
	if not _web or not OS.has_feature("web"):
		return
	var stored = JavaScriptBridge.eval("""(() => {
		try {
			const prefix = %s;
			return JSON.stringify(Object.keys(localStorage).filter(key => key.startsWith(prefix))
				.map(key => localStorage.getItem(key)));
		} catch { return "[]"; }
	})()""" % JSON.stringify(_web_event_prefix()))
	if not stored is String:
		return
	var entries = JSON.parse_string(stored)
	if not entries is Array:
		return
	var earliest := int(Time.get_unix_time_from_system()) - HISTORY_SECONDS
	for entry in entries:
		var event = JSON.parse_string(entry) if entry is String else null
		if _valid_event(event, earliest):
			_unconfirmed[event.event_id] = event
		elif event is Dictionary and event.get("event_id") is String:
			_forget_event(event.event_id)


func progression(status: String, category: String, subcategory: Variant = null,
		attempt_id := "", previous_session := "", attributes := {}) -> void:
	var details: Dictionary = attributes.duplicate()
	details.merge({"status": status, "category": category, "subcategory": subcategory,
		"attempt_id": attempt_id}, true)
	_track("progression", details, previous_session)


func tutorial_event(kind: String) -> void:
	if kind in ["tutorial_start", "tutorial_complete", "tutorial_skip"]:
		_track(kind)


func level_started(level_id: String, subcategory: Variant = null) -> String:
	var attempt_id := _id()
	progression("START", level_id, subcategory, attempt_id)
	return attempt_id


func level_completed(level_id: String, attempt_id: String, duration_s: int, subcategory: Variant = null) -> void:
	progression("END", level_id, subcategory, attempt_id, "", {"result": "LEVEL_PASS", "duration_s": duration_s})


func level_failed(level_id: String, attempt_id: String, duration_s: int, subcategory: Variant = null) -> void:
	progression("END", level_id, subcategory, attempt_id, "", {"result": "LEVEL_FAIL", "duration_s": duration_s})


## Stops collection and clears local queued data and the generated player ID.
func disable() -> void:
	if _web and OS.has_feature("web"):
		JavaScriptBridge.eval("""try {
			const prefix = %s;
			Object.keys(localStorage).filter(key => key.startsWith(prefix)).forEach(key => localStorage.removeItem(key));
		} catch {}""" % JSON.stringify(_web_event_prefix()))
		JavaScriptBridge.eval("try { localStorage.removeItem(%s); } catch {}" % JSON.stringify(_web_player_key()))
	_endpoint = ""
	_context.clear()
	SentrySDK.remove_user()
	_key = ""
	_player_id = ""
	_session_id = ""
	_session_end = {}
	_session_timer.stop()
	_receipt_timer.stop()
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
	for path in [_save_path, _save_path + ".tmp"]:
		if FileAccess.file_exists(path):
			DirAccess.remove_absolute(ProjectSettings.globalize_path(path))


func _track(kind: String, details := {}, previous_session := "") -> void:
	var session := previous_session if not previous_session.is_empty() else _session_id
	if _endpoint.is_empty() or session.is_empty():
		return
	var payload := _event(kind, session)
	payload.merge(details)
	_send_event(payload)


## Records gameplay diagnostics that may occur outside a gameplay session.
## Supply a stable event ID and occurrence time for recovered incidents.
func record_event(kind: String, details: Dictionary = {}, event_id := "", occurred_at := 0) -> void:
	if _endpoint.is_empty() or kind.is_empty():
		return
	var payload := _event(kind, _session_id)
	payload.merge(details)
	if not event_id.is_empty():
		if not _valid_id(event_id):
			return
		payload["event_id"] = event_id
	if occurred_at > 0:
		payload["occurred_at"] = occurred_at
	_send_event(payload)


func _event(kind: String, session: String) -> Dictionary:
	var payload := _context.duplicate()
	payload.merge({
		"event_id": _id(), "player_id": _player_id, "session_id": session,
		"platform": _platform, "kind": kind, "occurred_at": int(Time.get_unix_time_from_system()),
		"source": _source, "campaign": _campaign, "build": _build,
		"app.platform": _platform, "telemetry.source": "gameplay",
		"sentry.environment": _context.get("sentry.environment", "production"),
	}, true)
	if kind in ["session_start", "session_end"]:
		payload["duration_s"] = 0
	payload.merge({"device": _device, "os": _os, "browser": _browser, "country": _country, "language": _language})
	return payload


func _log(payload: Dictionary) -> void:
	var fields := {}
	for key in payload:
		var value: Variant = payload[key]
		if value != null:
			fields[key] = JSON.stringify(value) if value is Array or value is Dictionary else value
	fields["sentry.environment"] = _context.get("sentry.environment", "production")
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


func _completed(_result: int, status: int, _response_headers: PackedStringArray, _body: PackedByteArray) -> void:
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
	var file := FileAccess.open(_save_path + ".tmp", FileAccess.WRITE)
	if file != null:
		var saved_session_end: Variant = _session_end
		if _web:
			saved_session_end = null
		file.store_string(JSON.stringify({
			"scope": _endpoint.sha256_text(), "player_id": _player_id, "queue": _queue,
			"unconfirmed": _unconfirmed.values(), "session_end": saved_session_end
		}))
		file.close()
		DirAccess.rename_absolute(ProjectSettings.globalize_path(_save_path + ".tmp"), ProjectSettings.globalize_path(_save_path))


func _load_state(scope: String) -> Dictionary:
	if not FileAccess.file_exists(_save_path):
		return {}
	var state = JSON.parse_string(FileAccess.get_file_as_string(_save_path))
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
	var pending = state.get("unconfirmed", [])
	if pending is Array:
		for event in pending:
			if _valid_event(event, earliest):
				_unconfirmed[event.event_id] = event
	if not _web and _valid_event(checkpoint, earliest) and checkpoint.kind == "session_end":
		return checkpoint
	return {}


func _valid_event(event: Variant, earliest: int) -> bool:
	if not event is Dictionary or not event.get("kind") is String or event.kind.is_empty() \
			or event.get("telemetry.source") != "gameplay" \
			or event.get("platform") != _platform or event.get("player_id") != _player_id \
			or not _valid_id(event.get("event_id")) or not event.get("session_id") is String \
			or not event.get("occurred_at") is float and not event.get("occurred_at") is int \
			or not is_finite(float(event.occurred_at)) or int(event.occurred_at) < earliest:
		return false
	if not _valid_id(event.session_id):
		if not event.session_id.is_empty() or event.kind in ["session_start", "session_end", "progression", "tutorial_start", "tutorial_complete", "tutorial_skip"]:
			return false
	# Restore integer attributes after the JSON round trip.
	event["occurred_at"] = int(event.occurred_at)
	if event.has("duration_s"):
		var duration = event.duration_s
		event["duration_s"] = int(duration) if (duration is int or duration is float) and is_finite(float(duration)) else 0
	return true


static func _valid_id(value: Variant) -> bool:
	return value is String and RegEx.create_from_string("^[A-Za-z0-9_:.-]{1,96}$").search(value) != null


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
