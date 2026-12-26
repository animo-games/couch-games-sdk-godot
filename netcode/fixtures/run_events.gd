## Headless entry point for the event corpus (schema couch.events.fixtures/v1,
## couch-netcode-fixtures events/): CouchEventRing and CouchEventInbox against
## the cases every SDK with a ring and an inbox runs.
##
##   godot --headless --script netcode/fixtures/run_events.gd \
##     -- --fixtures=<couch-netcode-fixtures>/events/data
##
## The manifest beside the data folder says which files there must be, with
## their sha256 and case counts. An unknown action or key fails its case.
##
## Exit codes: 0 = no failures, 1 = at least one failure, 2 = the corpus could
## not be loaded.
extends SceneTree

const DEFAULT_FIXTURES := "../couch-netcode-fixtures/events/data"
const SCHEMA := "couch.events.fixtures/v1"
const TIERS := ["core-invariant", "seed-1-policy"]
const CASE_KEYS := ["name", "tier", "description", "maxAgeTicks", "maxPending", "steps"]
const RING_CHECKS := ["highestId", "pending", "pendingIds", "expired", "overflow", "overAck"]
const INBOX_CHECKS := ["lastApplied", "gapCount", "lostCount", "malformedCount"]
## Every action with all the keys it has. The two asserts take any of theirs.
const ACTION_KEYS := {
	"push": ["peer", "kind", "payload", "tick", "expectId"],
	"expire": ["tick"],
	"ack": ["peer", "lastApplied"],
	"forget": ["peer"],
	"reset-ring": [],
	"edit-returned": ["peer"],
	"receive": ["events", "expect"],
	"reset-inbox": [],
	"deliver": ["peer", "expect"],
	"answer": ["peer"],
}


func _initialize() -> void:
	var fixtures_dir := DEFAULT_FIXTURES
	for argument in OS.get_cmdline_user_args():
		if argument.begins_with("--fixtures="):
			fixtures_dir = argument.trim_prefix("--fixtures=")
	if fixtures_dir.is_relative_path():
		fixtures_dir = ProjectSettings.globalize_path("res://").path_join(fixtures_dir).simplify_path()

	var loaded := _load_corpus(fixtures_dir.trim_suffix("/"))
	if not loaded["error"].is_empty():
		printerr("could not load corpus: %s" % loaded["error"])
		quit(2)
		return
	var failed := 0
	for case_data in loaded["cases"]:
		var problem := _run_case(case_data)
		if not problem.is_empty():
			failed += 1
			printerr("FAIL: [%s] %s: %s" % [case_data.get("tier"), case_data.get("name"), problem])
	print("event corpus: %d passed, %d failed" % [loaded["cases"].size() - failed, failed])
	quit(1 if failed > 0 else 0)


func _load_corpus(data_dir: String) -> Dictionary:
	var manifest: Variant = _read_json(data_dir.get_base_dir().path_join("manifest.json"))
	if not manifest is Dictionary or manifest.get("schema") != SCHEMA:
		return {"error": "no %s manifest beside %s" % [SCHEMA, data_dir]}
	var listed: Array = manifest["files"].map(func(entry: Dictionary) -> String: return entry["file"])
	for file in DirAccess.get_files_at(data_dir):
		if not file in listed:
			return {"error": "%s is not listed in manifest.json" % file}
	var cases: Array = []
	var names := {}
	for entry in manifest["files"]:
		var path := data_dir.path_join(entry["file"])
		if FileAccess.get_sha256(path) != entry["sha256"]:
			return {"error": "%s is missing or does not match manifest.json" % entry["file"]}
		var doc: Variant = _read_json(path)
		if not doc is Dictionary or doc.get("schema") != SCHEMA or doc.size() != 2:
			return {"error": "%s is not a %s file" % [entry["file"], SCHEMA]}
		if doc["cases"].size() != entry["cases"]:
			return {"error": "%s has %d cases, manifest.json says %d" % [entry["file"], doc["cases"].size(), entry["cases"]]}
		for case_data in doc["cases"]:
			if names.has(case_data["name"]):
				return {"error": "duplicate case name %s" % case_data["name"]}
			names[case_data["name"]] = true
			cases.append(case_data)
	if cases.size() != manifest["totalCases"] or cases.is_empty():
		return {"error": "loaded %d cases, manifest.json says %d" % [cases.size(), manifest["totalCases"]]}
	return {"error": "", "cases": cases}


func _read_json(path: String) -> Variant:
	return _whole(JSON.parse_string(FileAccess.get_file_as_string(path)))


## JSON.parse_string reads every number as a float; a whole one is an int here,
## as it is on the wire.
func _whole(value: Variant) -> Variant:
	match typeof(value):
		TYPE_FLOAT:
			return int(value) if value == floorf(value) else value
		TYPE_ARRAY:
			return value.map(_whole)
		TYPE_DICTIONARY:
			var out := {}
			for key in value:
				out[key] = _whole(value[key])
			return out
	return value


## "" when the case passes, else what went wrong first.
func _run_case(case_data: Dictionary) -> String:
	for key in case_data:
		if not key in CASE_KEYS:
			return "unknown case key %s" % key
	if not case_data.get("tier") in TIERS:
		return "unknown tier %s" % case_data.get("tier")
	if case_data["steps"].is_empty():
		return "no steps"
	var ring := CouchEventRing.new()
	ring.max_age_ticks = case_data.get("maxAgeTicks", ring.max_age_ticks)
	ring.max_pending = case_data.get("maxPending", ring.max_pending)
	var inbox := CouchEventInbox.new()
	for i in case_data["steps"].size():
		var step: Dictionary = case_data["steps"][i]
		var problem := _key_problem(step)
		if problem.is_empty():
			problem = _run_step(step, ring, inbox)
		if not problem.is_empty():
			return "step %d (%s): %s" % [i, step.get("action"), problem]
	return ""


func _key_problem(step: Dictionary) -> String:
	var action: String = step.get("action", "")
	var keys := step.keys()
	keys.erase("action")
	if action == "assert-ring" or action == "assert-inbox":
		var checks := RING_CHECKS if action == "assert-ring" else INBOX_CHECKS
		if action == "assert-ring":
			if not step.has("peer"):
				return "no peer"
			keys.erase("peer")
		if keys.is_empty():
			return "checks nothing"
		for key in keys:
			if not key in checks:
				return "unknown key %s" % key
		return ""
	if not ACTION_KEYS.has(action):
		return "unknown action"
	var wanted: Array = ACTION_KEYS[action].duplicate()
	wanted.sort()
	keys.sort()
	return "" if keys == wanted else "has the keys %s, not %s" % [keys, wanted]


func _run_step(step: Dictionary, ring: CouchEventRing, inbox: CouchEventInbox) -> String:
	var peer: String = step.get("peer", "")
	match step["action"]:
		"push":
			return _differs("id", ring.push(peer, step["kind"], step["payload"], step["tick"]), step["expectId"])
		"expire":
			ring.expire(step["tick"])
		"ack":
			ring.ack(peer, step["lastApplied"])
		"forget":
			ring.forget(peer)
		"reset-ring":
			ring.reset()
		"edit-returned":
			var returned := ring.pending_for(peer)
			for event in returned:
				event[0] = 777
				event[1] = 777
			returned.clear()
		"assert-ring":
			var pending := ring.pending_for(peer)
			return _compare(step, {
				"highestId": ring.highest_id(peer),
				"pending": pending,
				"pendingIds": pending.map(func(event: Array) -> int: return event[0]),
				"expired": ring.expired_count(peer),
				"overflow": ring.overflow_count(peer),
				"overAck": ring.over_ack_count(peer),
			})
		"receive":
			return _differs("returned", inbox.receive(step["events"]), step["expect"])
		"reset-inbox":
			inbox.reset()
		"assert-inbox":
			return _compare(step, {
				"lastApplied": inbox.last_applied(),
				"gapCount": inbox.gap_count,
				"lostCount": inbox.lost_count,
				"malformedCount": inbox.malformed_count,
			})
		"deliver":
			return _differs("returned", inbox.receive(ring.pending_for(peer)), step["expect"])
		"answer":
			ring.ack(peer, inbox.last_applied())
	return ""


func _compare(step: Dictionary, actual: Dictionary) -> String:
	for key in actual:
		if step.has(key):
			var problem := _differs(key, actual[key], step[key])
			if not problem.is_empty():
				return problem
	return ""


func _differs(what: String, actual: Variant, expected: Variant) -> String:
	return "" if actual == expected else "%s is %s, expected %s" % [what, var_to_str(actual), var_to_str(expected)]
