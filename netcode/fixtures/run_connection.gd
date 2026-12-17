## G20: CouchConnection, the one connection state every game reports.
##
##   godot --headless --script res://addons/couch-games-sdk/netcode/fixtures/run_connection.gd
##
## Real code under test: CouchConnection (and, in E, CouchSession,
## CouchLobbyTransport and CouchEnvelope). The session and lobby are scripted:
## their signals are emitted directly, as CouchSession and CouchLobby emit them.
## Time is explicit: every case drives poll(now_ms), so no check sleeps.
##
##   C  connection states: host, guest, resync reasons, host-left off and on
##      the web, the hold timeout, the lobby's own states, ending once, and
##      the Steam backend's own order when the host leaves (C9).
##   P  player states: away only after the 10 s quiet stretch, back, gone,
##      newcomers, the local player never reported, the away host on the web,
##      and a player who left the game but stayed in the room (P4).
##   H  the host role moves to another member while a session runs (contract
##      rule 3.4c): every member ends host-left with the old host's name, the
##      new host included, on the web and off it; the first roster, a host
##      only away, and a role that never moves end nothing; rows with no
##      `role` are read through get_host().
##   T  player-facing text and the overlay's lines: nothing on the web, delays,
##      every end reason described, player-left with the leaving player's name.
##   W  the hand-wired warning: bind() marks a real CouchSession as bound.
##   D  datagram paths: with require_datagram on, a selected path that isn't
##      UDP is reported once per path, at PATH_CHECK_MS, only while a session
##      is up; nothing when it's off, unknown, UDP, or the connection ended.
##      bind() finds the source on the CouchGames autoload.
##   E  end to end: a guest whose real session resyncs after a restart goes
##      live -> reconnecting -> syncing -> live.
##
## Exit codes: 0 = every check passed, 1 = at least one failed.
extends SceneTree

const C := preload("res://addons/couch-games-sdk/netcode/connection.gd")

var _failures := 0
var _checks := 0


func _initialize() -> void:
	print("== G20 connection ==")
	_case_c1_host()
	_case_c2_guest_resyncs()
	_case_c3_host_left_off_web()
	_case_c4_host_left_on_web()
	_case_c5_hold_timeout()
	_case_c6_lobby_states()
	_case_c7_stop_reasons()
	_case_c8_close()
	_case_c9_steam_host_left()
	_case_p1_away_after_quiet()
	_case_p2_gone_and_new()
	_case_p3_host_away_on_web()
	_case_p4_left_game()
	_case_h1_guest_on_web()
	_case_h2_new_host_on_web()
	_case_h3_three_members_off_web()
	_case_h4_no_move()
	_case_h5_roleless_rows()
	_case_t1_text()
	_case_t2_overlay_lines()
	_case_t3_overlay_node()
	_case_w1_bound()
	_case_e1_real_session()
	_case_w2_warns_once_in_a_game()
	_case_d1_stream_path()
	_case_d2_off_and_unknown()
	_case_d3_describe()
	_case_d4_autoload_source()
	if _failures == 0:
		print("COUCH_CONNECTION_OK: %d check(s)" % _checks)
	else:
		printerr("G20 connection: %d of %d checks FAILED" % [_failures, _checks])
	quit(0 if _failures == 0 else 1)


# --- harness -------------------------------------------------------------------

func _make(platform: String, me: String = "g1", rows: Array = []) -> Dictionary:
	var session := _Session.new()
	var lobby := _Lobby.new(me)
	var connection: CouchConnection = C.new()
	connection.platform = platform
	connection.log_enabled = false
	connection.overlay_enabled = false
	var states: Array = []
	var players: Array = []
	connection.state_changed.connect(func(state: String, reason: String) -> void: states.append([state, reason]))
	connection.player_state_changed.connect(func(id: String, state: String) -> void: players.append([id, state]))
	connection.poll(0)
	if not rows.is_empty():
		lobby.rows = rows
	connection.bind(session, lobby)
	return {"c": connection, "s": session, "l": lobby, "states": states, "players": players}


func _rows_host_guest(guest_status: String = "playing") -> Array:
	return [
		{"user_id": "host", "username": "Hana", "role": "host", "status": "playing"},
		{"user_id": "g1", "username": "Gus", "role": "guest", "status": guest_status},
	]


func _start_guest(u: Dictionary) -> void:
	(u["s"] as _Session).session_started.emit(1, false, 1, "host", "Hana")
	(u["s"] as _Session).snapshot_received.emit({"world": 1})


func _last(u: Dictionary) -> Array:
	var states: Array = u["states"]
	return states[-1] if not states.is_empty() else []


func _free(u: Dictionary) -> void:
	(u["c"] as CouchConnection).free()


# --- C: connection states ------------------------------------------------------

func _case_c1_host() -> void:
	var u := _make("mock", "host", _rows_host_guest())
	var c: CouchConnection = u["c"]
	_check(c.state == CouchConnection.STATE_CONNECTING, "C1 a bound connection starts connecting (got %s)" % c.state)
	(u["s"] as _Session).session_started.emit(7, true, 0, "g1", "Gus")
	_check(c.state == CouchConnection.STATE_LIVE, "C1 the host is live as soon as its session starts (got %s)" % c.state)
	_check(c.is_host, "C1 the connection knows it hosts")
	for reason in ["roster-too-small", "authorized-peer-left", "reroute"]:
		(u["s"] as _Session).session_stopped.emit(reason)
		_check(c.state == CouchConnection.STATE_LIVE, "C1 a host stays live through %s: its world runs on (got %s)" % [reason, c.state])
	(u["s"] as _Session).session_started.emit(8, true, 0, "g2", "Gia")
	_check(u["states"] == [[CouchConnection.STATE_LIVE, ""]], "C1 one state change in all, no repeats (got %s)" % [u["states"]])
	_free(u)


func _case_c2_guest_resyncs() -> void:
	var u := _make("mock", "g1", _rows_host_guest())
	var c: CouchConnection = u["c"]
	var s: _Session = u["s"]
	s.session_started.emit(1, false, 1, "host", "Hana")
	_check(c.state == CouchConnection.STATE_SYNCING, "C2 a guest syncs until its first snapshot (got %s)" % c.state)
	s.snapshot_received.emit({"world": 1})
	_check(c.state == CouchConnection.STATE_LIVE, "C2 the first snapshot makes the guest live (got %s)" % c.state)
	s.snapshot_received.emit({"world": 2})
	_check(u["states"].size() == 2, "C2 later snapshots change nothing (got %s)" % [u["states"]])
	for reason in ["link-reset", "host-restarted", "steam-link-gap", "role-changed"]:
		s.session_stopped.emit(reason)
		_check(_last(u) == [CouchConnection.STATE_RECONNECTING, reason], "C2 %s puts the guest in reconnecting with that reason (got %s)" % [reason, _last(u)])
		s.session_started.emit(2, false, 1, "host", "Hana")
		_check(c.state == CouchConnection.STATE_SYNCING, "C2 after %s the restarted session syncs (got %s)" % [reason, c.state])
		s.snapshot_received.emit({"world": 3})
		_check(c.state == CouchConnection.STATE_LIVE, "C2 after %s the next snapshot makes it live (got %s)" % [reason, c.state])
	_free(u)


func _case_c3_host_left_off_web() -> void:
	for platform in ["mock", "local", "steam"]:
		var u := _make(platform, "g1", _rows_host_guest())
		var c: CouchConnection = u["c"]
		_start_guest(u)
		(u["s"] as _Session).session_stopped.emit("host-left")
		_check(c.state == CouchConnection.STATE_ENDED and c.end_reason == CouchConnection.END_HOST_LEFT, "C3[%s] off the web, host-left ends with host-left (got %s %s)" % [platform, c.state, c.end_reason])
		var count: int = u["states"].size()
		(u["s"] as _Session).session_started.emit(2, false, 1, "host", "Hana")
		(u["s"] as _Session).snapshot_received.emit({})
		c.poll(10_000_000)
		_check(u["states"].size() == count and c.state == CouchConnection.STATE_ENDED, "C3[%s] nothing moves an ended connection (got %s)" % [platform, u["states"]])
		_free(u)


func _case_c4_host_left_on_web() -> void:
	var u := _make("web", "g1", _rows_host_guest())
	var c: CouchConnection = u["c"]
	_start_guest(u)
	(u["l"] as _Lobby).set_rows([_rows_host_guest()[1]])
	(u["s"] as _Session).session_stopped.emit("host-left")
	_check(_last(u) == [CouchConnection.STATE_RECONNECTING, CouchConnection.REASON_HOST_AWAY], "C4 on the web, host-left while still running is the host away (got %s)" % [_last(u)])
	(u["l"] as _Lobby).set_rows(_rows_host_guest())
	(u["s"] as _Session).session_started.emit(1, false, 1, "host", "Hana")
	_check(c.state == CouchConnection.STATE_SYNCING, "C4 the host back restarts the guest's session: syncing (got %s)" % c.state)
	(u["s"] as _Session).snapshot_received.emit({"world": 9})
	_check(c.state == CouchConnection.STATE_LIVE, "C4 and live again on its snapshot (got %s)" % c.state)
	# A guest that loses its own row as well is not the host away.
	var v := _make("web", "g1", _rows_host_guest())
	_start_guest(v)
	(v["s"] as _Session).session_stopped.emit("roster-too-small")
	_check(_last(v) == [CouchConnection.STATE_RECONNECTING, "roster-too-small"], "C4 a guest's roster-too-small on the web waits too (got %s)" % [_last(v)])
	_free(u)
	_free(v)


func _case_c5_hold_timeout() -> void:
	var defaults := {"web": 65_000, "steam": 120_000, "local": 60_000, "mock": 60_000}
	for platform in defaults:
		var u := _make(platform, "g1", _rows_host_guest())
		var c: CouchConnection = u["c"]
		_check(c.hold_ms == defaults[platform], "C5[%s] the hold defaults to %d ms (got %d)" % [platform, defaults[platform], c.hold_ms])
		_start_guest(u)
		c.poll(1000)
		(u["s"] as _Session).session_stopped.emit("link-reset")
		c.poll(1000 + c.hold_ms - 1)
		_check(c.state == CouchConnection.STATE_RECONNECTING, "C5[%s] still reconnecting 1 ms inside the hold (got %s)" % [platform, c.state])
		c.poll(1000 + c.hold_ms)
		_check(c.state == CouchConnection.STATE_ENDED and c.end_reason == CouchConnection.END_RECONNECT_TIMED_OUT, "C5[%s] the hold running out ends reconnect-timed-out (got %s %s)" % [platform, c.state, c.end_reason])
		_free(u)
	# A reconnect that succeeds resets the clock.
	var w := _make("mock", "g1", _rows_host_guest())
	var wc: CouchConnection = w["c"]
	_start_guest(w)
	wc.poll(1000)
	(w["s"] as _Session).session_stopped.emit("link-reset")
	wc.poll(50_000)
	(w["s"] as _Session).session_started.emit(2, false, 1, "host", "Hana")
	(w["s"] as _Session).snapshot_received.emit({})
	wc.poll(70_000)
	(w["s"] as _Session).session_stopped.emit("link-reset")
	wc.poll(120_000)
	_check(wc.state == CouchConnection.STATE_RECONNECTING, "C5 each reconnect gets its own hold (got %s)" % wc.state)
	# A hold set by the game wins.
	var x := _make("mock", "g1", _rows_host_guest())
	var xc: CouchConnection = x["c"]
	xc.hold_ms = 5000
	_start_guest(x)
	(x["s"] as _Session).session_stopped.emit("link-reset")
	xc.poll(5000)
	_check(xc.end_reason == CouchConnection.END_RECONNECT_TIMED_OUT, "C5 a game-set hold is used (got %s)" % xc.end_reason)
	_free(w)
	_free(x)


func _case_c6_lobby_states() -> void:
	var u := _make("steam", "g1", _rows_host_guest())
	var c: CouchConnection = u["c"]
	_start_guest(u)
	(u["l"] as _Lobby).state_changed.emit("reconnecting")
	_check(_last(u) == [CouchConnection.STATE_RECONNECTING, CouchConnection.REASON_OWN_CONNECTION], "C6 the lobby reconnecting is your own connection (got %s)" % [_last(u)])
	(u["l"] as _Lobby).state_changed.emit("joined")
	_check(c.state == CouchConnection.STATE_LIVE, "C6 joined again returns to live (got %s)" % c.state)
	(u["l"] as _Lobby).state_changed.emit("failed")
	_check(c.state == CouchConnection.STATE_ENDED and c.end_reason == CouchConnection.END_CONNECTION_LOST, "C6 failed ends connection-lost (got %s %s)" % [c.state, c.end_reason])
	var v := _make("steam", "g1", _rows_host_guest())
	_start_guest(v)
	(v["l"] as _Lobby).state_changed.emit("leaving")
	_check((v["c"] as CouchConnection).end_reason == CouchConnection.END_LEFT, "C6 leaving ends left (got %s)" % (v["c"] as CouchConnection).end_reason)
	# A guest whose own link came back while its session was mid-resync syncs.
	var w := _make("steam", "g1", _rows_host_guest())
	_start_guest(w)
	(w["l"] as _Lobby).state_changed.emit("reconnecting")
	(w["s"] as _Session).session_stopped.emit("lobby-unavailable")
	_check((w["c"] as CouchConnection).state == CouchConnection.STATE_RECONNECTING, "C6 the session stopping while the lobby reconnects ends nothing (got %s)" % (w["c"] as CouchConnection).state)
	(w["s"] as _Session).session_stopped.emit("steam-link-gap")
	(w["l"] as _Lobby).state_changed.emit("joined")
	_check((w["c"] as CouchConnection).state == CouchConnection.STATE_RECONNECTING, "C6 joined while the session is still down stays reconnecting (got %s)" % (w["c"] as CouchConnection).state)
	(w["s"] as _Session).session_started.emit(2, false, 1, "host", "Hana")
	(w["s"] as _Session).snapshot_received.emit({})
	_check((w["c"] as CouchConnection).state == CouchConnection.STATE_LIVE, "C6 and live once resynced (got %s)" % (w["c"] as CouchConnection).state)
	# idle and joined before any session change nothing.
	var x := _make("web", "g1", _rows_host_guest())
	(x["l"] as _Lobby).state_changed.emit("idle")
	(x["l"] as _Lobby).state_changed.emit("joined")
	_check((x["states"] as Array).is_empty(), "C6 idle/joined while connecting change nothing (got %s)" % [x["states"]])
	_free(u)
	_free(v)
	_free(w)
	_free(x)


func _case_c7_stop_reasons() -> void:
	var u := _make("mock", "g1", _rows_host_guest())
	_start_guest(u)
	(u["s"] as _Session).session_stopped.emit("lobby-unavailable")
	_check((u["c"] as CouchConnection).end_reason == CouchConnection.END_CONNECTION_LOST, "C7 lobby-unavailable ends connection-lost (got %s)" % (u["c"] as CouchConnection).end_reason)
	var v := _make("mock", "g1", _rows_host_guest())
	_start_guest(v)
	(v["s"] as _Session).session_stopped.emit("stopped")
	_check((v["c"] as CouchConnection).end_reason == CouchConnection.END_LEFT, "C7 the driver's own stop ends left (got %s)" % (v["c"] as CouchConnection).end_reason)
	var w := _make("mock", "g1", _rows_host_guest())
	_start_guest(w)
	(w["s"] as _Session).session_stopped.emit("something-new")
	_check((w["c"] as CouchConnection).end_reason == CouchConnection.END_CONNECTION_LOST, "C7 an unknown reason ends connection-lost (got %s)" % (w["c"] as CouchConnection).end_reason)
	var x := _make("mock", "g1", _rows_host_guest())
	(x["s"] as _Session).session_stopped.emit("roster-too-small")
	_check((x["c"] as CouchConnection).state == CouchConnection.STATE_CONNECTING, "C7 a stop before any start leaves it connecting (got %s)" % (x["c"] as CouchConnection).state)
	_free(u)
	_free(v)
	_free(w)
	_free(x)


func _case_c8_close() -> void:
	var u := _make("mock", "g1", _rows_host_guest())
	var c: CouchConnection = u["c"]
	_start_guest(u)
	c.close()
	c.close()
	_check(_last(u) == [CouchConnection.STATE_ENDED, CouchConnection.END_LEFT] and u["states"].size() == 3, "C8 close() ends left exactly once (got %s)" % [u["states"]])
	_check(not (u["s"] as _Session).session_started.is_connected(c._on_session_started), "C8 close() lets go of the session")
	_free(u)


func _case_c9_steam_host_left() -> void:
	# The Steam backend's order when the lobby's original owner is gone
	# (steam_backend.gd _fail_membership): no roster naming Steam's new owner,
	# the lobby state host-left, the roster emptied, then failed. Before issue
	# 66 the state was leaving, which ended the match "left".
	for who in ["g1", "g2"]:
		var u := _make("steam", who, _rows_three())
		var c: CouchConnection = u["c"]
		_start_guest(u)
		var l: _Lobby = u["l"]
		l.state_changed.emit("host-left")
		l.set_rows([])
		l.state_changed.emit("failed")
		_check(_ended_host_left(c), "C9[%s] the Steam lobby losing its owner ends host-left, not left (got %s %s)" % [who, c.state, c.end_reason])
		_check(c.overlay_lines() == ["Hana left the game"] and _ends(u) == 1, "C9[%s] once, named for the old host (got %s, %s)" % [who, c.overlay_lines(), u["states"]])
		_free(u)
	# Before any session the host is read from the roster for the name.
	var v := _make("steam", "g2", _rows_three())
	(v["l"] as _Lobby).state_changed.emit("host-left")
	_check(_ended_host_left(v["c"]) and (v["c"] as CouchConnection).overlay_lines() == ["Hana left the game"], "C9 before a session the name comes from the roster (got %s)" % [(v["c"] as CouchConnection).overlay_lines()])
	# A recovery that finds the host gone: the backend dropped the roster when
	# the guest's own link went, long before. The session named no host.
	var r := _make("steam", "g1", _rows_three())
	(r["s"] as _Session).session_started.emit(1, false, 1, "host", "")
	(r["s"] as _Session).snapshot_received.emit({})
	(r["l"] as _Lobby).state_changed.emit("reconnecting")
	(r["l"] as _Lobby).set_rows([])
	(r["l"] as _Lobby).state_changed.emit("host-left")
	(r["l"] as _Lobby).state_changed.emit("failed")
	_check(_ended_host_left(r["c"]) and (r["c"] as CouchConnection).overlay_lines() == ["Hana left the game"], "C9 a recovery that finds the host gone ends host-left, named from the roster at the session's start (got %s %s)" % [(r["c"] as CouchConnection).end_reason, (r["c"] as CouchConnection).overlay_lines()])
	_free(r)
	# The local player's own leave still ends left, and a lost lobby connection-lost.
	var w := _make("steam", "g1", _rows_three())
	_start_guest(w)
	(w["l"] as _Lobby).state_changed.emit("leaving")
	(w["l"] as _Lobby).set_rows([])
	(w["l"] as _Lobby).state_changed.emit("idle")
	_check((w["c"] as CouchConnection).end_reason == CouchConnection.END_LEFT, "C9 your own leave still ends left (got %s)" % (w["c"] as CouchConnection).end_reason)
	var x := _make("steam", "g1", _rows_three())
	_start_guest(x)
	(x["l"] as _Lobby).state_changed.emit("failed")
	_check((x["c"] as CouchConnection).end_reason == CouchConnection.END_CONNECTION_LOST, "C9 a lobby failing for another reason still ends connection-lost (got %s)" % (x["c"] as CouchConnection).end_reason)
	_free(v)
	_free(w)
	_free(x)


# --- P: player states ----------------------------------------------------------

func _case_p1_away_after_quiet() -> void:
	var u := _make("mock", "host", _rows_host_guest())
	var c: CouchConnection = u["c"]
	_check(c.get_player_state("g1") == CouchConnection.PLAYER_CONNECTED, "P1 a guest in the roster is connected (got %s)" % c.get_player_state("g1"))
	c.poll(1000)
	(u["l"] as _Lobby).set_rows(_rows_host_guest("disconnected"))
	c.poll(1000 + CouchConnection.AWAY_QUIET_MS - 1)
	_check(c.get_player_state("g1") == CouchConnection.PLAYER_CONNECTED and u["players"].is_empty(), "P1 nothing shows in the first 10 s (got %s)" % [u["players"]])
	c.poll(1000 + CouchConnection.AWAY_QUIET_MS)
	_check(u["players"] == [["g1", CouchConnection.PLAYER_AWAY]], "P1 away after 10 quiet seconds (got %s)" % [u["players"]])
	c.poll(30_000)
	_check(u["players"].size() == 1, "P1 away is reported once (got %s)" % [u["players"]])
	(u["l"] as _Lobby).set_rows(_rows_host_guest())
	_check(u["players"][-1] == ["g1", CouchConnection.PLAYER_CONNECTED], "P1 back is connected (got %s)" % [u["players"]])
	# A short drop never shows.
	var v := _make("mock", "host", _rows_host_guest())
	var vc: CouchConnection = v["c"]
	vc.poll(1000)
	(v["l"] as _Lobby).set_rows(_rows_host_guest("disconnected"))
	vc.poll(5000)
	(v["l"] as _Lobby).set_rows(_rows_host_guest())
	vc.poll(20_000)
	_check(v["players"].is_empty(), "P1 a drop shorter than 10 s reports nothing (got %s)" % [v["players"]])
	_free(u)
	_free(v)


func _case_p2_gone_and_new() -> void:
	var u := _make("mock", "host", _rows_host_guest())
	var c: CouchConnection = u["c"]
	(u["l"] as _Lobby).set_rows([_rows_host_guest()[0]])
	_check(u["players"] == [["g1", CouchConnection.PLAYER_GONE]], "P2 a guest out of the roster is gone (got %s)" % [u["players"]])
	_check(c.get_player_state("g1") == CouchConnection.PLAYER_GONE, "P2 get_player_state says gone (got %s)" % c.get_player_state("g1"))
	var rows := _rows_host_guest()
	rows.append({"user_id": "g2", "username": "Gia", "role": "guest", "status": "playing"})
	(u["l"] as _Lobby).set_rows(rows)
	_check(u["players"].slice(1) == [["g1", CouchConnection.PLAYER_CONNECTED], ["g2", CouchConnection.PLAYER_CONNECTED]], "P2 arrivals are connected (got %s)" % [u["players"]])
	_check(not c.get_players_state().has("host"), "P2 the local player is never reported (got %s)" % [c.get_players_state()])
	# A guest who leaves while away is gone, not away.
	var v := _make("mock", "host", _rows_host_guest())
	var vc: CouchConnection = v["c"]
	vc.poll(0)
	(v["l"] as _Lobby).set_rows(_rows_host_guest("disconnected"))
	vc.poll(4000)
	(v["l"] as _Lobby).set_rows([_rows_host_guest()[0]])
	vc.poll(20_000)
	_check(v["players"] == [["g1", CouchConnection.PLAYER_GONE]], "P2 leaving while away is gone only (got %s)" % [v["players"]])
	# CouchLobbyPlayer rows are read too.
	var w := _make("mock", "host", [])
	(w["l"] as _Lobby).set_rows([
		CouchLobbyPlayer.from_dict({"userId": "host", "role": "host", "status": "playing"}),
		CouchLobbyPlayer.from_dict({"userId": "g1", "role": "guest", "status": "playing"}),
	])
	_check(w["players"] == [["g1", CouchConnection.PLAYER_CONNECTED]], "P2 CouchLobbyPlayer rows are read (got %s)" % [w["players"]])
	_free(u)
	_free(v)
	_free(w)


func _case_p3_host_away_on_web() -> void:
	var u := _make("web", "g1", _rows_host_guest())
	var c: CouchConnection = u["c"]
	_start_guest(u)
	c.poll(1000)
	(u["l"] as _Lobby).set_rows([_rows_host_guest()[1]])
	_check(c.get_player_state("host") == CouchConnection.PLAYER_CONNECTED and u["players"].is_empty(), "P3 on the web a missing host is not gone (got %s)" % [u["players"]])
	c.poll(1000 + CouchConnection.AWAY_QUIET_MS)
	_check(u["players"] == [["host", CouchConnection.PLAYER_AWAY]], "P3 the host missing for 10 s is away (got %s)" % [u["players"]])
	(u["l"] as _Lobby).set_rows(_rows_host_guest())
	_check(u["players"][-1] == ["host", CouchConnection.PLAYER_CONNECTED], "P3 the host back is connected (got %s)" % [u["players"]])
	# Off the web a missing host is gone at once.
	var v := _make("mock", "g1", _rows_host_guest())
	_start_guest(v)
	(v["l"] as _Lobby).set_rows([_rows_host_guest()[1]])
	_check(v["players"] == [["host", CouchConnection.PLAYER_GONE]], "P3 off the web a missing host is gone (got %s)" % [v["players"]])
	_free(u)
	_free(v)


func _case_p4_left_game() -> void:
	var settle := CouchLeftGame.SETTLE_MS
	# Read "playing", then "lobby" for the settle: gone, though the row stays.
	var u := _make("mock", "host", _rows_host_guest())
	var c: CouchConnection = u["c"]
	c.poll(1000)
	(u["l"] as _Lobby).set_rows(_rows_host_guest("lobby"))
	c.poll(1000 + settle - 1)
	_check(u["players"].is_empty(), "P4 nothing inside the settle: a reload reads lobby for a moment (got %s)" % [u["players"]])
	c.poll(1000 + settle)
	_check(u["players"] == [["g1", CouchConnection.PLAYER_GONE]], "P4 lobby for the settle after playing is gone (got %s)" % [u["players"]])
	_check(c.get_player_state("g1") == CouchConnection.PLAYER_GONE, "P4 get_player_state says gone (got %s)" % c.get_player_state("g1"))
	(u["l"] as _Lobby).set_rows(_rows_host_guest("browsing"))
	c.poll(20_000)
	_check(u["players"].size() == 1, "P4 gone is reported once while the row stays off the game (got %s)" % [u["players"]])
	(u["l"] as _Lobby).set_rows(_rows_host_guest())
	_check(u["players"][-1] == ["g1", CouchConnection.PLAYER_CONNECTED], "P4 reading playing again is an arrival (got %s)" % [u["players"]])
	# Left the game, then the room; back later reading lobby: a fresh arrival.
	(u["l"] as _Lobby).set_rows(_rows_host_guest("lobby"))
	c.poll(30_000)
	(u["l"] as _Lobby).set_rows([_rows_host_guest()[0]])
	(u["l"] as _Lobby).set_rows(_rows_host_guest("lobby"))
	c.poll(60_000)
	_check(u["players"][-1] == ["g1", CouchConnection.PLAYER_CONNECTED] and c.get_player_state("g1") == CouchConnection.PLAYER_CONNECTED, "P4 back in the room after leaving it starts fresh: connected (got %s)" % [u["players"]])
	# A reload: playing -> disconnected -> playing -> lobby -> playing, quickly.
	var v := _make("mock", "host", _rows_host_guest())
	var vc: CouchConnection = v["c"]
	vc.poll(1000)
	(v["l"] as _Lobby).set_rows(_rows_host_guest("disconnected"))
	vc.poll(2000)
	(v["l"] as _Lobby).set_rows(_rows_host_guest())
	(v["l"] as _Lobby).set_rows(_rows_host_guest("lobby"))
	vc.poll(2000 + settle - 1)
	(v["l"] as _Lobby).set_rows(_rows_host_guest())
	vc.poll(30_000)
	_check(v["players"].is_empty(), "P4 a reload's moment of lobby reports nothing (got %s)" % [v["players"]])
	# A slow reload: lobby right after coming back waits out the away limit.
	(v["l"] as _Lobby).set_rows(_rows_host_guest("disconnected"))
	vc.poll(31_000)
	(v["l"] as _Lobby).set_rows(_rows_host_guest())
	(v["l"] as _Lobby).set_rows(_rows_host_guest("lobby"))
	vc.poll(31_000 + CouchLeftGame.RELOAD_SETTLE_MS - 1)
	_check(vc.get_player_state("g1") != CouchConnection.PLAYER_GONE, "P4 a reload whose game takes 59 s to load keeps its place (got %s)" % vc.get_player_state("g1"))
	vc.poll(31_000 + CouchLeftGame.RELOAD_SETTLE_MS)
	_check(vc.get_player_state("g1") == CouchConnection.PLAYER_GONE, "P4 a reload still off the game after the away limit has left (got %s)" % vc.get_player_state("g1"))
	# Back from a drop, playing a while, then leaving on purpose: the short settle.
	var r := _make("mock", "host", _rows_host_guest())
	var rc: CouchConnection = r["c"]
	rc.poll(1000)
	(r["l"] as _Lobby).set_rows(_rows_host_guest("disconnected"))
	rc.poll(2000)
	(r["l"] as _Lobby).set_rows(_rows_host_guest())
	rc.poll(2000 + CouchLeftGame.RELOAD_WINDOW_MS + 1)
	(r["l"] as _Lobby).set_rows(_rows_host_guest("lobby"))
	rc.poll(2000 + CouchLeftGame.RELOAD_WINDOW_MS + 1 + settle)
	_check(rc.get_player_state("g1") == CouchConnection.PLAYER_GONE, "P4 leaving more than RELOAD_WINDOW_MS after a return is noticed after the short settle (got %s)" % rc.get_player_state("g1"))
	_free(r)
	# Never read playing: arriving, not leaving.
	var w := _make("mock", "host", _rows_host_guest("lobby"))
	var wc: CouchConnection = w["c"]
	wc.poll(30_000)
	_check(w["players"].is_empty() and wc.get_player_state("g1") == CouchConnection.PLAYER_CONNECTED, "P4 a row that never read playing is not leaving (got %s)" % [w["players"]])
	# Away is not leaving: disconnected starts no settle.
	var x := _make("mock", "host", _rows_host_guest())
	var xc: CouchConnection = x["c"]
	xc.poll(1000)
	(x["l"] as _Lobby).set_rows(_rows_host_guest("disconnected"))
	xc.poll(1000 + settle)
	_check(x["players"].is_empty(), "P4 disconnected is away, never left the game (got %s)" % [x["players"]])
	# Lobby, then a drop inside the settle: away, not left.
	(x["l"] as _Lobby).set_rows(_rows_host_guest())
	xc.poll(10_000)
	(x["l"] as _Lobby).set_rows(_rows_host_guest("lobby"))
	xc.poll(10_500)
	(x["l"] as _Lobby).set_rows(_rows_host_guest("disconnected"))
	xc.poll(10_000 + settle + 1)
	_check(xc.get_player_state("g1") != CouchConnection.PLAYER_GONE, "P4 a drop inside the settle cancels it: away, not left (got %s)" % xc.get_player_state("g1"))
	# Closed inside a settle: nothing more is reported.
	var z := _make("mock", "host", _rows_host_guest())
	var zc: CouchConnection = z["c"]
	zc.poll(1000)
	(z["l"] as _Lobby).set_rows(_rows_host_guest("lobby"))
	zc.close()
	var after_close: int = z["players"].size()
	zc.poll(1000 + settle)
	_check(z["players"].size() == after_close, "P4 a closed connection reports nothing when a settle runs out (got %s)" % [z["players"]])
	# On the web, a host who left the game is gone, not an away host.
	var y := _make("web", "g1", _rows_host_guest())
	var yc: CouchConnection = y["c"]
	_start_guest(y)
	yc.poll(1000)
	var host_left_rows := _rows_host_guest()
	host_left_rows[0] = {"user_id": "host", "username": "Hana", "role": "host", "status": "lobby"}
	(y["l"] as _Lobby).set_rows(host_left_rows)
	yc.poll(1000 + settle)
	_check(yc.get_player_state("host") == CouchConnection.PLAYER_GONE, "P4 on the web a host who left the game is gone, not away (got %s)" % yc.get_player_state("host"))
	_free(u)
	_free(v)
	_free(w)
	_free(x)
	_free(y)
	_free(z)


# --- H: the host role moves (contract rule 3.4c) -------------------------------

## Host Hana, guests Gus (g1) and Gia (g2).
func _rows_three() -> Array:
	return [
		{"user_id": "host", "username": "Hana", "role": "host", "status": "playing"},
		{"user_id": "g1", "username": "Gus", "role": "guest", "status": "playing"},
		{"user_id": "g2", "username": "Gia", "role": "guest", "status": "playing"},
	]


## The roster after the role moved to Gus: the platform drops Hana and names
## Gus host in the same update (platform decision 0096).
func _rows_moved_to_g1() -> Array:
	return [
		{"user_id": "g1", "username": "Gus", "role": "host", "status": "playing"},
		{"user_id": "g2", "username": "Gia", "role": "guest", "status": "playing"},
	]


func _ended_host_left(c: CouchConnection) -> bool:
	return c.state == CouchConnection.STATE_ENDED and c.end_reason == CouchConnection.END_HOST_LEFT


## The end as the player reads it. On the web the overlay draws nothing, so
## this reads the name the connection keeps for it.
func _end_text(c: CouchConnection) -> String:
	return CouchConnection.describe_end(c.end_reason, c._host_name)


func _ends(u: Dictionary) -> int:
	return (u["states"] as Array).filter(func(s): return s[0] == CouchConnection.STATE_ENDED).size()


func _case_h1_guest_on_web() -> void:
	# Gia, a guest, sees the role move to Gus. Before rule 3.4c was built this
	# read as the host away and ended reconnect-timed-out after the hold.
	var u := _make("web", "g2", _rows_three())
	var c: CouchConnection = u["c"]
	_start_guest(u)
	c.poll(1000)
	var host_at_end: Array = []
	c.state_changed.connect(func(state: String, _r: String) -> void:
		if state == CouchConnection.STATE_ENDED:
			host_at_end.append(c.get_player_state("host")))
	(u["l"] as _Lobby).set_rows(_rows_moved_to_g1())
	_check(_ended_host_left(c), "H1 on the web a guest who sees the host role move ends host-left (got %s %s)" % [c.state, c.end_reason])
	_check(_end_text(c) == "Hana left the game", "H1 named for the old host (got %s)" % _end_text(c))
	_check(_ends(u) == 1, "H1 it ends once (got %s)" % [u["states"]])
	_check(u["players"].has(["host", CouchConnection.PLAYER_GONE]) and c.get_player_state("host") == CouchConnection.PLAYER_GONE, "H1 the old host is gone, not an away host (got %s)" % [u["players"]])
	_check(host_at_end == [CouchConnection.PLAYER_GONE], "H1 the game hearing the end already finds the old host gone (got %s)" % [host_at_end])
	# What CouchSession does next: stops host-left, then starts under Gus.
	(u["s"] as _Session).session_stopped.emit("host-left")
	(u["s"] as _Session).session_started.emit(2, false, 1, "g1", "Gus")
	(u["s"] as _Session).snapshot_received.emit({"world": 2})
	c.poll(1000 + c.hold_ms + 1)
	_check(_ended_host_left(c) and _end_text(c) == "Hana left the game" and _ends(u) == 1, "H1 a session under the new host changes nothing, not even the name (got %s %s, %s)" % [c.state, c.end_reason, _end_text(c)])
	# The other order: the session's stop reaches the connection first.
	var v := _make("web", "g2", _rows_three())
	var vc: CouchConnection = v["c"]
	_start_guest(v)
	(v["l"] as _Lobby).rows = _rows_moved_to_g1()
	(v["s"] as _Session).session_stopped.emit("host-left")
	_check(_last(v) == [CouchConnection.STATE_RECONNECTING, CouchConnection.REASON_HOST_AWAY], "H1 setup: the session's host-left alone is the host away on the web (got %s)" % [_last(v)])
	(v["l"] as _Lobby).players_changed.emit(_rows_moved_to_g1())
	_check(_ended_host_left(vc) and _end_text(vc) == "Hana left the game", "H1 session first, then the roster: still host-left with the old host's name (got %s %s)" % [vc.state, vc.end_reason])
	_free(u)
	_free(v)


func _case_h2_new_host_on_web() -> void:
	# Gus, a guest, becomes the host. Before rule 3.4c was built his connection
	# was reconnecting (role-changed), then live as a host of a new session.
	var rows := _rows_host_guest()
	var moved := [{"user_id": "g1", "username": "Gus", "role": "host", "status": "playing"}]
	var u := _make("web", "g1", rows)
	var c: CouchConnection = u["c"]
	_start_guest(u)
	(u["l"] as _Lobby).am_host = true
	(u["l"] as _Lobby).set_rows(moved)
	_check(_ended_host_left(c), "H2 on the web the new host itself ends host-left (got %s %s)" % [c.state, c.end_reason])
	_check(_end_text(c) == "Hana left the game", "H2 named for the old host, not the new one (got %s)" % _end_text(c))
	(u["s"] as _Session).session_stopped.emit("role-changed")
	(u["s"] as _Session).session_started.emit(2, true, 0, "", "")
	_check(_ended_host_left(c) and not u["states"].has([CouchConnection.STATE_RECONNECTING, "role-changed"]) and _ends(u) == 1, "H2 the session's role-changed and its host start after it change nothing (got %s)" % [u["states"]])
	# The other order, as a hand-wired game may connect it: the session sees
	# the roster first, stops role-changed and starts as host.
	var v := _make("web", "g1", rows)
	var vc: CouchConnection = v["c"]
	_start_guest(v)
	(v["l"] as _Lobby).am_host = true
	(v["l"] as _Lobby).rows = moved
	(v["s"] as _Session).session_stopped.emit("role-changed")
	(v["s"] as _Session).session_started.emit(2, true, 0, "", "")
	(v["l"] as _Lobby).players_changed.emit(moved)
	_check(_ended_host_left(vc) and _end_text(vc) == "Hana left the game", "H2 session first, then the roster: the new host still ends host-left (got %s %s)" % [vc.state, vc.end_reason])
	_free(u)
	_free(v)


func _case_h3_three_members_off_web() -> void:
	for platform in ["steam", "local", "mock"]:
		var g1 := _make(platform, "g1", _rows_three())
		var g2 := _make(platform, "g2", _rows_three())
		for u in [g1, g2]:
			_start_guest(u)
		(g1["l"] as _Lobby).am_host = true
		for u in [g1, g2]:
			(u["l"] as _Lobby).set_rows(_rows_moved_to_g1())
		var c1: CouchConnection = g1["c"]
		var c2: CouchConnection = g2["c"]
		_check(_ended_host_left(c1) and _ended_host_left(c2), "H3[%s] off the web the new host and the other guest both end host-left (got %s %s / %s %s)" % [platform, c1.state, c1.end_reason, c2.state, c2.end_reason])
		_check(c1.overlay_lines() == ["Hana left the game"] and c2.overlay_lines() == ["Hana left the game"], "H3[%s] both overlays name the old host (got %s / %s)" % [platform, c1.overlay_lines(), c2.overlay_lines()])
		(g2["s"] as _Session).session_stopped.emit("host-left")
		(g2["s"] as _Session).session_started.emit(2, false, 1, "g1", "Gus")
		(g1["s"] as _Session).session_stopped.emit("role-changed")
		(g1["s"] as _Session).session_started.emit(2, true, 0, "g2", "Gia")
		_check(c1.overlay_lines() == ["Hana left the game"] and c2.overlay_lines() == ["Hana left the game"] and _ends(g1) == 1 and _ends(g2) == 1, "H3[%s] the sessions under Gus that follow change nothing (got %s / %s)" % [platform, g1["states"], g2["states"]])
		_free(g1)
		_free(g2)


func _case_h4_no_move() -> void:
	# Rosters before any session: nothing is known yet, so nothing moved.
	var u := _make("web", "g2", [])
	(u["l"] as _Lobby).set_rows(_rows_moved_to_g1())
	(u["l"] as _Lobby).set_rows(_rows_three())
	_start_guest(u)
	_check((u["c"] as CouchConnection).state == CouchConnection.STATE_LIVE, "H4 rosters naming other hosts before the session starts are no move (got %s)" % (u["c"] as CouchConnection).state)
	(u["l"] as _Lobby).set_rows(_rows_three())
	_check((u["c"] as CouchConnection).state == CouchConnection.STATE_LIVE, "H4 the same host again is no move (got %s)" % (u["c"] as CouchConnection).state)
	# A host who is only away is left out of the roster: no row is host.
	var v := _make("web", "g2", _rows_three())
	var vc: CouchConnection = v["c"]
	_start_guest(v)
	vc.poll(1000)
	var away := _rows_three().slice(1)
	(v["l"] as _Lobby).set_rows(away)
	(v["s"] as _Session).session_stopped.emit("host-left")
	_check(_last(v) == [CouchConnection.STATE_RECONNECTING, CouchConnection.REASON_HOST_AWAY], "H4 a host only away is still the host away, not a move (got %s)" % [_last(v)])
	(v["l"] as _Lobby).set_rows(_rows_three())
	(v["s"] as _Session).session_started.emit(2, false, 1, "host", "Hana")
	(v["s"] as _Session).snapshot_received.emit({})
	_check(vc.state == CouchConnection.STATE_LIVE, "H4 and the same host back is live again (got %s)" % vc.state)
	vc.poll(2000)
	(v["l"] as _Lobby).set_rows(away)
	(v["s"] as _Session).session_stopped.emit("host-left")
	vc.poll(2000 + vc.hold_ms)
	_check(vc.end_reason == CouchConnection.END_RECONNECT_TIMED_OUT, "H4 a host away past the hold with no move still ends reconnect-timed-out (got %s)" % vc.end_reason)
	# The host's own connection: a guest leaving is not the host role moving.
	var w := _make("web", "host", _rows_three())
	var wc: CouchConnection = w["c"]
	(w["l"] as _Lobby).am_host = true
	(w["s"] as _Session).session_started.emit(1, true, 0, "g1", "Gus")
	(w["l"] as _Lobby).set_rows(_rows_three().slice(0, 2))
	_check(wc.state == CouchConnection.STATE_LIVE, "H4 the host stays live when a guest leaves (got %s)" % wc.state)
	# A connection that never had a session: a move ends nothing.
	var x := _make("web", "g2", _rows_three())
	(x["l"] as _Lobby).set_rows(_rows_moved_to_g1())
	_check((x["c"] as CouchConnection).state == CouchConnection.STATE_CONNECTING, "H4 a role move before any session ends nothing (got %s)" % (x["c"] as CouchConnection).state)
	_free(u)
	_free(v)
	_free(w)
	_free(x)


func _case_h5_roleless_rows() -> void:
	# The roster contract only promises get_host(): rows may carry no role
	# (G13 Q6). The host is learned from get_host() at the start, and the move
	# is read from it too.
	var u := _make("web", "g2", [])
	var c: CouchConnection = u["c"]
	var roleless := _RolelessLobby.new("g2")
	roleless.host_id = "host"
	roleless.rows = _rows_three()
	c.bind(u["s"], roleless)
	(u["s"] as _Session).session_started.emit(1, false, 1, "", "")
	(u["s"] as _Session).snapshot_received.emit({})
	_check(not (roleless.get_players()[0] as Dictionary).has("role") and c.state == CouchConnection.STATE_LIVE, "H5 setup: rows with no role, the guest is live (got %s)" % c.state)
	roleless.host_id = "g1"
	roleless.set_rows(_rows_moved_to_g1())
	_check(_ended_host_left(c), "H5 with no role on the rows, get_host() shows the move: host-left (got %s %s)" % [c.state, c.end_reason])
	_check(_end_text(c) == "Hana left the game", "H5 named for the old host from its roster row (got %s)" % _end_text(c))
	_free(u)


# --- T: text -------------------------------------------------------------------

func _case_t1_text() -> void:
	var seen: Dictionary = {}
	# No name, so host-left and player-left (both "<name> left the game") differ.
	for reason in CouchConnection.END_REASONS:
		var text := CouchConnection.describe_end(reason, "")
		_check(not text.is_empty() and not seen.has(text), "T1 %s has its own text (got %s)" % [reason, text])
		seen[text] = true
	_check(CouchConnection.describe_end(CouchConnection.END_HOST_LEFT, "Hana") == "Hana left the game", "T1 host-left uses the platform's words (got %s)" % CouchConnection.describe_end(CouchConnection.END_HOST_LEFT, "Hana"))
	_check(CouchConnection.describe_end(CouchConnection.END_HOST_LEFT, "") == "The host left the game", "T1 host-left without a name (got %s)" % CouchConnection.describe_end(CouchConnection.END_HOST_LEFT, ""))
	_check("player-left" in CouchConnection.END_REASONS and CouchConnection.describe_end("player-left", "Gus") == "Gus left the game" and CouchConnection.describe_end("player-left", "") == "A player left the game", "T1 player-left is an end reason, and names the player who left or reads A player (got %s / %s)" % [CouchConnection.describe_end("player-left", "Gus"), CouchConnection.describe_end("player-left", "")])
	_check(CouchConnection.describe_end("nonsense", "") == CouchConnection.describe_end(CouchConnection.END_CONNECTION_LOST, ""), "T1 an unknown reason reads as connection-lost")


func _case_t2_overlay_lines() -> void:
	# Off the web: own connection, a resync, the host away, a guest away, the end.
	var u := _make("steam", "g1", _rows_host_guest())
	var c: CouchConnection = u["c"]
	_start_guest(u)
	c.poll(1000)
	_check(c.overlay_lines() == [], "T2 nothing while live (got %s)" % [c.overlay_lines()])
	(u["s"] as _Session).session_stopped.emit("link-reset")
	c.poll(1000 + CouchConnection.OVERLAY_DELAY_MS - 1)
	_check(c.overlay_lines() == [], "T2 a resync shows nothing in its first second (got %s)" % [c.overlay_lines()])
	c.poll(1000 + CouchConnection.OVERLAY_DELAY_MS)
	_check(c.overlay_lines() == ["Reconnecting…"], "T2 a longer resync reads Reconnecting… (got %s)" % [c.overlay_lines()])
	(u["s"] as _Session).session_started.emit(2, false, 1, "host", "Hana")
	(u["s"] as _Session).snapshot_received.emit({})
	_check(c.overlay_lines() == [], "T2 cleared once live (got %s)" % [c.overlay_lines()])
	(u["l"] as _Lobby).set_rows(_rows_host_guest())
	(u["s"] as _Session).session_stopped.emit("host-left")
	_check(c.overlay_lines() == ["Hana left the game"], "T2 an end shows its text at once (got %s)" % [c.overlay_lines()])
	# A host off the web sees a guest away after the quiet stretch.
	var v := _make("local", "host", _rows_host_guest())
	var vc: CouchConnection = v["c"]
	(v["s"] as _Session).session_started.emit(1, true, 0, "g1", "Gus")
	vc.poll(0)
	(v["l"] as _Lobby).set_rows(_rows_host_guest("disconnected"))
	vc.poll(CouchConnection.AWAY_QUIET_MS)
	_check(vc.overlay_lines() == ["Gus's away"], "T2 the host sees <name>'s away (got %s)" % [vc.overlay_lines()])
	# The web: the platform draws all of it.
	var w := _make("web", "g1", _rows_host_guest())
	var wc: CouchConnection = w["c"]
	_start_guest(w)
	(w["s"] as _Session).session_stopped.emit("link-reset")
	wc.poll(60_000)
	_check(wc.overlay_lines() == [], "T2 on the web the overlay draws nothing (got %s)" % [wc.overlay_lines()])
	_free(u)
	_free(v)
	_free(w)


func _case_t3_overlay_node() -> void:
	for platform in ["steam", "web"]:
		var u := _make(platform, "g1", _rows_host_guest())
		var c: CouchConnection = u["c"]
		c.overlay_enabled = true
		root.add_child(c)
		# The root is not ready during _initialize, so ready has not propagated yet.
		if not c.is_node_ready():
			c._ready()
		var overlay: CouchConnectionOverlay = null
		for child in c.get_children():
			if child is CouchConnectionOverlay:
				overlay = child
		if platform == "web":
			_check(overlay == null, "T3 on the web no overlay is added")
		else:
			_check(overlay != null and overlay.process_mode == Node.PROCESS_MODE_ALWAYS, "T3 off the web the overlay is added and runs while paused")
			if overlay != null:
				_start_guest(u)
				overlay._process(0.0)
				_check(not overlay._panel.visible, "T3 hidden while live")
				c.close()
				overlay._process(0.0)
				_check(overlay._panel.visible and overlay._label.text == "You left the game", "T3 shows the end text (got %s)" % overlay._label.text)
		root.remove_child(c)
		_free(u)


# --- W: the hand-wired warning -------------------------------------------------

func _case_w1_bound() -> void:
	var roster := _Lobby.new("host")
	roster.rows = _rows_host_guest()
	var transport := CouchLobbyTransport.new(CouchScriptedLobby.new("host", true))
	var session := CouchSession.new(roster, transport)
	_check(not session.connection_bound, "W1 a fresh CouchSession is not bound")
	var connection: CouchConnection = C.new()
	connection.platform = "mock"
	connection.overlay_enabled = false
	connection.log_enabled = false
	connection.bind(session, roster)
	_check(session.connection_bound, "W1 bind() marks the session bound, which silences the hand-wired warning")
	connection.free()


## Runs after every other case, which all start sessions without the autoload.
func _case_w2_warns_once_in_a_game() -> void:
	_check(not CouchSession._warned_hand_wired, "W2 no warning without the CouchGames autoload (headless fixtures)")
	var sdk := Node.new()
	sdk.name = "CouchGames"
	root.add_child(sdk)
	var bound := _host_session()
	var connection: CouchConnection = C.new()
	connection.platform = "mock"
	connection.overlay_enabled = false
	connection.log_enabled = false
	connection.bind(bound, null)
	bound.evaluate(0)
	_check(bound.active and not CouchSession._warned_hand_wired, "W2 a bound session in a game does not warn")
	var hand_wired := _host_session()
	hand_wired.evaluate(0)
	_check(hand_wired.active and CouchSession._warned_hand_wired, "W2 a hand-wired session in a game warns")
	connection.free()
	root.remove_child(sdk)
	sdk.free()


func _host_session() -> CouchSession:
	var roster := _Lobby.new("host")
	roster.rows = _rows_host_guest()
	roster.am_host = true
	return CouchSession.new(roster, CouchLobbyTransport.new(CouchScriptedLobby.new("host", true)))


# --- E: end to end -------------------------------------------------------------

func _case_e1_real_session() -> void:
	var host_player := {"user_id": "host", "username": "Hana", "role": "host", "controller_slot": 0}
	var guest_player := {"user_id": "g1", "username": "Gus", "role": "guest", "controller_slot": 1}
	var host_lobby := CouchScriptedLobby.new("host", true)
	var guest_lobby := CouchScriptedLobby.new("g1", false)
	CouchScriptedLobby.link(host_lobby, guest_lobby)
	var host_roster := _Lobby.new("host")
	host_roster.rows = [host_player, guest_player]
	host_roster.am_host = true
	var guest_roster := _Lobby.new("g1")
	guest_roster.rows = [host_player, guest_player]
	var host_transport := CouchLobbyTransport.new(host_lobby)
	var guest_transport := CouchLobbyTransport.new(guest_lobby)
	var host := CouchSession.new(host_roster, host_transport)
	var guest := CouchSession.new(guest_roster, guest_transport)
	host.hello_received.connect(func(_s: String) -> void: host.broadcast_snapshot({"world": 1}))
	var connection: CouchConnection = C.new()
	connection.platform = "mock"
	connection.overlay_enabled = false
	connection.log_enabled = false
	var states: Array = []
	connection.state_changed.connect(func(state: String, _reason: String) -> void: states.append(state))
	connection.bind(guest, guest_roster)
	host.evaluate(0)
	guest.evaluate(0)
	for t in [1000, 2000, 3000]:
		host.poll(t)
		guest.poll(t)
	_check(states == [CouchConnection.STATE_SYNCING, CouchConnection.STATE_LIVE], "E1 a real guest session goes syncing -> live (got %s)" % [states])
	host_lobby.event_received.emit("couchgames:peer-reconnected", {"userId": "g1", "role": "guest", "downtimeMs": 2000}, "")
	for t in [4000, 5000, 6000]:
		host.poll(t)
		guest.poll(t)
		connection.poll(t)
	_check(states == [CouchConnection.STATE_SYNCING, CouchConnection.STATE_LIVE, CouchConnection.STATE_RECONNECTING, CouchConnection.STATE_SYNCING, CouchConnection.STATE_LIVE], "E1 a resync after a reconnect goes reconnecting -> syncing -> live (got %s)" % [states])
	connection.free()


# --- D: datagram paths ----------------------------------------------------------

const _UDP := {"ufrag": "u1", "selected": true, "protocol": "udp", "relay_protocol": "", "local_type": "srflx", "is_datagram": true}
const _TCP_RELAY := {"ufrag": "t1", "selected": true, "protocol": "udp", "relay_protocol": "tcp", "local_type": "relay", "is_datagram": false}
const _TLS_RELAY := {"ufrag": "t2", "selected": true, "protocol": "udp", "relay_protocol": "tls", "local_type": "relay", "is_datagram": false}


## A scripted path probe: `paths` is what it returns, `reads` counts calls.
func _probe(u: Dictionary, paths: Array) -> Dictionary:
	var probe := {"paths": paths, "reads": 0}
	var c: CouchConnection = u["c"]
	c.path_source = func() -> Array:
		probe["reads"] += 1
		return probe["paths"]
	var seen: Array = []
	c.stream_path_detected.connect(func(path: Dictionary) -> void: seen.append(path))
	probe["seen"] = seen
	return probe


func _case_d1_stream_path() -> void:
	var u := _make("web", "host", _rows_host_guest())
	var c: CouchConnection = u["c"]
	c.require_datagram = true
	var probe := _probe(u, [_UDP, _TCP_RELAY])
	c.poll(100)
	_check(probe["reads"] == 0, "D1 no path read before a session is up (got %d)" % probe["reads"])
	(u["s"] as _Session).session_started.emit(1, true, 0, "g1", "Gus")
	c.poll(200)
	_check(probe["reads"] == 1, "D1 the first poll with a session up reads the paths (got %d)" % probe["reads"])
	_check(probe["seen"].size() == 1 and probe["seen"][0].get("ufrag") == "t1", "D1 only the TCP relay path is reported, not the UDP one (got %s)" % [probe["seen"]])
	_check(c.on_stream_path, "D1 on_stream_path is set")
	c.poll(200 + CouchConnection.PATH_CHECK_MS - 1)
	_check(probe["reads"] == 1, "D1 no read before PATH_CHECK_MS has passed (got %d)" % probe["reads"])
	c.poll(200 + CouchConnection.PATH_CHECK_MS)
	_check(probe["reads"] == 2, "D1 the next read comes PATH_CHECK_MS later (got %d)" % probe["reads"])
	_check(probe["seen"].size() == 1, "D1 the same path is reported once (got %d)" % probe["seen"].size())
	var tls := _TLS_RELAY.duplicate()
	probe["paths"] = [_TCP_RELAY, tls]
	c.poll(200 + 2 * CouchConnection.PATH_CHECK_MS)
	_check(probe["seen"].size() == 2 and probe["seen"][1].get("ufrag") == "t2", "D1 a new stream path (a rebuilt link) is reported too (got %s)" % [probe["seen"]])
	probe["seen"][1]["ufrag"] = "changed"
	probe["paths"] = [tls]
	c.poll(200 + 3 * CouchConnection.PATH_CHECK_MS)
	_check(probe["seen"].size() == 2, "D1 the emitted path is a copy: changing it doesn't re-report (got %d)" % probe["seen"].size())
	c.fail()   # ends while the session is still up
	var reads: int = probe["reads"]
	c.poll(200 + 10 * CouchConnection.PATH_CHECK_MS)
	_check(c.state == CouchConnection.STATE_ENDED and probe["reads"] == reads, "D1 an ended connection stops reading paths (got %d, was %d)" % [probe["reads"], reads])
	_free(u)

	# A fresh bind starts over: the same path is reported again.
	var v := _make("web", "host", _rows_host_guest())
	var d: CouchConnection = v["c"]
	d.require_datagram = true
	var probe2 := _probe(v, [_TCP_RELAY])
	(v["s"] as _Session).session_started.emit(1, true, 0, "g1", "Gus")
	d.poll(50)
	d.bind(v["s"], v["l"])
	_check(not d.on_stream_path, "D1 bind() clears what an earlier binding saw")
	(v["s"] as _Session).session_started.emit(2, true, 0, "g1", "Gus")
	d.poll(60)
	_check(probe2["seen"].size() == 2, "D1 after a rebind the same path is reported again, without waiting out the old timer (got %d)" % probe2["seen"].size())
	_free(v)


func _case_d2_off_and_unknown() -> void:
	var u := _make("web", "g1", _rows_host_guest())
	var c: CouchConnection = u["c"]
	var probe := _probe(u, [_TCP_RELAY])
	_start_guest(u)
	c.poll(100)
	_check(probe["reads"] == 0 and probe["seen"].is_empty(), "D2 require_datagram off: paths are never read (got %d reads)" % probe["reads"])
	c.require_datagram = true
	probe["paths"] = [
		{"ufrag": "a", "selected": false, "protocol": "tcp", "is_datagram": false},
		{"ufrag": "b", "selected": true, "protocol": "", "is_datagram": false},
		"not a dictionary",
	]
	c.poll(200)
	_check(probe["reads"] == 1 and probe["seen"].is_empty(), "D2 no selected pair, an unknown protocol, junk: nothing reported (got %s)" % [probe["seen"]])
	probe["paths"] = [{"ufrag": "c", "selected": true, "protocol": "tcp", "relay_protocol": "", "local_type": "host", "is_datagram": false}]
	c.poll(200 + CouchConnection.PATH_CHECK_MS)
	_check(probe["seen"].size() == 1, "D2 a direct TCP path (no relay) is reported too (got %d)" % probe["seen"].size())
	_free(u)

	# Headless there is no CouchGames autoload: bind() leaves no source, and
	# polling with require_datagram on is harmless.
	var v := _make("mock", "host", _rows_host_guest())
	var d: CouchConnection = v["c"]
	_check(not d.path_source.is_valid(), "D2 no autoload: no path source")
	d.require_datagram = true
	(v["s"] as _Session).session_started.emit(1, true, 0, "g1", "Gus")
	d.poll(100)
	_check(not d.on_stream_path, "D2 no source: nothing reported")
	_free(v)


func _case_d3_describe() -> void:
	_check(CouchConnection.describe_path(_TCP_RELAY) == "a TURN relay over TCP", "D3 a TCP relay (got %s)" % CouchConnection.describe_path(_TCP_RELAY))
	_check(CouchConnection.describe_path(_TLS_RELAY) == "a TURN relay over TLS", "D3 a TLS relay (got %s)" % CouchConnection.describe_path(_TLS_RELAY))
	var direct := {"protocol": "tcp", "relay_protocol": "", "local_type": "host"}
	_check(CouchConnection.describe_path(direct) == "TCP", "D3 a direct TCP path (got %s)" % CouchConnection.describe_path(direct))
	var odd := {"protocol": "tcp", "relay_protocol": "tcp", "local_type": "srflx"}
	_check(CouchConnection.describe_path(odd) == "TCP", "D3 a relay protocol on a non-relay candidate is ignored (got %s)" % CouchConnection.describe_path(odd))
	_check(CouchConnection.describe_path({}) == "an unknown path", "D3 an empty entry (got %s)" % CouchConnection.describe_path({}))
	var bare_relay := {"protocol": "tcp", "relay_protocol": "", "local_type": "relay"}
	_check(CouchConnection.describe_path(bare_relay) == "TCP", "D3 a relay that names no relay protocol falls back to the protocol (got %s)" % CouchConnection.describe_path(bare_relay))


## bind() finds the path source on the CouchGames autoload's webrtc.
func _case_d4_autoload_source() -> void:
	var sdk := _FakeSdk.new()
	sdk.name = "CouchGames"
	root.add_child(sdk)
	var u := _make("", "host", _rows_host_guest())
	var c: CouchConnection = u["c"]
	_check(c.path_source.is_valid() and c.path_source.get_object() == sdk.webrtc and c.path_source.get_method() == &"get_connection_paths", "D4 bind() reads paths from CouchGames.webrtc.get_connection_paths")
	c.require_datagram = true
	var seen: Array = []
	c.stream_path_detected.connect(func(path: Dictionary) -> void: seen.append(path))
	(u["s"] as _Session).session_started.emit(1, true, 0, "g1", "Gus")
	c.poll(100)
	_check(seen.size() == 1, "D4 and reports what it returns (got %d)" % seen.size())
	_free(u)
	var keep := func() -> Array: return []
	var v := _make("", "host", _rows_host_guest())
	(v["c"] as CouchConnection).path_source = keep
	(v["c"] as CouchConnection).bind(v["s"], v["l"])
	_check((v["c"] as CouchConnection).path_source == keep, "D4 a source the game set is kept")
	_free(v)
	root.remove_child(sdk)
	sdk.free()


class _FakeWebRTC extends RefCounted:
	func get_connection_paths() -> Array:
		return [{"ufrag": "x", "selected": true, "protocol": "tcp", "relay_protocol": "", "local_type": "host", "is_datagram": false}]


class _FakeSdk extends Node:
	var backend_name := "web"
	var webrtc := _FakeWebRTC.new()


func _check(ok: bool, label: String) -> void:
	_checks += 1
	if ok:
		print("  PASS: " + label)
	else:
		_failures += 1
		printerr("  FAIL: " + label)


## The session surface CouchConnection reads: CouchSession and CouchLobbySession
## both emit these.
class _Session extends RefCounted:
	signal session_started(epoch: int, is_host: bool, local_slot: int, peer_id: String, peer_name: String)
	signal session_stopped(reason: String)
	signal snapshot_received(body: Dictionary)


## The lobby surface CouchConnection reads, and enough of the roster surface
## for CouchSession in case E.
class _Lobby extends RefCounted:
	signal players_changed(players: Array)
	signal state_changed(state: String)
	var is_available: bool = true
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
		for row in rows:
			if (row is Dictionary and row.get("user_id") == me_id) or (row is Object and row.get("user_id") == me_id):
				return row
		return {"user_id": me_id}

	func get_host() -> Variant:
		for row in rows:
			if row is Dictionary and row.get("role") == "host":
				return row
		return null

	func get_guests() -> Array:
		return rows.filter(func(row): return row is Dictionary and row.get("role") != "host")

	func is_host() -> bool:
		return am_host


## A lobby whose rows carry no `role`: only get_host() says who hosts.
class _RolelessLobby extends _Lobby:
	var host_id := ""

	func set_rows(value: Array) -> void:
		rows = value
		players_changed.emit(get_players())

	func get_players() -> Array:
		return rows.map(func(row): return _strip(row))

	func get_host() -> Variant:
		for row in rows:
			if row is Dictionary and row.get("user_id") == host_id:
				return _strip(row)
		return null

	func is_host() -> bool:
		return host_id == me_id

	static func _strip(row: Variant) -> Variant:
		if not row is Dictionary:
			return row
		var out: Dictionary = (row as Dictionary).duplicate()
		out.erase("role")
		return out
