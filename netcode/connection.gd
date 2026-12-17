## One connection state for every Couch game: what the game and its players are
## told when a connection drops, a player is away, a session resyncs or a match
## ends. It reads a session and the lobby and never sends anything, so it works
## over any transport. See docs/connections.md.
##
##   var connection := CouchConnection.new()
##   add_child(connection)
##   connection.bind(session, CouchGames.lobby)   # a CouchSession or CouchLobbySession
##   connection.state_changed.connect(_on_connection_state)
##
## Connection state, for the local player:
##   connecting   bound, no session yet
##   syncing      a guest's session started; waiting for the host's snapshot
##   live         playing. A host is live from its session start, and stays
##                live while guests come and go: its world runs on
##   reconnecting the link or the session is being rebuilt; `reason` says why
##   ended        over; `end_reason` is one of END_REASONS. `player-left` is a
##                rollback match's (CouchRollbackAdapter). `host-left` also
##                when the host role moves to another member, for every
##                member, the new host included (contract rule 3.4c)
##
## Player state, for every other player: connected, away (only after
## AWAY_QUIET_MS without them, as the platform does), gone.
##
## On the web the platform draws the reconnecting, away and left notices itself
## (platform decision 0078), so the overlay draws nothing there. The states are
## reported everywhere.
##
## A game that needs datagrams (require_datagram: every rollback game, and any
## realtime game that opts in) is warned when a WebRTC link lands on TCP, once
## per link path:
## UDP blocked, so WebRTC fell back to a TURN relay over TCP or TLS. The link
## works, but every lost packet stalls the ones behind it. The preflight probe
## can't see this because it runs before any link exists, so the connection
## reads the path probe every PATH_CHECK_MS once a session is up. Paths are
## only observable in web exports.
##
## Time is explicit, like CouchSession: poll(now_ms) drives the quiet stretch,
## the overlay delay, the hold and the path check. In the tree, _process calls it every frame.
## Facts that arrive between polls are stamped with the last poll's time.
class_name CouchConnection
extends Node

signal state_changed(state: String, reason: String)
signal player_state_changed(user_id: String, state: String)
## Right after every handler of state_changed has heard `ended`. The standard
## driver ends its session here (contract rule 3.9).
signal end_told(end_reason: String)
## Right before `ended` is told. The standard driver halts its session here.
signal ending(end_reason: String)
## A link's selected path is not UDP while require_datagram is on. Once per path
## (its ICE ufrag). `path` is a CouchWebRTC.get_connection_paths() entry.
signal stream_path_detected(path: Dictionary)

const STATE_CONNECTING := "connecting"
const STATE_SYNCING := "syncing"
const STATE_LIVE := "live"
const STATE_RECONNECTING := "reconnecting"
const STATE_ENDED := "ended"

const PLAYER_CONNECTED := "connected"
const PLAYER_AWAY := "away"
const PLAYER_GONE := "gone"

const END_HOST_LEFT := "host-left"
const END_CONNECTION_LOST := "connection-lost"
const END_RECONNECT_TIMED_OUT := "reconnect-timed-out"
const END_LEFT := "left"
## Another member of a rollback match left it, so the match can't go on
## (CouchRollbackAdapter). Host-authoritative games never end this way: a guest
## who leaves frees their input slot.
const END_PLAYER_LEFT := "player-left"
const END_REASONS := [END_HOST_LEFT, END_CONNECTION_LOST, END_RECONNECT_TIMED_OUT, END_LEFT, END_PLAYER_LEFT]

## Reconnecting reasons besides the session's own stop reasons.
const REASON_HOST_AWAY := "host-away"
const REASON_OWN_CONNECTION := "own-connection"

## Nothing about another player being away shows for this long (0078).
const AWAY_QUIET_MS := 10_000
## A resync shorter than this never reaches the overlay.
const OVERLAY_DELAY_MS := 1000

## Session stops that mean "the session is being rebuilt", not "over".
## "link-rebuild" is CouchRollbackAdapter's: the rollback addon is rebuilding
## the WebRTC link, and both peers stall until it is back.
const RESYNC_STOPS := ["link-reset", "host-restarted", "steam-link-gap", "role-changed", "link-rebuild"]
## Host session stops that leave a host's world running. "reroute" is the
## driver's stop before CouchRoutedTransport.apply_pending_reroutes().
const HOST_STAYS_LIVE_STOPS := ["roster-too-small", "authorized-peer-left", "reroute"]
## How often the path probe is read while require_datagram is on. Its cache is
## about a second stale and each read is a JSON round-trip: diagnostics rate.
const PATH_CHECK_MS := 2000

## The backend this runs on: "web", "steam", "local", "mock" or "". Read from
## the CouchGames autoload at bind() when empty. "web" means the platform draws
## its own connection notices.
var platform := ""
## How long `reconnecting` may last before ending reconnect-timed-out. 0 picks
## the platform's: 65 s on the web (its 60 s away limit, plus time for its own
## end to arrive), 120 s on Steam (its recovery window), 60 s elsewhere.
var hold_ms := 0
## The built-in overlay (CouchConnectionOverlay). Turn it off to draw your own
## from state_changed, player_state_changed, overlay_lines() and describe_end().
var overlay_enabled := true
## One line per state change on the output.
var log_enabled := true
## The game can't live with a stream path (see the top of this file). The
## drivers set it: CouchLobbySession from its own require_datagram, and
## CouchRollbackAdapter always. Set before bind() when wiring by hand.
var require_datagram := false
## Where path entries come from: returns an Array shaped like
## CouchWebRTC.get_connection_paths(). Empty: bind() uses the CouchGames
## autoload's webrtc, when there is one.
var path_source: Callable
## A link was seen on a stream path this binding.
var on_stream_path: bool:
	get: return not _stream_paths.is_empty()

var state: String:
	get: return _state
var reason: String:
	get: return _reason
var end_reason: String:
	get: return _end_reason if _state == STATE_ENDED else ""
var is_host: bool:
	get: return _is_host
var platform_ui: bool:
	get: return platform == "web"

var _state := STATE_CONNECTING
var _reason := ""
var _end_reason := ""
var _is_host := false
var _has_baseline := false
var _session_up := false
var _own_link_down := false
## Set by CouchLobbySession on its own connection: it tells that one of each
## session's start, stop and world itself, before it tells the game, so the
## game's handlers read a state that is already up to date.
var told_by_driver := false
var _since_ms := 0                 # when _state was entered
var _now_ms := 0
var _session: Object = null
var _lobby: Object = null
var _left_game := CouchLeftGame.new()
var _rows: Array = []
var _host_id := ""
var _host_name := ""
var _left_name := ""               # who left, for player-left
var _players: Dictionary = {}      # user_id -> {state, name, quiet_since (-1 when present)}
var _overlay: Node = null
var _seeding := false
var _stream_paths: Dictionary = {}  # ufrag -> true, each reported once
var _next_path_check_ms := 0


func _process(_delta: float) -> void:
	poll(Time.get_ticks_msec())


func _ready() -> void:
	if overlay_enabled and not platform_ui and _overlay == null:
		_overlay = preload("res://addons/couch-games-sdk/netcode/connection_overlay.gd").new()
		_overlay.connection = self
		add_child(_overlay)


func _exit_tree() -> void:
	_release()


## Starts reporting for `session` (CouchSession, CouchLobbySession, or anything
## with their session_started / session_stopped / snapshot_received signals)
## and `lobby` (CouchLobby or a roster with players_changed and get_players();
## state_changed is read when present). `lobby` may be null: no player states.
func bind(session: Object, lobby: Object = null) -> void:
	_release()
	if platform.is_empty():
		platform = _detect_platform()
	if hold_ms <= 0:
		hold_ms = {"web": 65_000, "steam": 120_000}.get(platform, 60_000)
	if not path_source.is_valid():
		path_source = _detect_path_source()
	_stream_paths = {}
	_next_path_check_ms = _now_ms
	_session = session
	_lobby = lobby
	var inner: Variant = session.get("session") if session.get("session") != null else session
	if inner is CouchSession:
		(inner as CouchSession).mark_connection_bound()
	if not told_by_driver:
		session.session_started.connect(_on_session_started)
		session.session_stopped.connect(_on_session_stopped)
		session.snapshot_received.connect(_on_snapshot)
	if lobby != null:
		lobby.players_changed.connect(_on_players)
		if lobby.has_signal("state_changed"):
			lobby.state_changed.connect(_on_lobby_state)
		# The roster as it stands is the starting point, not a list of arrivals.
		_seeding = true
		_on_players(lobby.get_players())
		_seeding = false
	_since_ms = _now_ms
	_log("bound (%s, hold %d ms)" % [platform if not platform.is_empty() else "no backend", hold_ms])


## Ends now with connection-lost, for a driver that learns the connection is
## over before any session started (a session stop is ignored while
## connecting). Keeps the session and lobby.
func fail() -> void:
	_end(END_CONNECTION_LOST)


## Ends with `left`: the local player is done. Lets go of the session and lobby.
func close() -> void:
	_end(END_LEFT)
	_release()


func poll(now_ms: int) -> void:
	_now_ms = now_ms
	if _lobby != null and _left_game.tick(now_ms):
		_on_players(_rows)
	if _state == STATE_RECONNECTING and now_ms - _since_ms >= hold_ms:
		_end(END_RECONNECT_TIMED_OUT)
	for user_id in _players:
		var p: Dictionary = _players[user_id]
		if p["state"] == PLAYER_CONNECTED and p["quiet_since"] >= 0 and now_ms - int(p["quiet_since"]) >= AWAY_QUIET_MS:
			_set_player(user_id, PLAYER_AWAY)
	if require_datagram and _session_up and _state != STATE_ENDED and path_source.is_valid() and now_ms >= _next_path_check_ms:
		_next_path_check_ms = now_ms + PATH_CHECK_MS
		_check_paths()


func get_player_state(user_id: String) -> String:
	if _players.has(user_id):
		return _players[user_id]["state"]
	return PLAYER_GONE


## {user_id: state} for every other player still tracked.
func get_players_state() -> Dictionary:
	var out := {}
	for user_id in _players:
		out[user_id] = _players[user_id]["state"]
	return out


## The lines the built-in overlay shows now; empty when it shows nothing. Always
## empty on the web, where the platform draws these notices.
func overlay_lines() -> Array:
	if platform_ui:
		return []
	if _state == STATE_ENDED:
		return [describe_end(_end_reason, _left_name if _end_reason == END_PLAYER_LEFT else _host_name)]
	var lines: Array = []
	if _state == STATE_RECONNECTING and _now_ms - _since_ms >= OVERLAY_DELAY_MS:
		lines.append("Reconnecting…")
	for user_id in _players:
		var p: Dictionary = _players[user_id]
		if p["state"] == PLAYER_AWAY:
			lines.append("%s's away" % _name_or(p["name"], "A player"))
	return lines


## Player-facing text for an end reason, in the platform's words. `name` is the
## player who left: the host for host-left, the member who left for
## player-left (CouchRollbackAdapter.left_player_name). An unknown reason reads
## as connection-lost.
static func describe_end(end: String, name: String = "") -> String:
	match end:
		END_HOST_LEFT:
			return "%s left the game" % _name_or(name, "The host")
		END_PLAYER_LEFT:
			return "%s left the game" % _name_or(name, "A player")
		END_RECONNECT_TIMED_OUT:
			return "Couldn't reconnect in time"
		END_LEFT:
			return "You left the game"
		_:
			return "Lost the connection to the game"


# --- facts ---------------------------------------------------------------------

func _on_session_started(_epoch: int, is_host_role: bool, _slot: int, peer_id: String, peer_name: String) -> void:
	if _state == STATE_ENDED:
		# Over. A session that starts after it (under a new host, after the
		# host role moved) must not rename the host the end names.
		return
	_is_host = is_host_role
	_session_up = true
	if not is_host_role:
		_host_id = _host_id if not _host_id.is_empty() else _host_from_roster()
		if _host_id.is_empty():
			_host_id = peer_id
		if not peer_name.is_empty():
			_host_name = peer_name
		else:
			# From the roster as it stands, for an end that comes after the
			# roster has dropped the host (a Steam recovery that finds them gone).
			_remember_host_name(_host_id)
		# A session that says it has no baseline (CouchRollbackAdapter) is
		# playing from its start; every other guest waits for a snapshot.
		_has_baseline = _session != null and _session.get("baseline_required") == false
	_settle()


func _on_snapshot(_body: Dictionary) -> void:
	_has_baseline = true
	_settle()


func _on_session_stopped(stop_reason: String) -> void:
	if _state == STATE_ENDED or _state == STATE_CONNECTING:
		return
	_session_up = false
	if _is_host and stop_reason in HOST_STAYS_LIVE_STOPS:
		_session_up = true   # the host's world runs on; the next start finds it live
		return
	if stop_reason == "lobby-unavailable" and (_own_link_down or (_lobby != null and str(_lobby.get("state")) == "reconnecting")):
		# The lobby is getting its own link back, and the session with it. The
		# session may hear of that before this connection does.
		return
	if stop_reason in RESYNC_STOPS:
		_enter(STATE_RECONNECTING, stop_reason)
	elif stop_reason == END_PLAYER_LEFT:
		# A rollback session (CouchRollbackAdapter) saw a member of the match
		# gone. It names them; a gone host is host-left, on the web too, since
		# gone is never away.
		var who := _session_field("left_player_id")
		if not _is_host and not who.is_empty() and who == _host_id:
			_end(END_HOST_LEFT)
		else:
			_left_name = _session_field("left_player_name")
			_end(END_PLAYER_LEFT)
	elif stop_reason == "host-left" and _host_role_unheld():
		# The roster names no host, but this guest's host is still in it:
		# nothing has changed hands, and the session says hello again once a
		# host is named. On the web and off it.
		_enter(STATE_RECONNECTING, REASON_HOST_AWAY)
	elif stop_reason == "host-left" or (not _is_host and stop_reason == "roster-too-small"):
		if platform_ui:
			# On the web a host who left ends the room and unloads the game, so
			# a game still running was left by a host that is only away.
			_enter(STATE_RECONNECTING, REASON_HOST_AWAY if stop_reason == "host-left" else stop_reason)
		elif stop_reason == "host-left":
			_end(END_HOST_LEFT)
		else:
			_end(END_CONNECTION_LOST)
	elif stop_reason == "stopped":
		_end(END_LEFT)
	else:
		_end(END_CONNECTION_LOST)


func _on_lobby_state(lobby_state: String) -> void:
	if _state == STATE_ENDED:
		return
	match lobby_state:
		"reconnecting":
			if _state != STATE_CONNECTING:
				_own_link_down = true
				_enter(STATE_RECONNECTING, REASON_OWN_CONNECTION)
		"joined":
			if _own_link_down:
				_own_link_down = false
				_settle()
		"failed":
			_end(END_CONNECTION_LOST)
		"leaving":
			_end(END_LEFT)
		"host-left":
			# The lobby's original owner is gone (Steam), not the local player:
			# contract rule 3.4b. It comes before the lobby drops its roster, so
			# the old host's row still names them.
			_remember_host_name(_host_id if not _host_id.is_empty() else _host_from_roster())
			_end(END_HOST_LEFT)


func _on_players(rows: Array) -> void:
	var my_id := _local_id()
	_rows = rows
	var moved := _host_moved()
	if moved and _host_name.is_empty() and _players.has(_host_id):
		# Read before the rows below drop the old host's entry.
		_host_name = str(_players[_host_id]["name"])
	var statuses := {}
	for row in rows:
		var user_id := _field(row, "user_id", "userId")
		if not user_id.is_empty() and user_id != my_id:
			statuses[user_id] = _field(row, "status", "status")
	_left_game.observe(statuses, _now_ms)
	var present := {}
	for row in rows:
		var user_id := _field(row, "user_id", "userId")
		if user_id.is_empty() or user_id == my_id or _left_game.has_left(user_id):
			continue
		present[user_id] = true
		var name := _field(row, "username", "username")
		var away := _field(row, "status", "status") == "disconnected"
		if not _players.has(user_id):
			_players[user_id] = {"state": "", "name": name, "quiet_since": -1}
			_set_player(user_id, PLAYER_CONNECTED)
		var p: Dictionary = _players[user_id]
		p["name"] = name if not name.is_empty() else p["name"]
		if away:
			if p["quiet_since"] < 0:
				p["quiet_since"] = _now_ms
		else:
			p["quiet_since"] = -1
			if p["state"] == PLAYER_AWAY:
				_set_player(user_id, PLAYER_CONNECTED)
	for user_id in _players.keys():
		if present.has(user_id):
			continue
		var p: Dictionary = _players[user_id]
		if platform_ui and not _is_host and user_id == _host_id and _state != STATE_ENDED and not moved and not _left_game.has_left(user_id):
			# 0078: an away host is left out of the roster, not marked.
			if p["quiet_since"] < 0:
				p["quiet_since"] = _now_ms
			continue
		_players.erase(user_id)
		player_state_changed.emit(user_id, PLAYER_GONE)
		_log("%s is %s" % [user_id, PLAYER_GONE])
	if moved:
		# Contract rule 3.4c: the match was the old host's world, and nothing
		# carries it to the new host, so it is over for every member, the new
		# host included, named for the old host. Last, so a game reading player
		# states when it hears the end already finds the old host gone.
		_log("the host role moved from %s" % _host_id)
		_end(END_HOST_LEFT)
	elif _state == STATE_RECONNECTING and _reason == REASON_HOST_AWAY and not platform_ui and not _host_id.is_empty() and not present.has(_host_id):
		# Away while no one held the host role, and now gone: no session is
		# running to say so (rule 6.role.1).
		_remember_host_name(_host_id)
		_end(END_HOST_LEFT)


# --- state ---------------------------------------------------------------------

func _check_paths() -> void:
	var entries: Array = path_source.call()
	for entry in entries:
		if not entry is Dictionary:
			continue
		var path: Dictionary = entry
		# No selected pair yet, or a pair whose candidate wasn't in the stats
		# report (protocol ""): nothing known, so nothing to warn about.
		if not bool(path.get("selected", false)) or str(path.get("protocol", "")).is_empty():
			continue
		if bool(path.get("is_datagram", false)):
			continue
		var ufrag := str(path.get("ufrag", ""))
		if _stream_paths.has(ufrag):
			continue
		_stream_paths[ufrag] = true
		var how := describe_path(path)
		push_warning("CouchConnection: a WebRTC link runs over %s, not UDP. This game needs datagrams, so it will stall whenever a packet is lost. The player's network is most likely blocking UDP." % how)
		stream_path_detected.emit(path.duplicate())


## How a path entry travels, in words: "a TURN relay over TCP", "TCP", ...
static func describe_path(path: Dictionary) -> String:
	var relay := str(path.get("relay_protocol", ""))
	if str(path.get("local_type", "")) == "relay" and not relay.is_empty():
		return "a TURN relay over %s" % relay.to_upper()
	var protocol := str(path.get("protocol", ""))
	return protocol.to_upper() if not protocol.is_empty() else "an unknown path"


## The state the facts point to when nothing is wrong.
func _settle() -> void:
	if _state == STATE_ENDED or _own_link_down or not _session_up:
		return
	_enter(STATE_LIVE if _is_host or _has_baseline else STATE_SYNCING, "")


func _enter(new_state: String, new_reason: String) -> void:
	if _state == STATE_ENDED or (_state == new_state and _reason == new_reason):
		return
	var old := _state
	_state = new_state
	_reason = new_reason
	_since_ms = _now_ms
	_log("%s -> %s%s" % [old, new_state, " (%s)" % new_reason if not new_reason.is_empty() else ""])
	state_changed.emit(new_state, new_reason)
	if new_state == STATE_ENDED:
		end_told.emit(new_reason)


func _end(end: String) -> void:
	if _state == STATE_ENDED:
		return
	_end_reason = end
	ending.emit(end)
	# The connection is over: a guest's unconfirmed state moves will never be
	# sent (CouchSession.send_state). The rollback adapter has none.
	if _session != null and _session.has_method("drop_unconfirmed_state"):
		_session.drop_unconfirmed_state(end)
	_enter(STATE_ENDED, end)


func _set_player(user_id: String, player_state: String) -> void:
	var p: Dictionary = _players[user_id]
	if p["state"] == player_state:
		return
	p["state"] = player_state
	if _seeding:
		return
	player_state_changed.emit(user_id, player_state)
	_log("%s is %s" % [user_id, player_state])


func _release() -> void:
	if _session != null:
		for pair in [["session_started", _on_session_started], ["session_stopped", _on_session_stopped], ["snapshot_received", _on_snapshot]]:
			if _session.is_connected(pair[0], pair[1]):
				_session.disconnect(pair[0], pair[1])
	if _lobby != null:
		if _lobby.is_connected("players_changed", _on_players):
			_lobby.disconnect("players_changed", _on_players)
		if _lobby.has_signal("state_changed") and _lobby.is_connected("state_changed", _on_lobby_state):
			_lobby.disconnect("state_changed", _on_lobby_state)
	_session = null
	_lobby = null
	_rows = []
	_left_game = CouchLeftGame.new()


func _log(line: String) -> void:
	if log_enabled:
		print("CouchConnection: " + line)


func _local_id() -> String:
	if _lobby == null or not _lobby.has_method("get_me"):
		return ""
	return _field(_lobby.get_me(), "user_id", "userId")


## Who the roster names host now, "" for no one (an away host is left out of
## the roster on the web). get_host() when the lobby has it, since the roster
## contract promises only that (rows may carry no `role`, G13 Q6), else the
## row whose role is host.
func _host_from_roster() -> String:
	if _lobby == null:
		return ""
	if _lobby.has_method("get_host"):
		return _field(_lobby.get_host(), "user_id", "userId")
	if not _lobby.has_method("get_players"):
		return ""
	for row in _lobby.get_players():
		if _field(row, "role", "role") == "host":
			return _field(row, "user_id", "userId")
	return ""


## The host role is on another member's row while a session runs or is being
## rebuilt (contract rule 3.4c): the platform passed it on when the host left
## or was away too long (platform decision 0096). Only once a guest's session
## has started and learned its host, so the first roster is never a move, and
## a host's own connection, which knows no other host, never reads one.
## A guest whose host's row is in the roster while no one is named host.
func _host_role_unheld() -> bool:
	if _is_host or _host_id.is_empty() or not _host_from_roster().is_empty() or _left_game.has_left(_host_id):
		return false
	for row in _rows:
		if _field(row, "user_id", "userId") == _host_id:
			return true
	return false


func _host_moved() -> bool:
	if _host_id.is_empty() or _state == STATE_ENDED:
		return false
	var now_host := _host_from_roster()
	return not now_host.is_empty() and now_host != _host_id


## Names the host for the end text from its roster row, unless a name is known.
func _remember_host_name(host_id: String) -> void:
	if _host_name.is_empty() and _players.has(host_id):
		_host_name = str(_players[host_id]["name"])


func _session_field(key: String) -> String:
	var value: Variant = _session.get(key) if _session != null else null
	return "" if value == null else str(value)


func _detect_platform() -> String:
	var tree := Engine.get_main_loop() as SceneTree
	var sdk: Node = tree.root.get_node_or_null("CouchGames") if tree != null else null
	if sdk == null:
		return ""
	return str(sdk.get("backend_name"))


func _detect_path_source() -> Callable:
	var tree := Engine.get_main_loop() as SceneTree
	var sdk: Node = tree.root.get_node_or_null("CouchGames") if tree != null else null
	var webrtc: Variant = sdk.get("webrtc") if sdk != null else null
	if webrtc is Object and (webrtc as Object).has_method("get_connection_paths"):
		return Callable(webrtc, "get_connection_paths")
	return Callable()


static func _field(row: Variant, key: String, alt: String) -> String:
	if row is Dictionary:
		var d: Dictionary = row
		var value: Variant = d.get(key, d.get(alt))
		return "" if value == null else str(value)
	if row is Object:
		var value: Variant = row.get(key)
		return "" if value == null else str(value)
	return ""


static func _name_or(name: String, fallback: String) -> String:
	return name if not name.is_empty() else fallback
