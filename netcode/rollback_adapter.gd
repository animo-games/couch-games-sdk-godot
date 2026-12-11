## CouchConnection states for a rollback game (the `rollback` profile in
## docs/plans/standard-connection-design.md; docs/connections.md).
##
## A rollback game doesn't run a CouchSession: two peers simulate the same world
## over a WebRTC mesh, and the rollback addon rebuilds a dropped link itself.
## This adapter reads that stack's own signals and presents them to a
## CouchConnection as a session, so a rollback game gets the same connection
## states, player states, overlay, log lines and end reasons as every other
## Couch game.
##
##   var adapter := CouchRollbackAdapter.new()
##   add_child(adapter)
##   adapter.bind(controller, connection, CouchGames.lobby)
##   adapter.connection.state_changed.connect(_on_connection_state)
##
## `controller` is the rollback addon's RollbackSessionController, `connection`
## the CouchWebRTCConnection it runs on (or null: the controller's `transport`).
## Both are read through signal names only, so the SDK takes no dependency on
## the rollback addon and this file names neither it nor webrtc/.
##
## The mapping:
##   controller.segment_started (the first)  -> live. Later segments are level
##                                               transitions: nothing changes.
##   link.peer_recovery_started              -> reconnecting (link-rebuild)
##   link.peer_recovered                     -> live
##   a member of the match is gone           -> ended: player-left, or host-left
##   (its own connection's player state)        when they were the host. At once,
##                                               not when the stack gives up.
##   controller.segment_failed,
##   link.transport_failed                   -> ended: host-left when the other
##                                               player was the host and has left
##                                               the lobby. If a member's leave
##                                               is settling (CouchLeftGame's 3 s),
##                                               it waits for the settle: gone is
##                                               player-left, back is
##                                               connection-lost, out of the
##                                               roster is gone (or host-left,
##                                               away on the web, for the
##                                               host). Anything else
##                                               (a reload, a drop) is
##                                               connection-lost. The raw reason
##                                               is failure_reason.
## There is no snapshot to wait for, so a guest goes straight to live.
##
## The members of the match are the other rows in the lobby at the first
## segment. A row that arrives later (a spectator) can leave without ending it.
##
## The connection runs with require_datagram on, so a link that lands on a TCP
## relay is warned about once (CouchConnection.stream_path_detected).
##
## Not covered yet: a player who reloads comes back to a session that has
## already failed (the rejoin hook is a later step). A reload is not a leave,
## so it still ends connection-lost when the stack fails.
class_name CouchRollbackAdapter
extends Node

## CouchConnection reads these three; snapshot_received is never emitted.
signal session_started(epoch: int, is_host: bool, local_slot: int, peer_id: String, peer_name: String)
signal session_stopped(reason: String)
signal snapshot_received(body: Dictionary)

## The stop reason while the rollback addon rebuilds the link.
const STOP_LINK_REBUILD := "link-rebuild"
## The stop reason for any rollback failure; failure_reason has the detail.
const STOP_SESSION_FAILED := "session-failed"
## The stop reason when a member of the match is gone. CouchConnection ends
## player-left, or host-left when that member is its host.
const STOP_PLAYER_LEFT := "player-left"

## Passed to the CouchConnection that bind() creates; set before bind().
var platform := ""
var hold_ms := 0
var overlay_enabled := true
var log_enabled := true

## CouchConnection reads this: a rollback session has no baseline snapshot.
var baseline_required: bool:
	get: return false
## The CouchConnection bind() created; kept after close() so its end can be read.
var connection: CouchConnection:
	get: return _connection
## The rollback stack's own words for the failure that ended the session, or
## "player-gone: <id>" when the adapter ended it because a member was gone.
var failure_reason: String:
	get: return _failure_reason
## The member whose leave ended the match (player-left or host-left); empty
## otherwise. CouchConnection reads both.
var left_player_id: String:
	get: return _left_id
## Their name, for CouchConnection.describe_end(END_PLAYER_LEFT, name).
var left_player_name: String:
	get: return _left_name

var _controller: Object = null
var _link: Object = null
var _lobby: Object = null
var _connection: CouchConnection = null
var _started := false
var _link_down := false
var _failed := false
var _failure_reason := ""
var _peer_id := ""
var _peer_name := ""
var _members := {}                 # user_id -> {name, host}, read at the first segment
var _left_game := CouchLeftGame.new()
var _waiting_on := ""              # a member whose leave was settling when the stack failed
var _left_id := ""
var _left_name := ""
var _now_ms := 0


func _init() -> void:
	# Like the overlay: keep reporting while a stalled game pauses the tree.
	process_mode = Node.PROCESS_MODE_ALWAYS


func _process(_delta: float) -> void:
	poll(Time.get_ticks_msec())


func _exit_tree() -> void:
	_release()


## Starts reporting for `controller` over `link` (null: controller.transport)
## and `lobby`. A second bind() lets go of the first and starts a fresh
## connection.
func bind(controller: Object, link: Object, lobby: Object) -> void:
	_release()
	if _connection != null:
		remove_child(_connection)
		_connection.free()
	_controller = controller
	_link = link if link != null else controller.get("transport")
	_lobby = lobby
	_started = false
	_link_down = false
	_failed = false
	_failure_reason = ""
	_peer_id = ""
	_peer_name = ""
	_members = {}
	_left_game = CouchLeftGame.new()
	_waiting_on = ""
	_left_id = ""
	_left_name = ""
	_connect(_controller, "segment_started", _on_segment_started)
	_connect(_controller, "segment_failed", _on_failed)
	_connect(_link, "peer_recovery_started", _on_recovery_started)
	_connect(_link, "peer_recovered", _on_recovered)
	_connect(_link, "transport_failed", _on_failed)
	_connection = CouchConnection.new()
	_connection.platform = platform
	_connection.hold_ms = hold_ms
	_connection.overlay_enabled = overlay_enabled
	_connection.log_enabled = log_enabled
	_connection.require_datagram = true   # the rollback profile always needs UDP
	add_child(_connection)
	_connection.poll(_now_ms)
	_connection.bind(self, lobby)
	# After the connection's own, so a gone it reports comes first.
	_connection.player_state_changed.connect(_on_player_state)
	_connect(_lobby, "players_changed", _on_players)
	if _lobby != null:
		_left_game.observe(_statuses(_lobby.get_players()), _now_ms)


## The local player is done: the connection ends `left`, and every signal is
## released.
func close() -> void:
	_release()
	if _connection != null:
		_connection.close()


func poll(now_ms: int) -> void:
	_now_ms = now_ms
	if _connection != null:
		_connection.poll(now_ms)
	if _lobby != null:
		_left_game.tick(now_ms)
		_check_wait()


# --- the rollback stack's facts ---------------------------------------------------

func _on_segment_started(_seg_index: int, _session: Object) -> void:
	if _started or _failed:
		return
	_started = true
	_remember_members()
	_emit_started()


func _on_recovery_started(_peer: String, _net_id: int) -> void:
	if not _started or _failed or _link_down:
		return
	_link_down = true
	session_stopped.emit(STOP_LINK_REBUILD)


func _on_recovered(_peer: String, _net_id: int, _duration_ms: int) -> void:
	if not _link_down or _failed:
		return
	_link_down = false
	_emit_started()


func _on_failed(reason: String) -> void:
	if _failed:
		return
	_failed = true
	_failure_reason = reason
	if not _started:
		_connection.fail()
		return
	# A member already gone ended the match in _on_player_state.
	for user_id in _members:
		if _members[user_id]["host"] and not _in_roster(user_id):
			session_stopped.emit("host-left")   # off the web; away on the web
			return
	for user_id in _members:
		if _left_game.is_settling(user_id):
			# The link failed before the leave counted: wait for the settle.
			_waiting_on = user_id
			return
	session_stopped.emit(STOP_SESSION_FAILED)


# --- the lobby's facts -----------------------------------------------------------

## A member of the match is gone: it can't go on.
func _on_player_state(user_id: String, state: String) -> void:
	if state != CouchConnection.PLAYER_GONE or not _started or not _members.has(user_id):
		return
	if _failed and _waiting_on.is_empty():
		return   # already ended
	_end_for_gone(user_id)


func _on_players(rows: Array) -> void:
	_left_game.observe(_statuses(rows), _now_ms)
	_check_wait()


## The settle a failure is waiting on has ended. This reads the adapter's own
## CouchLeftGame, not the connection's gone: the two run on their own clocks
## in the tree, so either can see the settle end first.
##   it counted as left             -> player-left (or host-left)
##   the row left the roster        -> the failure rules again: a host is
##                                     host-left (away on the web), anyone
##                                     else is gone
##   it went back to the game, away -> the leave never happened:
##                                     connection-lost
func _check_wait() -> void:
	if _waiting_on.is_empty() or _left_game.is_settling(_waiting_on):
		return
	var user_id := _waiting_on
	if _left_game.has_left(user_id):
		_end_for_gone(user_id)
	elif not _in_roster(user_id):
		if _members[user_id]["host"]:
			_waiting_on = ""
			session_stopped.emit("host-left")
		else:
			_end_for_gone(user_id)
	else:
		_waiting_on = ""
		session_stopped.emit(STOP_SESSION_FAILED)


func _end_for_gone(user_id: String) -> void:
	_waiting_on = ""
	_left_id = user_id
	_left_name = _members[user_id]["name"]
	if not _failed:
		_failed = true
		_failure_reason = "player-gone: %s" % user_id
	session_stopped.emit(STOP_PLAYER_LEFT)


# --- helpers ---------------------------------------------------------------------

func _emit_started() -> void:
	var host := _is_host()
	session_started.emit(0, host, 0 if host else 1, _peer_id, _peer_name)


## The members of the match: every other row in the lobby at the first
## segment. A row that arrives later is not in the match. The first is the
## peer session_started names (the rollback profile is two players).
func _remember_members() -> void:
	var me := _field(_lobby.get_me(), "user_id")
	for row in _lobby.get_players():
		var user_id := _field(row, "user_id")
		if user_id.is_empty() or user_id == me:
			continue
		_members[user_id] = {"name": _field(row, "username"), "host": _field(row, "role") == "host"}
		if _peer_id.is_empty():
			_peer_id = user_id
			_peer_name = _field(row, "username")


## {user_id: status} for every row but the local player's, as CouchLeftGame
## reads it.
func _statuses(rows: Array) -> Dictionary:
	var me := _field(_lobby.get_me(), "user_id")
	var out := {}
	for row in rows:
		var user_id := _field(row, "user_id")
		if not user_id.is_empty() and user_id != me:
			out[user_id] = _field(row, "status")
	return out


func _in_roster(user_id: String) -> bool:
	for row in _lobby.get_players():
		if _field(row, "user_id") == user_id:
			return true
	return false


func _is_host() -> bool:
	return _lobby != null and bool(_lobby.is_host())


func _connect(source: Object, sig: String, target: Callable) -> void:
	if source != null and source.has_signal(sig) and not source.is_connected(sig, target):
		source.connect(sig, target)


func _release() -> void:
	for pair in [[_controller, "segment_started", _on_segment_started], [_controller, "segment_failed", _on_failed],
			[_link, "peer_recovery_started", _on_recovery_started], [_link, "peer_recovered", _on_recovered],
			[_link, "transport_failed", _on_failed], [_lobby, "players_changed", _on_players],
			[_connection, "player_state_changed", _on_player_state]]:
		var source: Object = pair[0]
		if source != null and is_instance_valid(source) and source.has_signal(pair[1]) and source.is_connected(pair[1], pair[2]):
			source.disconnect(pair[1], pair[2])
	_controller = null
	_link = null
	_lobby = null


static func _field(row: Variant, key: String) -> String:
	if row is Dictionary:
		var d: Dictionary = row
		var value: Variant = d.get(key, d.get("userId") if key == "user_id" else null)
		return "" if value == null else str(value)
	if row is Object:
		var value: Variant = (row as Object).get(key)
		return "" if value == null else str(value)
	return ""
