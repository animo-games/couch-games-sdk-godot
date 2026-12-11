## G23: CouchRollbackAdapter turns a rollback game's connection signals into
## CouchConnection states (step 7 of docs/plans/standard-connection-design.md).
##
##   godot --headless --script res://addons/couch-games-sdk/netcode/fixtures/run_rollback_adapter.gd
##
## Real code under test: CouchRollbackAdapter and CouchConnection. The rollback
## controller and the WebRTC connection are doubles that carry only the signal
## names and arguments of RollbackSessionController (the rollback addon) and
## WebRTCMultiplayerConnection (webrtc/), which is all the adapter reads. Time
## is explicit.
##
##   A1  the first segment makes both peers live; later segments (level
##       transitions) report nothing.
##   A2  a link rebuild is reconnecting (link-rebuild), once, then live again;
##       the overlay says so after a second.
##   A3  a failure ends connection-lost and keeps the raw reason; only the
##       first failure counts.
##   A4  a failure after the host left the lobby ends host-left off the web,
##       and is the platform's host-away on the web. A guest who left the
##       lobby ends the host's match player-left at once.
##   A5  a failure before the first segment still ends the connection.
##   A6  recovery signals before the first segment are ignored.
##   A7  close() ends left and lets go of every signal.
##   A8  with no link given, the controller's transport is used.
##   A9  player states come from the lobby as for any game.
##   A10 the guest leaves the game and stays in the room: the host ends
##       player-left after the 3 s settle, before the stack fails, with the
##       guest's name and failure_reason player-gone: g1.
##   A11 the host does the same: the guest ends host-left with the host's
##       name, off and on the web.
##   A12 the stack fails during a leave's 3 s settle: the adapter waits for
##       the settle, then ends player-left, or host-left for the host. A row
##       that goes back to "playing" or "disconnected" first ends
##       connection-lost. A row that leaves the room meanwhile ends
##       player-left, or for a host on the web is away. The adapter's clock
##       running ahead of its connection's still ends player-left.
##   A13 a reload (disconnected, back, then "lobby") is not a leave: the stack
##       fails at 15 s and the match ends connection-lost at once.
##   A14 a row that was not in the match at its first segment (a spectator)
##       leaves the game or the room, and nothing ends.
##   A15 bind() twice rebinds cleanly, also with a wait in progress: the
##       members, the leave settles and the wait start afresh.
##   A16 the host role moves to the guest (contract rule 3.4c; the platform
##       drops the old host and names the guest host in one roster): host-left
##       with the old host's name at once, on the web too, ended once, and the
##       stack failing after it changes nothing.
##
## Exit codes: 0 = every check passed, 1 = at least one failed.
extends SceneTree

var _failures := 0
var _checks := 0


func _initialize() -> void:
	print("== G23 rollback adapter ==")
	_case_a1_first_segment_live()
	_case_a2_link_rebuild()
	_case_a3_failure()
	_case_a4_host_left()
	_case_a5_failure_before_start()
	_case_a6_recovery_before_start()
	_case_a7_close()
	_case_a8_transport_from_controller()
	_case_a9_player_states()
	_case_a10_guest_left_game()
	_case_a11_host_left_game()
	_case_a12_failure_while_settling()
	_case_a13_reload_is_not_a_leave()
	_case_a14_spectator_leaves()
	_case_a15_rebind()
	_case_a16_host_role_moves()
	if _failures == 0:
		print("COUCH_ROLLBACK_ADAPTER_OK: %d check(s)" % _checks)
	else:
		printerr("G23 rollback adapter: %d of %d checks FAILED" % [_failures, _checks])
	quit(0 if _failures == 0 else 1)


# --- harness -------------------------------------------------------------------

## A peer: `me` is "host" or "g1". Off the web unless `platform` says so.
func _make(me: String, platform: String = "mock", with_link: bool = true) -> Dictionary:
	var lobby := _Lobby.new(me)
	lobby.am_host = me == "host"
	lobby.rows = _rows()
	var controller := _Controller.new()
	var link: _Link = _Link.new() if with_link else null
	if not with_link:
		controller.transport = _Link.new()
	var adapter := CouchRollbackAdapter.new()
	adapter.platform = platform
	adapter.log_enabled = false
	adapter.overlay_enabled = false
	var states: Array = []
	adapter.poll(0)
	adapter.bind(controller, link, lobby)
	adapter.connection.state_changed.connect(func(s: String, r: String) -> void: states.append([s, r]))
	return {"a": adapter, "c": controller, "k": link if with_link else controller.transport, "l": lobby, "states": states}


func _rows(host_status: String = "playing", guest_status: String = "playing") -> Array:
	return [
		{"user_id": "host", "username": "Hana", "role": "host", "status": host_status},
		{"user_id": "g1", "username": "Gus", "role": "guest", "status": guest_status},
	]


## Time moves to `now_ms`, then the roster reads `rows`.
func _at(u: Dictionary, now_ms: int, rows: Variant = null) -> void:
	(u["a"] as CouchRollbackAdapter).poll(now_ms)
	if rows != null:
		(u["l"] as _Lobby).set_rows(rows)


func _end(u: Dictionary) -> String:
	return (u["a"] as CouchRollbackAdapter).connection.end_reason


func _start(u: Dictionary) -> void:
	(u["c"] as _Controller).segment_started.emit(0, RefCounted.new())


func _state(u: Dictionary) -> String:
	return (u["a"] as CouchRollbackAdapter).connection.state


func _free(u: Dictionary) -> void:
	(u["a"] as CouchRollbackAdapter).free()


# --- cases -----------------------------------------------------------------------

func _case_a1_first_segment_live() -> void:
	for me in ["host", "g1"]:
		var u := _make(me)
		var a: CouchRollbackAdapter = u["a"]
		_check(_state(u) == CouchConnection.STATE_CONNECTING, "A1 %s: connecting before the first segment" % me)
		var started: Array = []
		a.session_started.connect(func(epoch: int, is_host: bool, slot: int, peer: String, peer_name: String) -> void: started.append([epoch, is_host, slot, peer, peer_name]))
		_start(u)
		_check(_state(u) == CouchConnection.STATE_LIVE, "A1 %s: live at the first segment, with no snapshot to wait for (got %s)" % [me, _state(u)])
		var peer := "g1" if me == "host" else "host"
		var peer_name := "Gus" if me == "host" else "Hana"
		_check(started == [[0, me == "host", 0 if me == "host" else 1, peer, peer_name]], "A1 %s: session_started names the role, slot and other player (got %s)" % [me, started])
		_check(a.connection.is_host == (me == "host"), "A1 %s: the connection knows the role" % me)
		_check(a.connection.require_datagram, "A1 %s: the rollback profile always requires datagrams, so a TCP relay is warned about" % me)
		(u["c"] as _Controller).segment_started.emit(1, RefCounted.new())
		_check(started.size() == 1 and u["states"] == [[CouchConnection.STATE_LIVE, ""]], "A1 %s: a level transition reports nothing (got %s)" % [me, u["states"]])
		_free(u)


func _case_a2_link_rebuild() -> void:
	var u := _make("g1")
	var a: CouchRollbackAdapter = u["a"]
	var k: _Link = u["k"]
	var stops: Array = []
	a.session_stopped.connect(func(r: String) -> void: stops.append(r))
	_start(u)
	a.poll(1000)
	k.peer_recovery_started.emit("host", 1)
	k.peer_recovery_started.emit("host", 1)
	_check(stops == [CouchRollbackAdapter.STOP_LINK_REBUILD], "A2 one link-rebuild stop per rebuild (got %s)" % [stops])
	_check(_state(u) == CouchConnection.STATE_RECONNECTING and a.connection.reason == CouchRollbackAdapter.STOP_LINK_REBUILD, "A2 reconnecting (link-rebuild) (got %s / %s)" % [_state(u), a.connection.reason])
	a.poll(1500)
	_check(a.connection.overlay_lines().is_empty(), "A2 nothing on the overlay for the first second")
	a.poll(2100)
	_check(a.connection.overlay_lines() == ["Reconnecting…"], "A2 the overlay says Reconnecting… after a second (got %s)" % [a.connection.overlay_lines()])
	k.peer_recovered.emit("host", 1, 1100)
	_check(_state(u) == CouchConnection.STATE_LIVE, "A2 live again when the link is back")
	k.peer_recovered.emit("host", 1, 1100)
	_check(u["states"].size() == 3, "A2 a second recovered changes nothing (got %s)" % [u["states"]])
	k.peer_recovery_started.emit("host", 1)
	k.peer_recovered.emit("host", 1, 300)
	_check(u["states"].size() == 5 and _state(u) == CouchConnection.STATE_LIVE, "A2 a second rebuild goes round again (got %s)" % [u["states"]])
	_free(u)


func _case_a3_failure() -> void:
	var u := _make("host")
	var a: CouchRollbackAdapter = u["a"]
	_start(u)
	(u["c"] as _Controller).segment_failed.emit("session_failed: peer lost: g1")
	_check(_state(u) == CouchConnection.STATE_ENDED and a.connection.end_reason == CouchConnection.END_CONNECTION_LOST, "A3 a failure ends connection-lost (got %s / %s)" % [_state(u), a.connection.end_reason])
	_check(a.failure_reason == "session_failed: peer lost: g1", "A3 the raw reason is kept (got %s)" % a.failure_reason)
	(u["k"] as _Link).transport_failed.emit("later")
	_check(a.failure_reason == "session_failed: peer lost: g1" and u["states"].size() == 2, "A3 only the first failure counts")
	_free(u)
	u = _make("g1")
	_start(u)
	(u["k"] as _Link).transport_failed.emit("peer host connect timeout")
	_check(_state(u) == CouchConnection.STATE_ENDED and (u["a"] as CouchRollbackAdapter).failure_reason == "peer host connect timeout", "A3 a transport failure ends it too")
	_check((u["a"] as CouchRollbackAdapter).connection.end_reason == CouchConnection.END_CONNECTION_LOST, "A3 with the host still in the lobby a guest's failure is connection-lost, not host-left (got %s)" % (u["a"] as CouchRollbackAdapter).connection.end_reason)
	_free(u)


func _case_a4_host_left() -> void:
	var u := _make("g1")
	_start(u)
	(u["l"] as _Lobby).set_rows([_rows()[1]])
	(u["c"] as _Controller).segment_failed.emit("session_failed: peer lost: host")
	_check((u["a"] as CouchRollbackAdapter).connection.end_reason == CouchConnection.END_HOST_LEFT, "A4 off the web: the host left (got %s)" % (u["a"] as CouchRollbackAdapter).connection.end_reason)
	_free(u)
	u = _make("g1", "web")
	_start(u)
	(u["l"] as _Lobby).set_rows([_rows()[1]])
	(u["c"] as _Controller).segment_failed.emit("session_failed: peer lost: host")
	_check(_state(u) == CouchConnection.STATE_RECONNECTING and (u["a"] as CouchRollbackAdapter).connection.reason == CouchConnection.REASON_HOST_AWAY, "A4 on the web: the host is away, as the platform shows it (got %s / %s)" % [_state(u), (u["a"] as CouchRollbackAdapter).connection.reason])
	_free(u)
	# A guest that left, seen by the host: not host-left. Out of the room is
	# gone at once, so the match ends before the stack fails.
	u = _make("host")
	_start(u)
	(u["l"] as _Lobby).set_rows([_rows()[0]])
	(u["c"] as _Controller).segment_failed.emit("session_failed: peer lost: g1")
	_check(_end(u) == "player-left", "A4 the host whose guest left ends player-left (got %s)" % _end(u))
	_free(u)


func _case_a5_failure_before_start() -> void:
	var u := _make("g1")
	(u["c"] as _Controller).segment_failed.emit("timeout waiting for transport_ready")
	_check(_state(u) == CouchConnection.STATE_ENDED and (u["a"] as CouchRollbackAdapter).connection.end_reason == CouchConnection.END_CONNECTION_LOST, "A5 a failure before the first segment ends connection-lost (got %s)" % _state(u))
	_free(u)


func _case_a6_recovery_before_start() -> void:
	var u := _make("g1")
	(u["k"] as _Link).peer_recovery_started.emit("host", 1)
	(u["k"] as _Link).peer_recovered.emit("host", 1, 10)
	_check(_state(u) == CouchConnection.STATE_CONNECTING and u["states"].is_empty(), "A6 recovery before the first segment is ignored (got %s)" % [u["states"]])
	_start(u)
	_check(_state(u) == CouchConnection.STATE_LIVE, "A6 and the first segment still makes it live")
	_free(u)


func _case_a7_close() -> void:
	var u := _make("g1")
	var a: CouchRollbackAdapter = u["a"]
	var c: _Controller = u["c"]
	var k: _Link = u["k"]
	var l: _Lobby = u["l"]
	_start(u)
	var old := a.connection
	a.close()
	_check(old.state == CouchConnection.STATE_ENDED and old.end_reason == CouchConnection.END_LEFT, "A7 close() ends left")
	var still := 0
	for pair in [[c, "segment_started"], [c, "segment_failed"], [k, "peer_recovery_started"], [k, "peer_recovered"], [k, "transport_failed"], [l, "players_changed"]]:
		still += (pair[0] as Object).get_signal_connection_list(pair[1]).size()
	_check(still == 0, "A7 every signal is released (%d left)" % still)
	k.peer_recovery_started.emit("host", 1)
	_check(old.state == CouchConnection.STATE_ENDED, "A7 nothing after close() changes it")
	_free(u)


func _case_a8_transport_from_controller() -> void:
	var u := _make("g1", "mock", false)
	_start(u)
	(u["k"] as _Link).peer_recovery_started.emit("host", 1)
	_check(_state(u) == CouchConnection.STATE_RECONNECTING, "A8 the controller's transport is read when no link is given")
	_free(u)


func _case_a9_player_states() -> void:
	var u := _make("host")
	var a: CouchRollbackAdapter = u["a"]
	_start(u)
	(u["l"] as _Lobby).set_rows(_rows("playing", "disconnected"))
	a.poll(5000)
	_check(a.connection.get_player_state("g1") == CouchConnection.PLAYER_CONNECTED, "A9 an away guest is not away for 10 s")
	a.poll(10_001)
	_check(a.connection.get_player_state("g1") == CouchConnection.PLAYER_AWAY, "A9 then it is away")
	_free(u)


func _case_a10_guest_left_game() -> void:
	var u := _make("host")
	var a: CouchRollbackAdapter = u["a"]
	var stops: Array = []
	a.session_stopped.connect(func(r: String) -> void: stops.append(r))
	_start(u)
	# The guest's game unloads: the link drops and its row reads "lobby".
	_at(u, 1000, _rows("playing", "lobby"))
	(u["k"] as _Link).peer_recovery_started.emit("g1", 2)
	_at(u, 3999)
	_check(_state(u) == CouchConnection.STATE_RECONNECTING, "A10 still reconnecting while the leave settles (got %s)" % _state(u))
	_at(u, 4000)
	_check(_state(u) == CouchConnection.STATE_ENDED and _end(u) == "player-left", "A10 the host ends player-left once the guest counts as gone, at 3 s (got %s / %s)" % [_state(u), _end(u)])
	_check(stops == [CouchRollbackAdapter.STOP_LINK_REBUILD, "player-left"], "A10 the adapter's stop is player-left (got %s)" % [stops])
	_check(a.connection.overlay_lines() == ["Gus left the game"], "A10 the words name the guest who left (got %s)" % [a.connection.overlay_lines()])
	_check(a.failure_reason == "player-gone: g1", "A10 failure_reason says the adapter ended it for a gone player (got %s)" % a.failure_reason)
	(u["c"] as _Controller).segment_failed.emit("session_failed: peer lost: g1")
	_check(a.failure_reason == "player-gone: g1" and _end(u) == "player-left" and u["states"].size() == 3, "A10 the stack failing later changes nothing (got %s, %s)" % [a.failure_reason, u["states"]])
	_free(u)
	# On the web the platform shows the words, but the end reason is the same.
	u = _make("host", "web")
	_start(u)
	_at(u, 1000, _rows("playing", "lobby"))
	_at(u, 4000)
	_check(_end(u) == "player-left", "A10 on the web the host ends player-left too (got %s)" % _end(u))
	_free(u)


func _case_a11_host_left_game() -> void:
	for platform in ["mock", "web"]:
		var u := _make("g1", platform)
		var a: CouchRollbackAdapter = u["a"]
		_start(u)
		_at(u, 1000, _rows("lobby", "playing"))
		_at(u, 3999)
		_check(_state(u) == CouchConnection.STATE_LIVE, "A11[%s] live while the host's leave settles (got %s)" % [platform, _state(u)])
		_at(u, 4000)
		_check(_end(u) == CouchConnection.END_HOST_LEFT, "A11[%s] the host left the game: host-left, not host-away (got %s / %s)" % [platform, _state(u), a.connection.reason])
		_check(platform == "web" or a.connection.overlay_lines() == ["Hana left the game"], "A11[%s] with the host's name (got %s)" % [platform, a.connection.overlay_lines()])
		_check(a.failure_reason == "player-gone: host", "A11[%s] failure_reason names the host (got %s)" % [platform, a.failure_reason])
		_free(u)


func _case_a12_failure_while_settling() -> void:
	# The link fails fast, while the guest's leave is still settling.
	var u := _make("host")
	var a: CouchRollbackAdapter = u["a"]
	_start(u)
	_at(u, 1000, _rows("playing", "lobby"))
	_at(u, 2000)
	(u["c"] as _Controller).segment_failed.emit("session_failed: peer lost: g1")
	_check(_state(u) == CouchConnection.STATE_LIVE, "A12 a failure during the settle waits for it (got %s / %s)" % [_state(u), _end(u)])
	_at(u, 3999)
	_check(_state(u) == CouchConnection.STATE_LIVE, "A12 still waiting just before the settle ends (got %s)" % _state(u))
	_at(u, 4000)
	_check(_end(u) == "player-left", "A12 then ends player-left (got %s)" % _end(u))
	_check(a.connection.overlay_lines() == ["Gus left the game"], "A12 with the guest's name (got %s)" % [a.connection.overlay_lines()])
	_check(a.failure_reason == "session_failed: peer lost: g1", "A12 the stack failed, so failure_reason is its own words (got %s)" % a.failure_reason)
	_free(u)
	# The row goes back before the settle ends: the leave never happened.
	for back in ["playing", "disconnected"]:
		u = _make("host")
		_start(u)
		_at(u, 1000, _rows("playing", "lobby"))
		_at(u, 2000)
		(u["k"] as _Link).transport_failed.emit("peer g1 connect timeout")
		_at(u, 2500, _rows("playing", back))
		_check(_end(u) == CouchConnection.END_CONNECTION_LOST, "A12 a row back to %s before the settle ends: connection-lost at once (got %s / %s)" % [back, _state(u), _end(u)])
		_at(u, 4000)
		_check(_end(u) == CouchConnection.END_CONNECTION_LOST, "A12 and stays connection-lost after %s (got %s)" % [back, _end(u)])
		_free(u)
	# The host's deliberate leave, seen by the guest off the web: host-left.
	u = _make("g1")
	a = u["a"]
	_start(u)
	_at(u, 1000, _rows("lobby", "playing"))
	_at(u, 2000)
	(u["c"] as _Controller).segment_failed.emit("session_failed: peer lost: host")
	_check(_state(u) == CouchConnection.STATE_LIVE, "A12 a guest waits on its host's leave too (got %s / %s)" % [_state(u), _end(u)])
	_at(u, 4000)
	_check(_end(u) == CouchConnection.END_HOST_LEFT and a.connection.overlay_lines() == ["Hana left the game"], "A12 the wait ends host-left for the host (got %s, %s)" % [_end(u), a.connection.overlay_lines()])
	_free(u)
	# The guest leaves the room during the wait, off the web: gone at once.
	u = _make("host")
	a = u["a"]
	_start(u)
	_at(u, 1000, _rows("playing", "lobby"))
	_at(u, 2000)
	(u["c"] as _Controller).segment_failed.emit("session_failed: peer lost: g1")
	_at(u, 2500, [_rows()[0]])
	_check(_end(u) == "player-left" and a.connection.overlay_lines() == ["Gus left the game"], "A12 a member out of the room during the wait: player-left at once (got %s / %s)" % [_state(u), _end(u)])
	_check(a.failure_reason == "session_failed: peer lost: g1", "A12 with the stack's words (got %s)" % a.failure_reason)
	_free(u)
	# On the web a host out of the roster is away, even mid-wait.
	u = _make("g1", "web")
	a = u["a"]
	_start(u)
	_at(u, 1000, _rows("lobby", "playing"))
	_at(u, 2000)
	(u["c"] as _Controller).segment_failed.emit("session_failed: peer lost: host")
	_at(u, 2500, [_rows()[1]])
	_check(_state(u) == CouchConnection.STATE_RECONNECTING and a.connection.reason == CouchConnection.REASON_HOST_AWAY, "A12 on the web a host out of the roster during the wait is away, as for any failure (got %s / %s)" % [_state(u), a.connection.reason if _state(u) != CouchConnection.STATE_ENDED else _end(u)])
	_free(u)
	# In the tree the connection polls its own clock after the adapter, so the
	# adapter's settle can end a moment before the connection's gone.
	u = _make("host")
	a = u["a"]
	_start(u)
	a.poll(1000)
	a.connection.poll(1001)
	(u["l"] as _Lobby).set_rows(_rows("playing", "lobby"))
	_at(u, 2000)
	(u["c"] as _Controller).segment_failed.emit("session_failed: peer lost: g1")
	_at(u, 4000)
	_check(_end(u) == "player-left", "A12 the adapter's settle ending before its connection's still ends player-left (got %s / %s)" % [_state(u), _end(u)])
	_at(u, 4001)
	_check(_end(u) == "player-left" and a.connection.overlay_lines() == ["Gus left the game"], "A12 and the connection's gone a moment later changes nothing (got %s, %s)" % [_end(u), a.connection.overlay_lines()])
	_free(u)


func _case_a13_reload_is_not_a_leave() -> void:
	var u := _make("host")
	var a: CouchRollbackAdapter = u["a"]
	_start(u)
	# The guest reloads: away, back, then "lobby" until its game has loaded.
	_at(u, 1000, _rows("playing", "disconnected"))
	(u["k"] as _Link).peer_recovery_started.emit("g1", 2)
	_at(u, 3000, _rows("playing", "playing"))
	_at(u, 4000, _rows("playing", "lobby"))
	_at(u, 15_999)
	_check(_state(u) == CouchConnection.STATE_RECONNECTING and a.connection.get_player_state("g1") != CouchConnection.PLAYER_GONE, "A13 a reloading guest is not gone (got %s / %s)" % [_state(u), a.connection.get_player_state("g1")])
	_at(u, 16_000)
	(u["c"] as _Controller).segment_failed.emit("session_failed: peer lost: g1")
	_check(_end(u) == CouchConnection.END_CONNECTION_LOST, "A13 the stack fails at 15 s: connection-lost at once, not a wait (got %s / %s)" % [_state(u), _end(u)])
	_check(a.failure_reason == "session_failed: peer lost: g1", "A13 the stack's words (got %s)" % a.failure_reason)
	# The guest never loads again: its reload settle runs out at 64 s.
	_at(u, 64_000)
	_check(a.connection.get_player_state("g1") == CouchConnection.PLAYER_GONE and _end(u) == CouchConnection.END_CONNECTION_LOST and a.left_player_name.is_empty(), "A13 a gone after the end changes nothing (got %s / %s / %s)" % [a.connection.get_player_state("g1"), _end(u), a.left_player_name])
	_free(u)


func _case_a14_spectator_leaves() -> void:
	var spectator := {"user_id": "s1", "username": "Sia", "role": "guest", "status": "playing"}
	var left := spectator.duplicate()
	left["status"] = "lobby"
	var u := _make("host")
	var a: CouchRollbackAdapter = u["a"]
	_start(u)
	# Sia arrives after the first segment, so she is not in the match.
	_at(u, 1000, _rows() + [spectator])
	_at(u, 2000, _rows() + [left])
	_at(u, 5000)
	_check(a.connection.get_player_state("s1") == CouchConnection.PLAYER_GONE and _state(u) == CouchConnection.STATE_LIVE, "A14 a spectator who left the game is gone, and the match goes on (got %s / %s)" % [a.connection.get_player_state("s1"), _state(u)])
	_at(u, 6000, _rows() + [spectator])
	_at(u, 7000, _rows())
	_check(_state(u) == CouchConnection.STATE_LIVE, "A14 a spectator who left the room ends nothing (got %s)" % _state(u))
	_free(u)
	# A spectator's leave settling when the stack fails is no reason to wait.
	u = _make("host")
	_start(u)
	_at(u, 1000, _rows() + [spectator])
	_at(u, 2000, _rows() + [left])
	_at(u, 3000)
	(u["c"] as _Controller).segment_failed.emit("session_failed: peer lost: g1")
	_check(_end(u) == CouchConnection.END_CONNECTION_LOST, "A14 a failure while a spectator's leave settles: connection-lost at once (got %s / %s)" % [_state(u), _end(u)])
	_free(u)


func _case_a15_rebind() -> void:
	var u := _make("g1")
	var a: CouchRollbackAdapter = u["a"]
	_start(u)
	var first := a.connection
	var c2 := _Controller.new()
	var k2 := _Link.new()
	a.bind(c2, k2, u["l"])
	_check(a.connection != first and a.connection.state == CouchConnection.STATE_CONNECTING, "A15 a second bind starts a fresh connection")
	_check(not is_instance_valid(first) and a.get_child_count() == 1, "A15 the old connection is freed (children: %d)" % a.get_child_count())
	(u["k"] as _Link).peer_recovery_started.emit("host", 1)
	_check(a.connection.state == CouchConnection.STATE_CONNECTING, "A15 the old link is no longer read")
	c2.segment_started.emit(0, RefCounted.new())
	_check(a.connection.state == CouchConnection.STATE_LIVE, "A15 the new controller is")
	_free(u)
	# Rebind while a failure waits on g1's leave, onto another lobby.
	var gil := {"user_id": "g2", "username": "Gil", "role": "guest", "status": "playing"}
	u = _make("host")
	a = u["a"]
	(u["l"] as _Lobby).set_rows(_rows() + [gil])
	_start(u)
	_at(u, 1000, _rows("playing", "lobby") + [gil])
	_at(u, 2000)
	(u["c"] as _Controller).segment_failed.emit("session_failed: peer lost: g1")
	_at(u, 2500)
	# The new lobby: Gil is back in the room and hasn't loaded the game yet.
	var gil_arriving := gil.duplicate()
	gil_arriving["status"] = "lobby"
	var l2 := _Lobby.new("host")
	l2.am_host = true
	l2.rows = [_rows()[0], gil_arriving]
	var c3 := _Controller.new()
	a.bind(c3, _Link.new(), l2)
	_at(u, 2600)
	c3.segment_started.emit(0, RefCounted.new())
	_at(u, 2700)
	_check(a.connection.state == CouchConnection.STATE_LIVE, "A15 the old wait is gone after a rebind (got %s / %s)" % [a.connection.state, a.connection.end_reason])
	# Gus, a member of the old match only, joins and leaves the new room.
	l2.set_rows([_rows()[0], gil_arriving, _rows()[1]])
	_at(u, 2800)
	l2.set_rows([_rows()[0], gil_arriving])
	_check(a.connection.state == CouchConnection.STATE_LIVE, "A15 the old match's members are not the new one's (got %s / %s)" % [a.connection.state, a.connection.end_reason])
	_at(u, 3000)
	c3.segment_failed.emit("session_failed: peer lost: g2")
	_check(a.connection.end_reason == CouchConnection.END_CONNECTION_LOST, "A15 an arriving row isn't settling a leave: the old binding's leave settles are gone (got %s / %s)" % [a.connection.state, a.connection.end_reason])
	_free(u)


func _case_a16_host_role_moves() -> void:
	for platform in ["mock", "web"]:
		var u := _make("g1", platform)
		var a: CouchRollbackAdapter = u["a"]
		_start(u)
		(u["l"] as _Lobby).am_host = true
		_at(u, 1000, [{"user_id": "g1", "username": "Gus", "role": "host", "status": "playing"}])
		_check(_end(u) == CouchConnection.END_HOST_LEFT and CouchConnection.describe_end(_end(u), a.connection._host_name) == "Hana left the game", "A16[%s] the host role moved to the guest: host-left with the old host's name, at once (got %s / %s)" % [platform, _state(u), _end(u)])
		(u["c"] as _Controller).segment_failed.emit("session_failed: peer lost: host")
		_at(u, 70_000)
		var ends: Array = (u["states"] as Array).filter(func(s): return s[0] == CouchConnection.STATE_ENDED)
		_check(ends == [[CouchConnection.STATE_ENDED, CouchConnection.END_HOST_LEFT]], "A16[%s] ended once, and the stack failing after it changes nothing (got %s)" % [platform, u["states"]])
		_free(u)


func _check(ok: bool, label: String) -> void:
	_checks += 1
	if ok:
		print("  PASS: " + label)
	else:
		_failures += 1
		printerr("  FAIL: " + label)


# --- doubles -----------------------------------------------------------------------

## RollbackSessionController's signals (addons/rollback/net/session_controller.gd).
class _Controller extends RefCounted:
	signal segment_started(seg_index: int, session: Object)
	signal segment_failed(reason: String)
	signal peer_ready(peer_id: String)
	var transport: Object = null


## WebRTCMultiplayerConnection's signals (webrtc/webrtc_multiplayer_connection.gd).
class _Link extends RefCounted:
	signal peer_ready(peer_id: String, net_id: int)
	signal peer_lost(peer_id: String, net_id: int)
	signal peer_recovery_started(peer_id: String, net_id: int)
	signal peer_recovered(peer_id: String, net_id: int, duration_ms: int)
	signal transport_failed(reason: String)


class _Lobby extends RefCounted:
	signal players_changed(players: Array)
	var rows: Array = []
	var me_id: String
	var am_host: bool = false

	func _init(me: String) -> void:
		me_id = me

	func set_rows(value: Array) -> void:
		rows = value
		players_changed.emit(rows)

	func get_players() -> Array:
		return rows

	func get_me() -> Variant:
		return {"user_id": me_id}

	func is_host() -> bool:
		return am_host
