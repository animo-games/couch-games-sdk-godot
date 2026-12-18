## G25: the shared connection scenarios (couch-netcode-fixtures
## connection/scenarios.json), run against CouchLobbySession.
##
##   godot --headless --script netcode/fixtures/run_connection_scenarios.gd \
##     -- --scenarios=<file> [--observe=<file>]
##
## Every SDK with a host-authoritative driver runs the same file, so behaviour
## that changes in one fails there until the file, and then every SDK, changes.
## One player runs the driver over a scripted lobby; the others are scripted.
## A step is one action, then what the game and the wire saw since the step
## before: `expect` lists all of it, in order, each entry led by its channel;
## `is` is the connection's state after it.
## The format is in couch-netcode-fixtures README.md, "Connection scenarios".
## An unknown action or option fails the scenario.
##
## --observe writes what was seen in place of the expectations, to draft a new
## scenario. Read the result against the contract before it is one.
##
## Exit codes: 0 = every scenario passed, 1 = one failed, 2 = not loaded.
extends SceneTree

const SCHEMA := "couch.connection.scenarios/v1"
const ACTIONS := ["start", "stop", "fail", "roster", "wait", "frame", "snapshot", "intent", "state"]
const OPTIONS := ["web", "routed", "maxInputPlayers", "dropIn", "provider", "onEnded", "seqs"]
const POLL_MS := 250


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := {}
	for argument in OS.get_cmdline_user_args():
		if argument.begins_with("--") and argument.contains("="):
			args[argument.get_slice("=", 0)] = argument.substr(argument.find("=") + 1)
	var doc: Variant = JSON.parse_string(FileAccess.get_file_as_string(str(args.get("--scenarios", ""))))
	if not doc is Dictionary or doc.get("schema") != SCHEMA or (doc.get("scenarios", []) as Array).is_empty():
		printerr("COUCH_CONNECTION_SCENARIOS: no scenarios in '%s'" % args.get("--scenarios", ""))
		quit(2)
		return
	var failed := 0
	var observed := {}
	for scenario in doc["scenarios"]:
		var run := _Run.new(scenario)
		var problems: Array = await run.play(self)
		observed[scenario["id"]] = run.observed
		if problems.is_empty() or args.has("--observe"):
			print("  PASS: %s" % scenario["id"])
			continue
		failed += 1
		printerr("  FAIL: %s (rules %s): %s" % [scenario["id"], ", ".join(scenario["rules"]), scenario["title"]])
		for problem in problems:
			printerr("    " + problem)
	if args.has("--observe"):
		FileAccess.open(args["--observe"], FileAccess.WRITE).store_string(JSON.stringify(observed))
	var total: int = doc["scenarios"].size()
	if args.has("--observe"):
		print("COUCH_CONNECTION_SCENARIOS_OBSERVED: %d scenario(s), checked against nothing" % total)
	elif failed > 0:
		printerr("COUCH_CONNECTION_SCENARIOS_FAILED: %d of %d scenario(s)" % [failed, total])
	else:
		print("COUCH_CONNECTION_SCENARIOS_OK: %d scenario(s)" % total)
	quit(1 if failed > 0 else 0)


## The standard driver, told which platform it is on.
class _Driver extends CouchLobbySession:
	var platform := ""

	func _bind_connection(lobby: Object) -> void:
		super(lobby)
		connection.log_enabled = false
		connection.platform = platform
		connection.hold_ms = 65_000 if platform == "web" else 60_000
		bound.emit()

	signal bound


class _Run extends RefCounted:
	var scenario: Dictionary
	var observed: Array = []
	var now := 1000
	var lobby: _Lobby
	var net: _Driver
	var seen: Array = []          # "<channel> <entry>", since the last step
	var epoch := 0                # the last epoch the driver sent under

	func _init(p_scenario: Dictionary) -> void:
		scenario = p_scenario

	func play(_tree: SceneTree) -> Array:
		var problems: Array = []
		var options: Dictionary = scenario["options"]
		for key in options:
			if not OPTIONS.has(key):
				problems.append("unknown option %s" % key)
		lobby = _Lobby.new(str(scenario["me"]), scenario["roster"], _on_sent)
		net = _Driver.new()
		net.platform = "web" if options.get("web", false) else "local"
		net.prefer = CouchSessionTransport.PREFER_ROUTED if options.get("routed", false) else CouchSessionTransport.PREFER_LOBBY
		net.policy = CouchSessionPolicy.new()
		net.policy.max_input_players = int(options.get("maxInputPlayers", 1))
		net.drop_in = options.get("dropIn", false)
		if options.get("provider", true):
			net.snapshot_provider = func() -> Dictionary: return {"n": 1}
		_listen(options)
		net.poll(now)
		for i in (scenario["steps"] as Array).size():
			var step: Dictionary = scenario["steps"][i]
			var action := ""
			for key in step:
				if ACTIONS.has(key) and action.is_empty():
					action = key
				elif not key in ["expect", "is"]:
					problems.append("step %d: unknown or second action %s" % [i, key])
			await _do(action, step.get(action))
			var state := net.connection.state if net.connection != null else ""
			observed.append({"expect": seen.duplicate(true), "is": state})
			if step.get("expect") != seen:
				problems.append("step %d (%s): expected %s, saw %s" % [i, action, JSON.stringify(step.get("expect")), JSON.stringify(seen)])
			if step.get("is") != state:
				problems.append("step %d (%s): expected the connection %s, it is %s" % [i, action, step.get("is"), state])
			seen.clear()
		net.stop()
		net.free()
		return problems

	func _see(channel: String, entry: String) -> void:
		seen.append("%s %s" % [channel, entry])

	func _listen(options: Dictionary) -> void:
		net.bound.connect(func() -> void:
			net.connection.state_changed.connect(func(state: String, reason: String) -> void:
				# A new match's connection starts connecting: told, or only read from `is`.
				if state != CouchConnection.STATE_CONNECTING:
					_see("state", state if reason.is_empty() else "%s:%s" % [state, reason])
				if state == CouchConnection.STATE_ENDED and options.get("onEnded") == "restart":
					net.start(lobby))
			net.connection.player_state_changed.connect(func(id: String, state: String) -> void: _see("players", "%s:%s" % [id, state])))
		net.session_started.connect(func(_e: int, is_host: bool, slot: int, _p: String, _n: String) -> void: _see("session", "started:%s:%d" % ["host" if is_host else "guest", slot]))
		net.session_stopped.connect(func(reason: String) -> void: _see("session", "stopped:%s" % reason))
		net.player_joined.connect(func(id: String, slot: int) -> void: _see("slots", "joined:%s:%d" % [id, slot]))
		net.player_left.connect(func(id: String, slot: int) -> void: _see("slots", "left:%s:%d" % [id, slot]))
		net.local_slot_changed.connect(func(_from: int, to: int) -> void: _see("slots", "mine:%d" % to))
		net.snapshot_received.connect(func(body: Dictionary) -> void: _see("snapshots", str(int(body.get("n", -1)))))
		net.held_intents_dropped.connect(func(count: int, reason: String) -> void: _see("dropped", "intents:%d:%s" % [count, reason]))
		net.state_moves_dropped.connect(func(count: int, reason: String) -> void: _see("dropped", "moves:%d:%s" % [count, reason]))
		net.state_replayed.connect(func(key: String, _value: Variant) -> void: _see("replayed", key))

	func _on_sent(event: String, data: Variant, target: Dictionary) -> void:
		if event != "couch-net":
			return
		var envelope: Dictionary = CouchEnvelope.from_json_frame(JSON.parse_string(JSON.stringify(data))).envelope
		if net.is_host():
			epoch = int(envelope["epoch"])
		var to := str(target.get("user_id", "host" if target.get("role") == "host" else "all"))
		var what := ""
		var body: Dictionary = envelope["body"]
		if envelope["kind"] == CouchEnvelope.KIND_SNAPSHOT:
			what = ":%s" % body.get("couch", "?")
			if body.has("body"):
				what += ":%d" % int(body["body"]["n"])
		elif envelope["kind"] == CouchEnvelope.KIND_INTENT:
			what = ":%d" % int(body["n"])
		if scenario["options"].get("seqs", false):
			what += "#%d" % int(envelope["seq"])
		_see("sent", "%s>%s%s" % [envelope["kind"], to, what])

	func _do(action: String, value: Variant) -> void:
		match action:
			"start":
				await net.start(lobby)
			"stop":
				net.stop()
			"fail":
				net.connection.fail()
			"roster":
				lobby.set_rows(value)
			"wait":
				for i in int(value) / POLL_MS:
					now += POLL_MS
					net.poll(now)
			"frame":
				var at := epoch if value["epoch"] is String else int(value["epoch"])
				lobby.event_received.emit("couch-net", CouchEnvelope.to_json_frame(CouchEnvelope.make(value["kind"], at, int(value["seq"]), value["body"])), value["from"])
			"snapshot":
				net.send_snapshot({"n": int(value)})
			"intent":
				if not net.send_intent({"n": int(value)}):
					_see("refused", "intent:%d" % int(value))
			"state":
				if not net.send_state(value, 1):
					_see("refused", "state:%s" % value)


class _Lobby extends RefCounted:
	signal event_received(event: String, data: Variant, sender_user_id: String)
	signal players_changed(players: Array)
	signal state_changed(state: String)
	var is_available := true
	var _me: String
	var _rows: Array
	var _sent: Callable

	func _init(me: String, rows: Array, sent: Callable) -> void:
		_me = me
		_sent = sent
		set_rows(rows)

	func set_rows(rows: Array) -> void:
		_rows = rows.map(func(r: Dictionary) -> Dictionary: return {
			"user_id": r["userId"], "username": str(r["userId"]).to_upper(), "role": r["role"],
			"controller_slot": int(r["controllerSlot"]), "status": r["status"]})
		players_changed.emit(get_players())

	func send_event(event: String, data: Variant, target: Dictionary = {}) -> void:
		_sent.call(event, data, target)

	func get_players() -> Array:
		return _rows.duplicate(true)

	func get_me() -> Variant:
		return _first(func(r: Dictionary) -> bool: return r["user_id"] == _me)

	func get_host() -> Variant:
		return _first(func(r: Dictionary) -> bool: return r["role"] == "host")

	func get_guests() -> Array:
		return get_players().filter(func(r: Dictionary) -> bool: return r["role"] == "guest")

	func is_host() -> bool:
		var me: Variant = get_me()
		return me != null and me["role"] == "host"

	func _first(which: Callable) -> Variant:
		var found := get_players().filter(which)
		return null if found.is_empty() else found[0]
