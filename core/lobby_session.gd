## The standard driver for host-authoritative games (docs/connections.md).
##
## Picks the transport (WebRTC per guest, the lobby tunnel where WebRTC doesn't
## work), owns the CouchSession and a CouchConnection, polls them, re-evaluates
## on lobby changes and applies the baseline rules: a host answers each guest
## hello with the whole world, to that guest alone, and sends it to everyone
## when its own session starts. CouchSession stays public for games that need
## finer control.
##
## The world is marked. On the wire a snapshot's body is the driver's own frame
## around the game's: {"couch": "world", "body": ...} for the whole world (from
## snapshot_provider, or every send_snapshot() of a host that has none),
## {"couch": "update", "body": ...} for what the game sends beside its
## snapshot_provider, {"couch": "none"} from a host with no snapshot_provider
## where the world would be. A guest is `syncing` until a world of its
## session's epoch arrives. Until then nothing is delivered, and it asks by
## saying hello again, BASELINE_ASK_LIMIT times, each wait twice the last; then
## the connection ends connection-lost and the session stops. The hello and the
## world travel apart (on the star, on different channels), so a world that
## arrives first is kept for the hello of its epoch.
##
##   var net := CouchLobbySession.new()
##   net.snapshot_provider = func(): return {"revision": _revision, "board": _board}
##   add_child(net)
##   net.snapshot_received.connect(_apply_snapshot)
##   net.connection.state_changed.connect(_on_connection_state)   # after start()
##   net.start(CouchGames.lobby)
##
## What it does for the game, on top of CouchSession:
##   - the transport: CouchSessionTransport.pick() with `prefer` (PREFER_ROUTED
##     by default; Steam always gets its lobby wire). A refusal is reported on
##     transport_refused and nothing starts;
##   - the first evaluate() waits until the transport is ready (every guest
##     routed), or ready_timeout_ms, since a guest's hello retry recovers anyway;
##   - re-routing: when a WebRTC link dies for good (reroute_pending: rebuilds
##     exhausted, a rebuild that never connected, or no peer connection), the
##     host stops the session ("reroute"), moves the guest, and starts a new
##     epoch; the moved guest resyncs when its route ack arrives;
##   - a CouchConnection, bound and polled, as `connection`. When it ends
##     host-left (the host left, or the host role moved: contract rule 3.4c)
##     the driver stops its session ("host-left") and transport, so no session
##     runs under a new host;
##   - the role: the WebRTC transports are made for the role the lobby gives
##     this player. When it changes (a solo player a guest joins becomes the
##     host), the driver stops the session "role-changed" and picks again, with
##     the same connection. `transport` and `session` are then new objects, and
##     null while the pick runs. Once the connection has ended, a new role
##     starts nothing;
##   - drop_in and pause_on_drop, below.
##
## Time: in the tree, _process calls poll(Time.get_ticks_msec()), also while
## the tree is paused (PROCESS_MODE_ALWAYS). A fixture that keeps the node out
## of the tree calls poll(now_ms) itself.
##
## Lives in core/, not netcode/, because it calls CouchSessionTransport.pick(),
## which names webrtc/ (see core/session_transport.gd).
class_name CouchLobbySession
extends Node

signal session_started(epoch: int, is_host: bool, local_slot: int, peer_id: String, peer_name: String)
signal session_stopped(reason: String)
signal snapshot_received(body: Dictionary)
signal intent_received(body: Dictionary, sender_id: String)
signal input_received(body: Dictionary, sender_id: String)
signal rejected(reason: String, sender_id: String)
signal transport_gap(peer_id: String, reason: String)
## Host: a guest asked for full state. The driver already answers it from
## snapshot_provider.
signal hello_received(sender_id: String)
## Host, more than one input slot: a guest took or freed an input slot.
signal player_joined(peer_id: String, slot: int)
signal player_left(peer_id: String, slot: int)
## Guest: the host moved this player's slot mid-session.
signal local_slot_changed(old_slot: int, new_slot: int)
## Guest: held intents that will never be sent (docs/connections.md).
signal held_intents_dropped(count: int, reason: String)
## State moves (docs/connections.md, "State moves"). Host: a guest's keyed
## move. Guest: the host has it; it is being sent again after a new world;
## unconfirmed moves that will never be sent.
signal state_received(key: String, value: Variant, sender_id: String)
signal state_confirmed(key: String)
signal state_replayed(key: String, value: Variant)
signal state_moves_dropped(count: int, reason: String)
## This player can't play on this transport: pick() refused it, or the host
## refused its route (require_datagram and no WebRTC here). For an error that
## starts with "webrtc-blocked:", CouchWebRTCProbe.describe(<the rest>) gives a
## player-facing line.
signal transport_refused(error: String)
## pause_on_drop only: pause or resume the game. `reason` is PAUSE_RECONNECTING
## or PAUSE_PLAYER_AWAY while paused, "" when resumed.
signal pause_changed(paused: bool, reason: String)

const PAUSE_RECONNECTING := "reconnecting"
const PAUSE_PLAYER_AWAY := "player-away"
const DEFAULT_READY_TIMEOUT_MS := 5000
## Guest with no world for its session: the first wait before it asks the host
## again, and how many times it asks. Each wait is twice the last, so it asks
## 0.5, 1.5, 3.5, 7.5, 15.5 and 31.5 s after the start and gives up at 63.5 s.
const BASELINE_ASK_FIRST_MS := 500
const BASELINE_ASK_LIMIT := 6

const FRAME := "couch"
const FRAME_WORLD := "world"
const FRAME_UPDATE := "update"
const FRAME_NONE := "none"

## Host only. Returns the full authoritative state, as a Dictionary, that is sent
## to each guest on hello, on host session start and after recovery. Without
## one, every send_snapshot() must be the whole world, and guests are `syncing`
## until the game sends it.
var snapshot_provider: Callable

# --- set before start() --------------------------------------------------------

## The CouchSessionTransport preference. Every player in a lobby must use the
## same one, so ship it in the build.
var prefer: String = CouchSessionTransport.PREFER_ROUTED
## Never put a player on the lobby tunnel: a player who can't use WebRTC is
## refused (transport_refused) instead. For games that can't live with the
## tunnel's latency.
var require_datagram := false
## Drop-in, drop-out: set it when your game has both "Handles a guest leaving"
## and "Takes mid-game arrivals" on. A host whose last guest leaves keeps its
## session and world, and the next arrival joins it. Needs
## policy.max_input_players > 1.
var drop_in := false
## Pause while a player the game needs is missing: emits pause_changed. The
## host pauses while a guest with an input slot is away (after the platform's
## 10 quiet seconds) or its own connection is reconnecting; a guest pauses
## while its connection is reconnecting, which includes the host being away.
## The game applies the pause. Off by default: the host keeps playing.
var pause_on_drop := false
## The session policy (max_input_players, intent_hold_ms, ...). null = defaults.
var policy: CouchSessionPolicy = null
## How long the first evaluate() waits for every guest to be routed.
var ready_timeout_ms := DEFAULT_READY_TIMEOUT_MS
## The WebRTC preflight probe's bound (pick()'s probe_timeout_ms).
var probe_timeout_ms := CouchWebRTCProbe.DEFAULT_TIMEOUT_MS

# --- read-only -----------------------------------------------------------------

var session: CouchSession:
	get: return _session
## The transport in use: a CouchRoutedTransport under PREFER_ROUTED.
var transport: Object:
	get: return _transport
## The picked kind (CouchSessionTransport.KIND_*), or "injected".
var transport_kind: String:
	get: return _kind
## Created by start(); kept after stop() so its end state can still be read.
var connection: CouchConnection:
	get: return _connection
var paused: bool:
	get: return _paused
var pause_reason: String:
	get: return _pause_reason

var _lobby: Object
var _transport: Object
var _session: CouchSession
var _connection: CouchConnection
var _kind := ""
var _starting := false
var _generation := 0          # stop() during the pick discards its result
var _waiting_ready := false
var _ready_deadline_ms := 0
var _reroute_pending := false
var _now_ms := 0
var _polled := false
var _paused := false
var _pause_reason := ""
var _warned_no_provider := false
var _picking_again := false   # the pick that runs is for a role change
var _pick_out := false        # a transport is being picked, also one no longer wanted
var _ending := false          # the game is being told of an end
var _counts := {}             # the last session's counts(), for the next (rule 6.restart.1)
signal _pick_back
signal _end_told
var _role_kept := false       # the transport was picked for a role and keeps it
var _as_host := false         # ...this one
## What belongs to one bound session, so a handler that starts the next one
## can't mix them up: {syncing, asks, ask_at_ms, quiet, early_epoch, early}.
## `syncing`: a guest with no world of its epoch. `quiet`: nothing more to ask.
## `early`: the world that arrived before its epoch's hello, or null.
var _run: Dictionary = {}


## Begin driving a session over `lobby`, defaulting to the CouchGames autoload's
## lobby. `transport_override` drives an already built transport instead of
## picking one. Does nothing if already started or starting. A coroutine: the
## pick may join signaling and run the WebRTC probe first.
func start(lobby: Object = null, transport_override: Object = null) -> void:
	# A pick for a role change whose connection has ended starts nothing: this
	# start takes its place.
	var over := _connection != null and _connection.state == CouchConnection.STATE_ENDED
	if (_session != null and not over) or (_starting and not (_picking_again and over)):
		return
	var sdk := _sdk()
	if lobby == null and sdk != null:
		lobby = sdk.get("lobby")
	if lobby == null:
		push_error("CouchLobbySession: no lobby to drive")
		return
	# Also from a session_stopped handler of a role change: this start has the
	# last word over the pick that would have followed.
	_generation += 1
	if _ending or _session != null:
		# The game hears the whole end first, then of the new match. A session
		# whose connection has ended stops once every ended handler has run.
		var generation := _generation
		await _end_told
		if generation != _generation:
			if transport_override != null and transport_override.has_method("close"):
				transport_override.close()
			return
	if transport_override != null:
		_starting = false
		_bind(lobby, transport_override, "injected", false)
		return
	await _pick(lobby, false)


## Picks a transport for the role the lobby gives this player and binds a
## session to it. `again`: a role change; the connection goes on.
func _pick(lobby: Object, again: bool) -> void:
	_starting = true
	_picking_again = again
	var generation := _generation
	# One pick at a time: a star that closes leaves WebRTC signaling, which the
	# next pick's star shares.
	while _pick_out:
		await _pick_back
		if generation != _generation:
			return
	while true:
		var as_host := bool(lobby.is_host())
		_pick_out = true
		var picked: Dictionary = await _pick_transport(lobby)
		_pick_out = false
		if generation != _generation:
			if picked.transport != null:
				picked.transport.close()
			_pick_back.emit()
			return
		# Over while it was being picked: a role change starts no new match.
		if again and _connection.state == CouchConnection.STATE_ENDED:
			_starting = false
			if picked.transport != null:
				picked.transport.close()
			return
		# The role moved meanwhile: what was picked is for the old one. The
		# transports read the role themselves, some time during the pick.
		var role := bool(lobby.is_host())
		if picked.transport == null:
			if role != as_host:
				continue
			_starting = false
			transport_refused.emit(str(picked.error))
			return
		if picked.transport.has_method("made_for") and not picked.transport.made_for(role):
			picked.transport.close()
			continue
		_starting = false
		_bind(lobby, picked.transport, str(picked.kind), again)
		return


## The pick itself. A gate replaces it to hold a pick open.
func _pick_transport(lobby: Object) -> Dictionary:
	var sdk := _sdk()
	var webrtc: Variant = sdk.get("webrtc") if sdk != null else null
	return await CouchSessionTransport.pick(lobby, webrtc, prefer, probe_timeout_ms, require_datagram)


## Ends the session and closes its transport. Safe to call repeatedly. The
## connection ends `left` and stays readable.
func stop() -> void:
	_generation += 1   # also a start() that waits for an end to be told
	_shut_down("stopped")


## The connection has ended under the running session: the match is over,
## whatever ended it (the host left or the role moved, a hold that ran out, the
## world asks running out, the game's own fail() or close()). The session stops
## with the end's reason and its transport closes, and nothing runs until
## start(). Run once every handler of the connection's `ended` has run
## (end_told), and again at each roster change and poll. True when it ended
## the session.
func _ended_under() -> bool:
	if _session == null or _connection == null or _connection.state != CouchConnection.STATE_ENDED:
		return false
	_shut_down(_connection.end_reason)
	return true


## Ends what runs. `reason` is the one the session's stop carries; the
## connection ends `left`, or keeps the end it has.
func _shut_down(reason: String) -> void:
	_starting = false
	# close() ends a connection still running `left` (an already ended one
	# keeps its end), lifts any pause and lets go of the lobby. Also with no
	# session: between the two of a role change, the player is done all the same.
	var connection := _connection
	var run := _run
	var session := _let_go()
	var telling := _ending
	_ending = true
	# An ended connection goes on reporting its players until the next start.
	if connection != null and connection.state != CouchConnection.STATE_ENDED:
		connection.close()
	if session != null:
		var stops := session._stops
		session.stop(reason)
		if session._stops == stops and not run.get("told", false):
			# The session is telling a stop of its own right now: the game
			# hears that one, with this reason.
			run["tell"] = reason
	_ending = telling
	if not _ending:
		_end_told.emit()


## Lets go of the running session, closes its transport and returns it, not
## stopped yet. null when none runs. The driver is let go of before the game
## hears the stop, so a game that calls start() from its session_stopped
## handler gets a new match.
func _let_go() -> CouchSession:
	if _session == null:
		return null
	var session := _session
	var transport := _transport
	_counts = session.counts()
	for sig in ["state_changed", "players_changed"]:
		if _lobby.has_signal(sig) and _lobby.is_connected(sig, _reevaluate):
			_lobby.disconnect(sig, _reevaluate)
	_session = null
	_transport = null
	_lobby = null
	_waiting_ready = false
	_reroute_pending = false
	_run = {}
	session.close()
	transport.close()
	return session


## The lobby gives this player another role than the one the running transport
## was made for. The role is read as the session reads its own: a host whose
## role the lobby gave to nobody goes on as the host it was.
func _role_moved() -> bool:
	return _session != null and _role_kept and CouchSession.is_host_now(_lobby, _as_host) != _as_host


## A transport never changes role: end it and its session, and pick again. The
## connection follows the stop (role-changed) and the new session's start.
func _repick() -> void:
	var lobby := _lobby
	_generation += 1
	var generation := _generation
	_ending = true
	_let_go().stop("role-changed")
	_ending = false
	# A handler that stopped, or started for itself, has the last word.
	if generation == _generation:
		_pick(lobby, true)
	_end_told.emit()


## True while a handshaken session is running for this peer.
func is_active() -> bool:
	return _session != null and _session.active


func is_host() -> bool:
	return is_active() and _session.is_host


## Host: send state to every guest. Call after each accepted change. With a
## snapshot_provider this may be a part or a change: a guest gets it only once
## it has the world. Without one, each must be the whole world: it is what makes
## a guest live.
func send_snapshot(body: Dictionary) -> bool:
	return _session != null and _session.broadcast_snapshot(
		{FRAME: FRAME_UPDATE if snapshot_provider.is_valid() else FRAME_WORLD, "body": body})


## Guest: ask the host to change shared state. Authority stays with the host.
func send_intent(body: Dictionary) -> bool:
	return _session != null and _session.send_intent(body)


func send_input(body: Dictionary) -> bool:
	return _session != null and _session.send_input(body)


## Guest: set something with a key where the latest value wins. Kept until the
## host confirms it, through drops of any length (CouchSession.send_state).
func send_state(key: String, value: Variant) -> bool:
	return _session != null and _session.send_state(key, value)


## Guest: forget an unconfirmed state move (another member set that key).
func cancel_state(key: String) -> bool:
	return _session != null and _session.cancel_state(key)


## Guest: forget every unconfirmed state move (the game reset the board).
func cancel_all_state() -> void:
	if _session != null:
		_session.cancel_all_state()


## Guest: a copy of the unconfirmed state moves, key -> value.
func unconfirmed_state() -> Dictionary:
	return {} if _session == null else _session.unconfirmed_state()


## Drives the transport, the held first evaluate, re-routes, the session and
## the connection, in that order.
func poll(now_ms: int) -> void:
	_now_ms = now_ms
	_polled = true
	_ended_under()
	if _role_moved():
		_repick()
	if _session == null:
		# While a role change picks again, its connection still runs its timers.
		if _connection != null and _connection.state != CouchConnection.STATE_ENDED:
			_connection.poll(now_ms)
		return
	_transport.poll(now_ms)
	if _session == null:
		return
	if _reroute_pending:
		_reroute_pending = false
		# A queued guest that left the roster since is no longer pending:
		# with nothing to move, the epoch runs on.
		if not _transport.pending_reroutes().is_empty():
			_apply_reroutes()
	if _waiting_ready:
		if _transport_ready() or now_ms >= _ready_deadline_ms:
			_waiting_ready = false
			_session.evaluate(now_ms)
	_ask_for_world()
	if _session == null:
		return
	_session.poll(now_ms)
	if _connection != null:
		_connection.poll(now_ms)
	_ended_under()


func _init() -> void:
	# The network keeps running while the game is paused, so a pause_on_drop
	# pause can end: the driver has to see the player come back.
	process_mode = Node.PROCESS_MODE_ALWAYS


func _process(_delta: float) -> void:
	poll(Time.get_ticks_msec())


func _exit_tree() -> void:
	stop()


# --- internals -------------------------------------------------------------------

func _bind(lobby: Object, picked_transport: Object, kind: String, again: bool) -> void:
	_lobby = lobby
	_transport = picked_transport
	_kind = kind
	# The lobby wire keeps no role. An injected transport can't be picked again.
	_role_kept = kind != "injected" and _transport.has_method("made_for")
	_as_host = bool(lobby.is_host())
	var run := {"syncing": false, "asks": 0, "ask_at_ms": 0, "quiet": false, "early_epoch": 0, "early": null}
	_run = run
	var session_policy := policy if policy != null else CouchSessionPolicy.default_policy()
	if drop_in:
		if session_policy.max_input_players <= 1:
			push_warning("CouchLobbySession: drop_in needs policy.max_input_players > 1; a host left alone will still stop")
		session_policy.drop_in = true
	# The session reads its policy once, here; the game's object is left as it was.
	var game_is_world := session_policy.is_world
	session_policy.is_world = _is_world
	_session = CouchSession.new(lobby, _transport, session_policy)
	session_policy.is_world = game_is_world
	# A guest's counters go on across its sessions in the room: a host that
	# took messages from an earlier one drops a new one's that start over.
	_session.carry_counts(_counts)
	_session.hello_received.connect(_on_hello)
	_session.session_started.connect(_on_session_started.bind(run))
	_session.session_stopped.connect(_on_session_stopped.bind(run))
	_session.snapshot_received.connect(_on_snapshot.bind(run))
	_session.intent_received.connect(func(body, sender): intent_received.emit(body, sender))
	_session.input_received.connect(func(body, sender): input_received.emit(body, sender))
	_session.rejected.connect(func(reason, sender): rejected.emit(reason, sender))
	_session.transport_gap.connect(func(peer, reason): transport_gap.emit(peer, reason))
	_session.player_joined.connect(func(peer, slot):
		player_joined.emit(peer, slot)
		_update_pause())
	_session.player_left.connect(func(peer, slot):
		player_left.emit(peer, slot)
		_update_pause())
	_session.local_slot_changed.connect(func(old_slot, new_slot): local_slot_changed.emit(old_slot, new_slot))
	_session.held_intents_dropped.connect(func(count, reason): held_intents_dropped.emit(count, reason))
	_session.state_received.connect(func(key, value, sender): state_received.emit(key, value, sender))
	_session.state_confirmed.connect(func(key): state_confirmed.emit(key))
	_session.state_replayed.connect(func(key, value): state_replayed.emit(key, value))
	_session.state_moves_dropped.connect(func(count, reason): state_moves_dropped.emit(count, reason))
	if _transport.has_signal("reroute_pending"):
		_transport.reroute_pending.connect(func(_peer: String) -> void: _reroute_pending = true)
	if _transport.has_signal("route_refused"):
		_transport.route_refused.connect(func(reason: String) -> void: transport_refused.emit(reason))
	if again:
		_session.mark_connection_bound()
	else:
		_bind_connection(lobby)
	# After the connection's bind: it reads each roster before the session is
	# evaluated, so a host role that moved ends the connection host-left before
	# the session could stop role-changed and start as the new host.
	for sig in ["state_changed", "players_changed"]:
		if lobby.has_signal(sig):
			lobby.connect(sig, _reevaluate)
	_waiting_ready = true
	_ready_deadline_ms = _clock() + ready_timeout_ms
	if _transport_ready():
		_waiting_ready = false
		_session.evaluate(_clock())


func _bind_connection(lobby: Object) -> void:
	if _connection != null:
		# Let go silently: after a start() from a role change's stop it may
		# still run. Not free(): the start() may come from its own signal.
		_connection._release()
		remove_child(_connection)
		_connection.queue_free()
	_connection = CouchConnection.new()
	_connection.require_datagram = require_datagram   # warn if a star link lands on TCP
	add_child(_connection)
	_connection.poll(_clock())   # its clock reads now before the first roster lands
	_connection.told_by_driver = true
	# bind() marks the session bound: the standard driver never warns.
	_connection.bind(self, lobby)
	_connection.state_changed.connect(func(_s, _r): _update_pause())
	# The session stops once the game has heard the whole end (rule 3.9).
	_connection.ending.connect(func(r):
		if _session != null:
			_session.halt(r))
	_connection.end_told.connect(func(_r): _ended_under())
	_connection.player_state_changed.connect(func(_u, _s): _update_pause())


func _transport_ready() -> bool:
	return not _transport.has_method("is_ready") or bool(_transport.is_ready())


func _apply_reroutes() -> void:
	# A route never changes under a live epoch: end it, move, start a new one.
	_session.stop("reroute")
	_transport.apply_pending_reroutes()
	if not _waiting_ready:
		_session.evaluate(_now_ms)


func _reevaluate(_value: Variant = null) -> void:
	# First: the connection read this roster before, and may have ended on it
	# (the host left, or the host role moved).
	if _ended_under():
		return
	if _role_moved():
		# Before the session reads the new role: it would start on a transport
		# made for the old one.
		_repick()
		return
	if _session != null and not _waiting_ready:
		_session.evaluate(_clock())


func _clock() -> int:
	return _now_ms if _polled else Time.get_ticks_msec()


func _on_hello(sender: String) -> void:
	hello_received.emit(sender)
	_send_world(sender)


func _on_session_started(epoch: int, is_host_role: bool, local_slot: int, peer_id: String, peer_name: String, run: Dictionary) -> void:
	# Taken off before any handler runs: one may end this session or start the next.
	var world: Variant = run["early"] if int(run["early_epoch"]) == epoch else null
	run["early"] = null
	run["syncing"] = not is_host_role
	run["asks"] = 0
	run["ask_at_ms"] = _clock() + BASELINE_ASK_FIRST_MS   # one may be on its way
	run["quiet"] = false
	if not is_same(_run, run):
		return   # let go: it starts nothing here
	_connection._on_session_started(epoch, is_host_role, local_slot, peer_id, peer_name)
	if not _is_current(run, epoch):
		return   # a handler of the connection's state ended it
	session_started.emit(epoch, is_host_role, local_slot, peer_id, peer_name)
	if not _is_current(run, epoch):
		return   # a handler ended this session
	# A guest that started first may stop retrying after the initial hello, so
	# the host also sends the world when its own session starts.
	if is_host_role:
		_send_world("")
	elif world != null:
		_take_snapshot(FRAME_WORLD, world, run)
		if is_same(_run, run) and _session != null:
			_session.world_delivered()


func _on_session_stopped(reason: String, run: Dictionary) -> void:
	run["early"] = null
	run["syncing"] = false
	var ran := is_same(_run, run)   # false while the driver lets go of it
	_connection._on_session_stopped(reason)
	if ran and not is_same(_run, run):
		# A handler of the connection's state let go of it. The game was told
		# so, unless the connection's end did that from inside this stop.
		if run.has("tell"):
			session_stopped.emit(run["tell"])
		return
	run["told"] = true
	session_stopped.emit(reason)


## The session of `run` still runs, under the epoch it started with.
func _is_current(run: Dictionary, epoch: int) -> bool:
	return is_same(_run, run) and _session != null and _session.active and _session.epoch == epoch


## Guest: a snapshot from the host, still in the driver's frame.
func _on_snapshot(wire: Dictionary, run: Dictionary) -> void:
	if not is_same(_run, run):
		return
	var kind := _frame_kind(wire)
	var body: Dictionary = wire["body"] if _is_framed(wire) else wire
	if _session.active:
		_take_snapshot(kind, body, run)
	elif kind == FRAME_WORLD:
		# Of an epoch the session has adopted but not started: its hello is
		# still on the way, and the world waits for it.
		run["early_epoch"] = _session.epoch
		run["early"] = body
	elif kind == FRAME_UPDATE and int(run["early_epoch"]) == _session.epoch:
		# A change does not wait, so the world it follows would reach the game
		# without it. That world is no use: the guest asks once it has started.
		run["early"] = null


func _take_snapshot(kind: String, body: Dictionary, run: Dictionary) -> void:
	if _connection.state == CouchConnection.STATE_ENDED:
		return   # the match is over; its session stops once the end is told
	if kind == FRAME_NONE:
		# The host has no snapshot_provider: its game sends the world, if there
		# is one. Nothing to ask for.
		run["quiet"] = true
		return
	if kind == FRAME_WORLD:
		run["syncing"] = false
	elif run["syncing"]:
		return   # a change to a world this session does not have
	_connection._on_snapshot(body)
	if not is_same(_run, run) or not _session.active:
		return   # a handler of `live` ended it: the world was its
	snapshot_received.emit(body)


## Guest with no world for its session: ask, or give up after the last wait. A
## host that can't answer (with one input slot it takes no hello from a
## spectator) ends the same way.
func _ask_for_world() -> void:
	if _session == null or not _run["syncing"] or _run["quiet"] or _now_ms < int(_run["ask_at_ms"]):
		return
	if int(_run["asks"]) < BASELINE_ASK_LIMIT:
		_run["asks"] += 1
		_run["ask_at_ms"] = _now_ms + (BASELINE_ASK_FIRST_MS << int(_run["asks"]))
		_session.hello_again()
		return
	push_warning("CouchLobbySession: the host's world did not arrive in %d asks; the connection is lost" % BASELINE_ASK_LIMIT)
	_connection.fail()


static func _is_framed(wire: Dictionary) -> bool:
	return wire.get(FRAME) is String and wire[FRAME] in [FRAME_WORLD, FRAME_UPDATE] and wire.get("body") is Dictionary


## A body with no frame was sent past the driver (CouchSession.broadcast_snapshot):
## it is delivered as it is, and is no world.
static func _frame_kind(wire: Dictionary) -> String:
	if wire.get(FRAME) is String and wire[FRAME] == FRAME_NONE:
		return FRAME_NONE
	return wire[FRAME] if _is_framed(wire) else FRAME_UPDATE


static func _is_world(wire: Dictionary) -> bool:
	return _frame_kind(wire) == FRAME_WORLD


## Host: the whole world, to one guest (the one that said hello) or, with "",
## to every guest.
func _send_world(to: String) -> void:
	if _session == null:
		return
	var frame := {FRAME: FRAME_NONE}
	if snapshot_provider.is_valid():
		var body: Variant = snapshot_provider.call()
		if not body is Dictionary:
			push_error("CouchLobbySession: snapshot_provider must return a Dictionary")
			return
		frame = {FRAME: FRAME_WORLD, "body": body}
	elif not _warned_no_provider:
		_warned_no_provider = true
		push_warning("CouchLobbySession: host has no snapshot_provider; guests get the world only when the game sends it")
	if _session == null:
		return   # the provider stopped the session
	if to.is_empty():
		_session.broadcast_snapshot(frame)
	else:
		_session.send_snapshot_to(to, frame)


func _update_pause() -> void:
	var why := ""
	if pause_on_drop and _session != null and _connection != null:
		match _connection.state:
			CouchConnection.STATE_RECONNECTING:
				why = PAUSE_RECONNECTING
			CouchConnection.STATE_LIVE, CouchConnection.STATE_SYNCING:
				var slots: Dictionary = _session.slots
				for user_id in slots:
					if int(slots[user_id]) >= CouchSession.SLOT_HOST and _connection.get_player_state(user_id) == CouchConnection.PLAYER_AWAY:
						why = PAUSE_PLAYER_AWAY
						break
	_set_pause(why)


func _set_pause(why: String) -> void:
	var now_paused := not why.is_empty()
	if now_paused == _paused and why == _pause_reason:
		return
	_paused = now_paused
	_pause_reason = why
	pause_changed.emit(_paused, _pause_reason)


func _sdk() -> Node:
	var tree := Engine.get_main_loop() as SceneTree
	return tree.root.get_node_or_null("CouchGames") if tree != null else null
