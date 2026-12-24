extends SceneTree

const Growth := preload("res://scripts/game_growth.gd")

class RecordingGrowth extends Growth:
	var records: Array[Dictionary] = []

	func _log(payload: Dictionary) -> void:
		records.append(payload.duplicate(true))


func _initialize() -> void:
	_run.call_deferred()


func _client(platform := "android") -> RecordingGrowth:
	var growth := RecordingGrowth.new()
	root.add_child(growth)
	growth._endpoint = "receipt-test"
	growth._player_id = "test-player"
	growth._platform = platform
	growth._web = platform == "web"
	return growth


func _reply(growth: RecordingGrowth, code: int, data: Variant, result := HTTPRequest.RESULT_SUCCESS) -> void:
	growth._received_receipts(result, code, [], JSON.stringify(data).to_utf8_buffer())


func _run() -> void:
	# Run with an isolated XDG_DATA_HOME or a disposable Godot project.
	var growth := _client()
	growth.begin_session()
	growth.progression("START", "level", null, "attempt")
	growth.tutorial_event("tutorial_start")
	growth.tutorial_event("tutorial_complete")
	growth.end_session()
	assert(growth.records.size() == 5 and growth._unconfirmed.size() == 5)
	var original := growth.records[1].duplicate(true)
	growth._checking = growth._next_receipt_batch()
	var first_batch := growth._checking.duplicate()
	growth.begin_session()
	var later := str(growth.records.back().event_id)
	var acknowledged := first_batch.duplicate()
	acknowledged.erase(original.event_id)
	_reply(growth, 200, acknowledged)
	assert(growth._unconfirmed.has(original.event_id) and growth._unconfirmed.has(later))
	assert(growth._unconfirmed.size() == 2 and growth.records.back() == original)
	var attempts := growth.records.size()
	for code in [429, 503, 401]:
		growth._checking = growth._next_receipt_batch()
		_reply(growth, code, growth._checking)
		assert(growth._unconfirmed.size() == 2 and growth.records.size() == attempts)
	growth._checking = growth._next_receipt_batch()
	_reply(growth, 0, [], HTTPRequest.RESULT_TIMEOUT)
	assert(growth._unconfirmed.size() == 2)
	growth._checking = growth._next_receipt_batch()
	_reply(growth, 200, [original.event_id, "unrequested"])
	assert(growth._unconfirmed.size() == 2 and growth.records.size() == attempts)
	growth._checking = growth._next_receipt_batch()
	_reply(growth, 200, {"event_ids": [original.event_id]})
	assert(growth._unconfirmed.size() == 2)
	growth._checking = growth._next_receipt_batch()
	_reply(growth, 200, [])
	assert(growth.records.size() == attempts + 2)
	growth._checking = growth._next_receipt_batch()
	_reply(growth, 200, growth._checking)
	assert(growth._unconfirmed.is_empty())
	growth.end_session()
	# Offline bursts beyond one HTTP batch never evict valid pending events.
	growth.begin_session()
	for i in range(75):
		growth.progression("END", "level-%d" % i, null, str(i), "", {"result": "LEVEL_PASS", "duration_s": 1})
	growth.end_session()
	var count := growth._unconfirmed.size()
	assert(count == 78)
	var batch := growth._next_receipt_batch()
	var next := growth._next_receipt_batch()
	assert(batch.size() == 32 and next.size() == 32)
	for event_id in next:
		assert(not event_id in batch)
	# Restore the exact IDs and occurrence times after a restart.
	var persisted := growth._unconfirmed.duplicate(true)
	growth.free()
	var restarted := _client()
	restarted._load_state(restarted._endpoint.sha256_text())
	assert(restarted._unconfirmed.size() == count)
	for event_id in persisted:
		assert(restarted._unconfirmed[event_id].occurred_at == persisted[event_id].occurred_at)
		assert(restarted._unconfirmed[event_id].kind == persisted[event_id].kind)
	var invalid: Dictionary = persisted.values()[0].duplicate(true)
	invalid.player_id = "other-player"
	assert(not restarted._valid_event(invalid, 0))
	invalid.player_id = restarted._player_id
	invalid.event_id = "bad,id"
	assert(not restarted._valid_event(invalid, 0))
	invalid.event_id = "valid-id"
	invalid.occurred_at = {}
	assert(not restarted._valid_event(invalid, 0))
	invalid.occurred_at = 1
	assert(not restarted._valid_event(invalid, 2))
	restarted._unconfirmed.clear()
	var expired := invalid.duplicate(true)
	expired.event_id = "old-event"
	expired.occurred_at = 1
	restarted._unconfirmed[expired.event_id] = expired
	restarted._check_receipts()
	assert(restarted._unconfirmed.is_empty() and restarted._checking.is_empty())
	restarted._checking = ["old-event"]
	restarted.disable()
	_reply(restarted, 200, ["old-event"])
	assert(restarted._unconfirmed.is_empty() and not FileAccess.file_exists(Growth.SAVE_PATH))
	restarted.free()
	# Web uses the same receipt queue, including session events when the
	# optional external browser lifecycle handler is not installed.
	var web := _client("web")
	web.record_event("web_ready", {"load_ms": 120}, "ready-1")
	assert(web._unconfirmed["ready-1"].session_id.is_empty())
	assert(web._valid_event(web._unconfirmed["ready-1"], 0))
	web.begin_session()
	web.tutorial_event("tutorial_skip")
	web.end_session()
	assert(web.records.size() == 4 and web._unconfirmed.size() == 4)
	web._checking = web._next_receipt_batch()
	_reply(web, 200, web._checking)
	assert(web._unconfirmed.is_empty())
	web.disable()
	web.free()
	print("Gameplay event receipts: retries, partial and invalid replies, timeout, batching, restart, identity and web passed")
	quit()
