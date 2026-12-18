## Host-authoritative session layer on top of CouchTransport: owns epoch
## minting/adoption, per-(sender, kind) sequence tracking (via
## CouchEnvelope.ReceiveTracker), the authorized-guest pin, the ready barrier,
## and the hello handshake. Nothing here may reference anything outside
## netcode/ -- `roster` is a duck-typed stand-in for CouchLobby (real one or a
## fixture double), checked structurally in _init and read only through
## `.get(field)` / documented methods, never cast to CouchLobby.
##
## Epoch: the HOST is the sole minter (unix milliseconds, monotone within the
## process -- see _mint_epoch). A guest adopts any epoch different from the one
## it tracks (`!=`, never `>`: a `>` rule would leave a guest permanently
## rejecting an epoch after the host's clock stepped backwards, which is the
## wedge this layer exists to kill). The host rejects any envelope whose epoch
## isn't the session epoch; a `hello` may additionally carry UNKNOWN_EPOCH,
## because a guest's first-contact hello cannot know the epoch yet. Nothing
## else is exempt -- in particular a hello stamped with some OTHER epoch is
## rejected before the hello-epoch substitution below can launder it.
##
## The host pre-seeds the pinned peer's ReceiveTracker to the session epoch at
## MINT time, not on its first hello. Without that, a host that stops and
## restarts (D8) while the guest stays `active` clears every tracker, mints a
## new epoch, and then rejects that guest's messages PERMANENTLY -- the guest
## adopted the new epoch from the host's broadcast hello but, being already
## active, never sends another hello, so nothing bootstraps the tracker again.
## That is defect 1's exact shape through a third door. Pre-seeding also makes
## UNKNOWN_EPOCH a hello-only concession: with a default tracker, a bare
## intent/input carrying epoch 0 coincidentally matched it and was accepted.
##
## Ready barrier: the host is active the instant it mints an epoch and picks its
## authorized guest -- it needs no reply to be authoritative. A guest is NOT
## `active` until the host's `hello` arrives; poll() re-sends the guest hello on
## a fixed timer until then. This is an observable behaviour change from the
## pre-session code: the guest shows nothing for up to one RTT at match start.
##
## Guest-side restart: a guest that is ALREADY active and then adopts a new
## epoch has by definition been handed a session it never joined -- the host is
## the sole minter, so a different epoch means the host stopped and restarted
## (D8). It therefore STOPS first, `session_stopped("host-restarted")` via
## _restart_as_guest, at the point of adoption and ahead of the dispatch that
## applies the envelope, and starts fresh when the host's hello lands. This is
## what makes a PROMOTION visible: a spectator the restarted host pinned as
## player 2 keeps the same identity, so nothing in evaluate() fires, and the
## hello alone used to update _local_slot while emitting NOTHING -- every
## consumer that mirrors the session through session_started/session_stopped
## kept slot -1 and dropped the player's input forever. It also self-heals the
## snapshot-first ordering: going inactive re-arms poll()'s hello retry, which
## is gated on `not _active`, so a guest that learned the new epoch from a
## snapshot asks for the new slots map instead of holding a dead session's slot.
## The guard is `_active` and nothing else: an inactive guest has no session to
## stop, which is exactly what keeps normal bootstrap (UNKNOWN_EPOCH -> the real
## epoch on the first hello) a single session_started and not a stop/start
## cycle. The observable cost, accepted: the guest is briefly inactive
## mid-match, so a role indicator blanks for about one RTT.
##
## Authorized guest (max_input_players == 1, the default): picked once, when the
## host's session starts (lowest controller_slot, ties broken by ascending
## user_id -- the pre-session pick, preserved verbatim). It is pinned for the
## life of the session: a roster change never repicks it. If the pinned guest
## leaves, the session STOPS (`stop("authorized-peer-left")`); the very next
## `evaluate()` may start a FRESH session with a NEW epoch and, if the pinned
## guest is gone, a newly picked one. That restart is announced through
## `session_stopped` + `session_started`, never a silent takeover. The addon must
## not assume the platform bounces a departing player anywhere -- stop+restart is
## correct either way. Every other guest is a spectator (slot -1) whose hello is
## rejected as `unauthorized-sender`.
##
## Input slots (max_input_players > 1): the host's `_slots` map is the authority
## for who may send, and the pin is gone. At mint the first N guests in the same
## order (controller_slot, then user_id) get slots 1..N and the rest of the
## roster is -1; `authorized_peer_id` / session_started's peer are the slot-1
## guest AT SESSION START only and are never updated. On every evaluate() while
## engaged, `_reconcile_slots` follows the roster WITHOUT stopping or re-minting:
## a departing guest frees its slot (`player_left`, and its tracker is dropped
## so a rejoiner restarting at seq 1 is not rejected as a duplicate); freed
## slots go to waiting spectators and newcomers by that one ordering, lowest
## slot first (`player_joined`); the host re-broadcasts its hello whenever the
## map changed, and a guest whose slot changed mid-session reports it through
## `local_slot_changed`. A roster below two players still stops the session
## ("roster-too-small"), with no `player_left`, unless CouchSessionPolicy.drop_in
## is on: then a host left alone frees the leavers' slots and stays up under the
## same epoch, waiting for the next arrival. N is fixed per session object and
## a guest never needs to know it: it only reads its own slot from the hello.
##
## Only a guest holds a slot. A player the roster keeps but no longer lists
## among its guests (the platform gave it no role) loses its slot like one who
## left: the pinned guest's session stops "authorized-peer-left"; with more
## slots it becomes a spectator. Both ends read that off their own roster, so
## the guest needs no word from a host that has stopped. Once its roster lists
## it as a guest again, it says hello until the host's next hello gives a slot.
##
## The host stays the host while the roster names no other (is_host_now): a
## role taken back and given to nobody has not changed hands. Its guests stop
## host-left, since no host is named, and say hello again once one is. A guest
## that follows the same host again keeps its counters, and a host that saw no
## host named takes each guest's next hello as a fresh handshake.
##
## The world. Every snapshot is the host's whole world unless
## CouchSessionPolicy.is_world says which are. Held intents and state moves
## wait for a world; any other snapshot is only delivered.
##
## Reserved kinds (`resync-request` / `resync-response`) are accepted
## vocabulary, not implemented in Phase 0: a message of one of those kinds is
## silently ignored (at most one push_warning for the whole session), never
## rejected and never counted as a sequence gap, so a mixed-build match during
## a deploy degrades quietly instead of log-flooding an older client.
##
## `poll(now_ms)` drives all timed behaviour (the guest hello retry). There is
## no `_process` here -- the session is a RefCounted, not a Node -- so a fixture
## can drive time explicitly instead of sleeping in real time.
##
## Every `send_*` return means "accepted for send", never "delivered". There is
## no acknowledgement anywhere in this layer; see netcode/transport.gd.
##
## Held intents (guest side, step 5b of docs/plans/standard-connection-design.md).
## The room holds lobby events through a drop; the star does not, so an intent
## sent while a guest's link is down used to be lost, and so did one sent while
## the session waited for the snapshot after a link reset. A guest holding an
## input slot now holds those intents (CouchSessionPolicy.intent_hold_limit,
## in order) and sends them right after the next snapshot it accepts. Not
## earlier: the host drops a reset guest's intents until its resync hello
## (handshake-required), and the snapshot that answers that hello is the first
## proof the host will take them. Only for a short blip: an intent held longer
## than CouchSessionPolicy.intent_hold_ms (3 s by default, 0 = off) is dropped
## as "expired", since an action from a long outage would land in a world that
## has moved on. A held intent counts as accepted for send, so
## send_intent returns true; a full hold returns false. While anything is held
## a new intent queues behind it, so nothing is reordered. A transport refusal
## costs no sequence number, so the replay opens no gap at the host. The hold
## is dropped, and `held_intents_dropped` says so, when it expires, when the session stops, when
## the host's epoch changes (the intents were for a world the host no longer
## has) and when the guest comes back without a slot. Inputs are never held:
## the next input supersedes them. Not covered: an intent the transport took
## (put_packet before the engine noticed the dead link) and lost, and one sent
## in the round trip between the host noticing a reset and the guest hearing it.
class_name CouchSession
extends RefCounted

const REQUIRED_ROSTER_METHODS := ["get_players", "get_me", "get_host", "get_guests", "is_host"]

signal session_started(epoch: int, is_host: bool, local_slot: int, peer_id: String, peer_name: String)
signal session_stopped(reason: String)
signal hello_received(sender_id: String)            # host side: the guest wants full state
signal intent_received(body: Dictionary, sender_id: String)
signal input_received(body: Dictionary, sender_id: String)
signal snapshot_received(body: Dictionary)
signal sequence_gap(kind: String, sender_id: String, missing: int)
signal transport_gap(peer_id: String, reason: String)
signal rejected(reason: String, sender_id: String)  # observability for malformed/unauthorised
signal player_joined(peer_id: String, slot: int)    # host side, multi-player mode: a guest took an input slot
signal player_left(peer_id: String, slot: int)      # host side, multi-player mode: a slotted guest left
signal local_slot_changed(old_slot: int, new_slot: int)  # guest side: host moved my slot mid-session
signal held_intents_dropped(count: int, reason: String)  # guest side: held intents that will never be sent
signal state_received(key: String, value: Variant, sender_id: String)  # host side: a guest's state move, in the order sent
signal state_confirmed(key: String)                      # guest side: the host has this state move
signal state_replayed(key: String, value: Variant)       # guest side: unconfirmed after a new world, being sent again
signal state_moves_dropped(count: int, reason: String)   # guest side: unconfirmed state moves that will never be sent

const SLOT_HOST := 0
const SLOT_GUEST := 1   # the first guest slot; multi mode uses 1..max_input_players
const SLOT_SPECTATOR := -1
const HELLO_RETRY_MS := 500
const HELLO_STATE_REQUEST_MIN_INTERVAL_MS := 250
## Guest stop reasons for a link that was reset under a running session. The
## session starts again by itself once the host answers its hello.
const STOP_STEAM_LINK_GAP := "steam-link-gap"   # the guest's own Steam provider gap
const STOP_LINK_RESET := "link-reset"           # the host asked for a fresh hello
## Transport gap reasons meaning the link was rebuilt or replaced, so messages
## may have been lost: the host resyncs that guest. Steam's "steam:*" gaps are
## treated the same way. Everything else is diagnostic.
## State moves to an envelope. A replay of more is split, in order.
const STATE_BATCH := 64
## And bytes of moves to an envelope (var_to_bytes of each [key, value]), so a
## replay of large values stays far under both frame caps in envelope.gd.
const STATE_BATCH_BYTES := 65536
## The largest single move send_state keeps, measured the same way.
const STATE_MOVE_MAX_BYTES := 32768
## How long state moves wait for the world after a (re)start before going
## anyway. The star sends snapshots unreliably, and a game whose host only
## answers a hello with one world would otherwise never send a move again
## after that world was lost.
const STATE_WORLD_WAIT_MS := 2000
## The most moves a host accepts in one state envelope, or move numbers a
## guest accepts in one confirmation.
const STATE_RECEIVE_MAX := 256
## Session stops that keep a guest's unconfirmed state moves: the host may only
## be away (the web leaves an away host out of the roster), or the lobby is
## coming back. Every other stop() drops them.
const STATE_KEPT_STOPS := ["host-left", "roster-too-small", "lobby-unavailable"]
const LINK_RESET_GAPS := ["peer-reconnected", "peer-rejoined", "link-rebuild"]

var active: bool:
	get:
		return _active

var epoch: int:
	get:
		return _epoch

var is_host: bool:
	get:
		return _is_host

var local_slot: int:
	get:
		return _local_slot

var authorized_peer_id: String:
	get:
		return _authorized_peer_id

var max_input_players: int:   # guests that may hold an input slot; fixed at construction
	get:
		return _max_input_players

var slots: Dictionary:   # copy of the host-assigned user_id -> slot map
	get:
		return _slots.duplicate()

var host_id: String:
	get:
		return _host_id

var peer_name: String:
	get:
		return _peer_name

var gap_count: int:  # for the milestone report
	get:
		return _gap_count

var rejected_count: int:  # for the milestone report
	get:
		return _rejected_count

## Guest side: intents waiting for the link or the resync snapshot.
var held_intent_count: int:
	get:
		return _held_intents.size()

## True once a CouchConnection (or a standard driver) reports this session's
## connection. A session started without one warns once per run, in a game
## (the CouchGames autoload is present), never in a headless fixture.
## Guest: how many state moves are not confirmed yet.
var unconfirmed_state_count: int:
	get:
		return _state_moves.size()

var connection_bound: bool:
	get:
		return _connection_bound

var _roster: Object
var _left_game := CouchLeftGame.new()   # guests who left the game, read as gone from the roster
var _transport: Object

## Guest: no gameplay sends until a fresh snapshot after a link reset.
var _baseline_pending := false
## Host: guests whose link was reset and who must hello again before their
## intent/input is accepted (see _on_transport_gap).
var _peer_handshakes: Dictionary = {}
## Counts every stop and guest restart, which tell handlers session_stopped.
## Code that goes on after one compares it (_still): a handler may have stopped
## the session, or let it go, meanwhile.
var _stops := 0
var _closed := false
## Guest: its counters when it stopped host-left, and the host they were for.
## A roster may name no host for a moment while that host goes on hosting
## with its count of this guest: following it again, the guest counts on.
var _kept_count: Dictionary = {}
## Host: the roster named no host at the last evaluate (_note_hostless).
var _hostless := false
## A reason halt() stopped the session for, not told yet.
var _halted := ""
var _engaged: bool = false   # true from the moment a role is committed until stop()
var _active: bool = false
var _epoch: int = CouchEnvelope.UNKNOWN_EPOCH
var _is_host: bool = false
var _max_input_players: int = 1
var _local_slot: int = SLOT_SPECTATOR
var _authorized_peer_id: String = ""
var _host_id: String = ""
var _peer_name: String = ""
var _gap_count: int = 0
var _rejected_count: int = 0

var _last_minted_epoch: int = 0
var _out_seq: Dictionary = {}                      # kind -> int, my own outgoing counters
var _trackers: Dictionary = {}                      # sender_id -> CouchEnvelope.ReceiveTracker
var _slots: Dictionary = {}                         # user_id -> int, host-assigned

var _now_ms: int = 0                                # cached from the last evaluate()/poll()
var _next_hello_retry_ms: int = 0
var _last_hello_state_request_ms: Dictionary = {}   # sender_id -> int, host-side rate limit
var _warned_reserved_kind: bool = false             # at most one push_warning per session
var _connection_bound: bool = false
var _intent_hold_limit: int = 256
var _intent_hold_ms: int = 3000
var _held_intents: Array = []                       # guest: [{body, at_ms}], oldest first
## Guest: this session had a slot when its link was reset, so intents sent
## before the session is live again are held rather than refused.
var _hold_ok: bool = false
## Guest: its own roster took its slot (it listed it as no guest), and the host
## has not said since which slot it holds.
var _slot_lost: bool = false
var _is_world: Callable                             # CouchSessionPolicy.is_world; invalid = every snapshot
var _state_hold_limit: int = 4096
## Guest: key -> {value, n}, in the order last set. `n` is the move number of
## the envelope that last carried the value, 0 while it has not been sent.
var _state_moves: Dictionary = {}
## The guest's move number. It is also the envelope's seq, and unlike _out_seq
## it is never reset: a confirmation names it, so it must not repeat while
## this object lives.
var _state_seq: int = 0
var _state_unsent: bool = false        # some entry has n == 0
var _state_armed: bool = false         # a guest that has held an input slot since the last drop
var _state_resend_due: bool = false    # the session (re)started: wait for the world, then send all again
var _state_host_id: String = ""        # whose game the kept moves are for
var _state_due_at_ms: int = 0          # when _state_resend_due was last set
var _drop_in: bool = false                          # CouchSessionPolicy.drop_in, multi mode only
static var _warned_hand_wired: bool = false         # once per run, across sessions


func _init(roster: Object, transport: Object, policy: CouchSessionPolicy = null) -> void:
	_roster = roster
	_transport = transport
	if policy == null:
		policy = CouchSessionPolicy.default_policy()
	_max_input_players = maxi(1, policy.max_input_players)
	_intent_hold_limit = maxi(0, policy.intent_hold_limit)
	_intent_hold_ms = maxi(0, policy.intent_hold_ms)
	_state_hold_limit = maxi(0, policy.state_hold_limit)
	_is_world = policy.is_world
	_drop_in = policy.drop_in and _max_input_players > 1
	if not _implements_roster(roster):
		push_error("CouchSession: roster does not satisfy the required duck contract")
		return
	if not CouchTransport.assert_implements(transport, "session transport"):
		return
	_transport.envelope_received.connect(_on_envelope_received)
	_transport.transport_gap.connect(_on_transport_gap)


## Called by CouchConnection.bind() and the standard drivers.
func mark_connection_bound() -> void:
	_connection_bound = true


func _warn_if_hand_wired() -> void:
	if _connection_bound or _warned_hand_wired:
		return
	var tree := Engine.get_main_loop() as SceneTree
	if tree == null or tree.root.get_node_or_null("CouchGames") == null:
		return
	_warned_hand_wired = true
	push_warning("CouchSession: started without a CouchConnection, so drops, away players and reconnects are not reported the standard way. Bind one: see docs/connections.md")


static func _implements_roster(candidate: Object) -> bool:
	if candidate == null:
		return false
	for method_name in REQUIRED_ROSTER_METHODS:
		if not candidate.has_method(method_name):
			return false
	return true


## Whether `roster` makes this player the host. `hosting`: it is the host of
## what runs now, and stays it while the roster names no host.
## CouchLobbySession reads the role this way too, for the transport it bound.
static func is_host_now(roster: Object, hosting: bool) -> bool:
	return bool(roster.is_host()) or (hosting and _field_string(roster.get_host(), "user_id").is_empty())


## Call on roster change and once at boot.
func evaluate(now_ms: int) -> void:
	_now_ms = now_ms
	if _closed:
		return

	if _roster == null or not bool(_roster.get("is_available")):
		stop("lobby-unavailable")
		return

	var players: Array = _in_game(_roster.get_players())
	if players.size() < 2:
		# The specific reason beats the generic one when it applies. A
		# two-player roster losing the pinned guest is BOTH "too small" and
		# "the authorized peer left", and the second is the actionable fact a
		# game shows the player -- session_stopped(reason) is the only channel
		# that carries it. Claimed ONLY when this session is an engaged host,
		# a pin exists, the roster still contains that host, and the pin is
		# genuinely absent; so a lobby teardown (a roster that has lost the
		# local player too) still reports the generic reason and this can
		# never name the wrong cause. The guard lives here rather than in a
		# reorder of the role dispatch below: moving the size check after the
		# dispatch would leave a roster of [guest-only] failing to stop at all.
		# Legacy-only: with max_input_players > 1 no single peer is "the" pin,
		# so a roster that shrinks below two stops as "roster-too-small".
		# The guest-side mirror: an engaged guest still in the roster whose host
		# is gone was left by its host, in either mode.
		var my_id := _field_string(_roster.get_me(), "user_id")
		if _drop_in and _engaged and _is_host and _has_player(players, _host_id):
			# Drop-in host left alone: free the leavers' slots and wait, under
			# the same epoch, for the next arrival (CouchSessionPolicy.drop_in).
			_reconcile_slots(players)
			return
		if (
			_engaged
			and not _is_host
			and not _host_id.is_empty()
			and not _has_player(players, _host_id)
			and _has_player(players, my_id)
		):
			stop("host-left")
		elif (
			_max_input_players == 1
			and _engaged
			and _is_host
			and not _authorized_peer_id.is_empty()
			and _has_player(players, _host_id)
			and not _has_player(players, _authorized_peer_id)
		):
			stop("authorized-peer-left")
		else:
			stop("roster-too-small")
		return

	var i_am_host := is_host_now(_roster, _engaged and _is_host)

	if _engaged and i_am_host != _is_host:
		var mark := _stops
		stop("role-changed")
		if not _still(mark + 1):
			return   # a handler has the last word

	_note_hostless()
	if i_am_host:
		# A guest whose host went away keeps its state moves through that stop.
		# If it is the host now, they were for a game that is over.
		if _state_armed or not _state_moves.is_empty():
			_drop_state_moves("role-changed")
		_evaluate_as_host(players)
	else:
		_evaluate_as_guest(now_ms, players)


## Host: the roster names no host while this one goes on hosting
## (is_host_now). Its guests read the same roster, stop host-left, and say hello
## again once a host is named. So each is owed a fresh handshake, as after a
## link reset: its next hello starts its counters over here, and until then
## the host asks for it.
func _note_hostless() -> void:
	var hostless := _engaged and _is_host and _roster.get_host() == null
	if hostless and not _hostless:
		for id in _slots:
			if id == _host_id:
				continue
			_peer_handshakes[id] = true
			_last_hello_state_request_ms.erase(id)
	_hostless = hostless


## Call every frame; drives the guest hello retry.
func poll(now_ms: int) -> void:
	_now_ms = now_ms
	if _left_game.tick(now_ms) and _roster != null:
		# A guest's settle ran out: it left the game, so slots change as if it
		# had left the roster.
		evaluate(now_ms)
	_expire_held_intents()
	if (
		_state_resend_due and _active and not _is_host and not _baseline_pending
		and now_ms - _state_due_at_ms >= STATE_WORLD_WAIT_MS
	):
		# The world that should have followed the (re)start never came. After a
		# link reset the session itself sends nothing until one does, so this
		# covers a first start and a restarted host.
		_replay_state_moves()
	if _engaged and _is_host and now_ms >= _next_hello_retry_ms and not _peer_handshakes.is_empty():
		_next_hello_retry_ms = now_ms + HELLO_RETRY_MS
		for peer_id in _peer_handshakes.keys():
			_send_host_hello(peer_id, true)
	# A guest waiting for the host's hello says its own again; so does one
	# waiting to hear which slot it holds.
	var waiting := not _active or (_slot_lost and _listed_as_guest())
	if _engaged and not _is_host and waiting and now_ms >= _next_hello_retry_ms:
		_send_guest_hello()
		_next_hello_retry_ms = now_ms + HELLO_RETRY_MS


func stop(reason: String) -> void:
	if not _engaged:
		# Halted earlier and not told yet: the stop is told now, with the
		# halt's reason.
		var halted := _halted
		_halted = ""
		if not halted.is_empty():
			session_stopped.emit(halted)
		return
	halt(reason)
	if _halted.is_empty():
		return   # a handler of what the halt dropped stopped it again, and told it
	_halted = ""
	session_stopped.emit(reason)


## Stops the session as stop() does, but tells session_stopped only at the next
## stop(). The standard driver halts it the moment its connection ends, before
## the game hears `ended`, so nothing the game does from there goes out.
func halt(reason: String) -> void:
	if not _engaged:
		return
	_halted = reason
	var was_guest_of := "" if _is_host else _host_id
	_engaged = false
	_stops += 1
	_hostless = false
	_kept_count = {"host_id": was_guest_of, "out_seq": _out_seq} if not was_guest_of.is_empty() else {}
	_out_seq = {}
	# A provider outage can invalidate the link and then clear membership.
	# Keep its baseline barrier through re-entry so hello alone cannot unblock
	# gameplay. Ordinary departures and voluntary stops clear the barrier.
	_baseline_pending = _baseline_pending and reason == "lobby-unavailable"
	_peer_handshakes.clear()
	_active = false
	_epoch = CouchEnvelope.UNKNOWN_EPOCH
	_is_host = false
	_local_slot = SLOT_SPECTATOR
	_slot_lost = false
	_authorized_peer_id = ""
	_host_id = ""
	_peer_name = ""
	_trackers.clear()
	_slots.clear()
	_next_hello_retry_ms = 0
	_last_hello_state_request_ms.clear()
	_warned_reserved_kind = false
	_drop_held_intents(reason)
	if not (reason in STATE_KEPT_STOPS):
		_drop_state_moves(reason)


## For a driver that lets go of this session: it starts nothing more, also when
## one of its own stops is being told right now. stop() still tells its reason.
func close() -> void:
	_closed = true


## A guest's counters for the host it follows or last followed: {host_id,
## out_seq}, or {} for a host. A driver that starts a new session in the same
## room hands them on (carry_counts), so that host takes what it sends.
func counts() -> Dictionary:
	if _engaged and not _is_host and not _host_id.is_empty():
		return {"host_id": _host_id, "out_seq": _out_seq.duplicate()}
	return _kept_count.duplicate(true)


## Goes on counting from `counts` (another session's counts()) when this
## session next follows that host.
func carry_counts(counts: Dictionary) -> void:
	if not _engaged and not counts.is_empty():
		_kept_count = counts.duplicate(true)


## Nothing stopped or let go of this session since `mark` was read off `_stops`.
func _still(mark: int) -> bool:
	return not _closed and _stops == mark


func send_intent(body: Dictionary) -> bool:
	if _is_host or not _engaged:
		return _send(CouchEnvelope.KIND_INTENT, body, false)
	var live := _active and not _baseline_pending and _local_slot >= SLOT_GUEST
	if live and _held_intents.is_empty():
		if _send_intent_now(body):
			return true
		return _hold_intent(body)
	if live or (_hold_ok and (not _active or _baseline_pending)):
		return _hold_intent(body)
	return _send(CouchEnvelope.KIND_INTENT, body, false)


func send_input(body: Dictionary) -> bool:
	return _send(CouchEnvelope.KIND_INPUT, body, false)


## Guest: set something with a key (a tile, a letter, a cell) where the latest
## value wins. The move is kept until the host confirms it (state_confirmed),
## with no time limit, through a dropped link, a host that restarts and a host
## that is away. It is sent now if the session is live. One the link refuses
## goes out after the next world the guest accepts, and after the world that
## follows a (re)start of the session every unconfirmed move is sent again
## (state_replayed).
##
## Returns true when the move is kept. False: this is the host (a host applies
## its own moves), the guest has no input slot or has not joined a session yet,
## the set is full (CouchSessionPolicy.state_hold_limit), the limit is 0, or
## the move is larger than STATE_MOVE_MAX_BYTES.
##
## A new value for a key replaces the kept one and moves the key to the end of
## the order. The value is copied. Use send_intent for something that happens
## once (fire, buy): sending it twice would not be harmless.
func send_state(key: String, value: Variant) -> bool:
	if _is_host or not _state_armed:
		return false
	var kept: Variant = _copy_value(value)
	var size := var_to_bytes([key, kept]).size()
	if size > STATE_MOVE_MAX_BYTES:
		return false
	if _state_moves.has(key):
		_state_moves.erase(key)
	elif _state_moves.size() >= _state_hold_limit:
		return false
	_state_moves[key] = {"value": kept, "n": 0, "size": size}
	_state_unsent = true
	_flush_state_moves()
	return true


## Guest: forget an unconfirmed state move, because another member's move
## landed on that key or the game took it back. Reports no drop. Returns
## whether the key was held.
func cancel_state(key: String) -> bool:
	return _state_moves.erase(key)


## Guest: forget every unconfirmed state move, because the game reset what
## they were for (a new board). Reports no drop.
func cancel_all_state() -> void:
	_state_moves.clear()
	_state_unsent = false


## Guest: a copy of the unconfirmed state moves, key -> value, in order. For a
## game that redraws them over each world it receives.
func unconfirmed_state() -> Dictionary:
	var out := {}
	for key in _state_moves.keys():
		out[key] = _copy_value(_state_moves[key]["value"])
	return out


## Drop every unconfirmed state move and report it (state_moves_dropped). The
## connection calls this when it ends; a game that tears a match down itself
## may too. Nothing more is kept until the guest joins a session again.
func drop_unconfirmed_state(reason: String) -> void:
	_drop_state_moves(reason)


func broadcast_snapshot(body: Dictionary) -> bool:
	return _send(CouchEnvelope.KIND_SNAPSHOT, body, true)


## Host: a snapshot for one player alone. The others see a hole in the snapshot
## numbering, which is no fault: a missed snapshot never is.
func send_snapshot_to(peer_id: String, body: Dictionary) -> bool:
	if not _active or not _is_host:
		return false
	_out_seq[CouchEnvelope.KIND_SNAPSHOT] = int(_out_seq.get(CouchEnvelope.KIND_SNAPSHOT, 0)) + 1
	return _transport.send_to_peer(peer_id, CouchEnvelope.make(
		CouchEnvelope.KIND_SNAPSHOT, _epoch, _out_seq[CouchEnvelope.KIND_SNAPSHOT], body
	))


## Guest, in a running session: says hello to the host again. The host answers
## a hello it takes at most once per HELLO_STATE_REQUEST_MIN_INTERVAL_MS for
## each guest; under CouchLobbySession the answer includes the whole world.
## True when the transport took the hello; that is not an answer.
func hello_again() -> bool:
	if not _engaged or _is_host or not _active:
		return false
	return _send_guest_hello()


## Guest, in a running session: the game has the host's world, from a driver
## that kept the one that came before this session's hello. What waits for the
## world goes out.
func world_delivered() -> void:
	if not _engaged or _is_host or not _active:
		return
	_baseline_pending = false
	_flush_held_intents()
	_replay_state_moves()


# --- Bootstrap ---------------------------------------------------------------


func _evaluate_as_host(players: Array) -> void:
	if _max_input_players > 1:
		if _engaged:
			_reconcile_slots(players)
			return
	elif _engaged and not _may_hold_slot(_authorized_peer_id, players, _sorted_guests()):
		var mark := _stops
		stop("authorized-peer-left")
		if not _still(mark + 1):
			return   # a handler has the last word

	if _engaged:
		return

	var guest := _pick_authorized_guest()
	if guest == null:
		return

	var host_player: Variant = _roster.get_me()
	var host_id := _field_string(host_player, "user_id")

	_authorized_peer_id = _field_string(guest, "user_id")
	_epoch = _mint_epoch()
	_out_seq.clear()
	_trackers.clear()

	# Pre-seed the pinned peer's ReceiveTracker to the epoch this session just
	# minted, rather than waiting for its first hello to bootstrap it. Two
	# reasons, both measured (see the header). It kills a restart wedge: a host
	# that stops and restarts (D8) clears every tracker and mints a new epoch,
	# but a guest that never stopped is still `active`, adopts the new epoch
	# silently from the host's broadcast hello, and by the ready-barrier rule
	# never sends another hello -- so with a default-UNKNOWN_EPOCH tracker the
	# host rejects that guest FOREVER. And it closes an epoch-check bypass: an
	# untouched tracker sits at UNKNOWN_EPOCH, which a bare intent/input
	# carrying epoch 0 coincidentally MATCHES. Scoped to the pinned peer alone:
	# it is the only sender whose envelopes can reach a tracker on a host (the
	# _authorized_peer_id check in _on_envelope_received runs first), and the
	# tracker records what a sender has sent -- it never grants authority.
	# With max_input_players > 1 the same applies to EVERY slotted guest (each
	# can send input and each would be wedged identically), so all of them are
	# pre-seeded; a spectator is not, it can only hello and that bootstraps.
	var slotted: Array[String] = []
	_slots.clear()
	_slots[host_id] = SLOT_HOST
	if _max_input_players > 1:
		var sorted_guests := _sorted_guests()
		for n in mini(_max_input_players, sorted_guests.size()):
			var gid := _field_string(sorted_guests[n], "user_id")
			_slots[gid] = SLOT_GUEST + n
			slotted.append(gid)
	else:
		_slots[_authorized_peer_id] = SLOT_GUEST
		slotted.append(_authorized_peer_id)
	for slotted_id in slotted:
		var pinned_tracker := CouchEnvelope.ReceiveTracker.new()
		pinned_tracker.reset(_epoch)
		_trackers[slotted_id] = pinned_tracker
	for player in players:
		var uid := _field_string(player, "user_id")
		if not _slots.has(uid):
			_slots[uid] = SLOT_SPECTATOR

	_is_host = true
	_host_id = host_id
	_local_slot = SLOT_HOST
	_peer_name = _field_string(guest, "username")
	_engaged = true

	_send_host_hello("")   # broadcast

	_active = true
	_warn_if_hand_wired()
	session_started.emit(_epoch, true, SLOT_HOST, _authorized_peer_id, _peer_name)

	if _max_input_players > 1:
		var epoch_now := _epoch
		for gid in slotted:
			if not _engaged or _epoch != epoch_now:
				return   # a handler stopped the session
			player_joined.emit(gid, int(_slots[gid]))


## Multi mode only (host, engaged). Brings `_slots` in line with the roster
## without ever stopping the session or changing the epoch; see the "Input
## slots" paragraph in the header for the rules and the reasoning.
func _reconcile_slots(players: Array) -> void:
	var changed := false
	var epoch_then := _epoch   # a handler may stop this session, or start the next

	# 1. Departures, ascending slot order (spectators, at -1, sort first and
	# are silent). A leaver's tracker and hello rate-limit entry go with it: a
	# rejoiner restarts its seqs at 1, so a stale tracker would reject it.
	var departed: Array = []
	for uid in _slots:
		if uid != _host_id and not _has_player(players, uid):
			departed.append(uid)
	departed.sort_custom(func(a, b): return int(_slots[a]) < int(_slots[b]))
	for uid in departed:
		var old_slot := int(_slots[uid])
		_slots.erase(uid)
		_trackers.erase(uid)
		_last_hello_state_request_ms.erase(uid)
		_peer_handshakes.erase(uid)   # no more reconnect hellos to a leaver still in the room
		changed = true
		if old_slot >= SLOT_GUEST:
			player_left.emit(uid, old_slot)
			if not _engaged or _epoch != epoch_then:
				return

	# Still in the room, but no guest any more: it watches, as a guest with no
	# slot does. Its tracker stays, so a replayed frame is still a duplicate.
	var guests := _sorted_guests()
	var demoted: Array = _slots.keys().filter(func(uid):
		return int(_slots[uid]) >= SLOT_GUEST and not _may_hold_slot(uid, players, guests))
	demoted.sort_custom(func(a, b): return int(_slots[a]) < int(_slots[b]))
	for uid in demoted:
		var lost := int(_slots[uid])
		_slots[uid] = SLOT_SPECTATOR
		changed = true
		player_left.emit(uid, lost)
		if not _engaged or _epoch != epoch_then:
			return

	# 2. Fill freed slots from waiting spectators and newcomers, one ordering.
	var held: Dictionary = {}
	for uid in _slots:
		if int(_slots[uid]) >= SLOT_GUEST:
			held[int(_slots[uid])] = true
	var free_slots: Array[int] = []
	for s in range(SLOT_GUEST, SLOT_GUEST + _max_input_players):
		if not held.has(s):
			free_slots.append(s)
	var waiting: Array = []   # newcomers (absent from _slots) and spectators, sorted
	for guest in guests:
		var gid := _field_string(guest, "user_id")
		if not _slots.has(gid) or int(_slots[gid]) == SLOT_SPECTATOR:
			waiting.append(gid)
	for gid in waiting:
		if free_slots.is_empty():
			# 3. No slot left: a newcomer becomes a spectator.
			if not _slots.has(gid):
				_slots[gid] = SLOT_SPECTATOR
				changed = true
			continue
		var slot: int = free_slots.pop_front()
		_slots[gid] = slot
		changed = true
		# A spectator that already helloed keeps its seq history; anything else
		# is pre-seeded for the same reason as at mint.
		var tracker: CouchEnvelope.ReceiveTracker = _trackers.get(gid)
		if tracker == null or tracker.epoch != _epoch:
			var fresh := CouchEnvelope.ReceiveTracker.new()
			fresh.reset(_epoch)
			_trackers[gid] = fresh
		player_joined.emit(gid, slot)
		if not _engaged or _epoch != epoch_then:
			return

	# 4. Everyone, the newcomer included, learns the new map.
	if changed:
		_send_host_hello("")


func _evaluate_as_guest(now_ms: int, _players: Array) -> void:
	var host_player: Variant = _roster.get_host()
	var host_id := _field_string(host_player, "user_id") if host_player != null else ""

	# A roster that names no host has none to follow: the guest stops, and says
	# hello again once one is named. Its host, if it goes on hosting
	# (is_host_now), takes that hello as a fresh handshake (_note_hostless).
	if _engaged and (host_id.is_empty() or host_id != _host_id):
		var mark := _stops
		stop("host-left")
		if not _still(mark + 1):
			return   # a handler has the last word

	if _engaged:
		# This player's roster no longer lists it as a guest: its slot goes,
		# without a word from the host.
		if _active and _local_slot >= SLOT_GUEST and not _listed_as_guest():
			_slot_lost = true
			_take_slot(SLOT_SPECTATOR)
		return

	if host_player == null:
		return

	# Kept state moves were made in another host's game.
	if not _state_host_id.is_empty() and host_id != _state_host_id:
		_drop_state_moves("host-changed")
	_host_id = host_id
	_epoch = CouchEnvelope.UNKNOWN_EPOCH
	# The same host again, after a stop for a roster that named none: both
	# sides keep counting.
	_out_seq = _kept_count["out_seq"] if _kept_count.get("host_id", "") == host_id else {}
	_kept_count = {}
	_trackers.clear()
	_is_host = false
	_local_slot = SLOT_SPECTATOR
	_slot_lost = false
	_active = false
	_engaged = true

	_send_guest_hello()
	_next_hello_retry_ms = now_ms + HELLO_RETRY_MS


## An input slot is a guest's: `user_id` is in the game, and among the roster's
## guests now.
func _may_hold_slot(user_id: String, players: Array, guests: Array) -> bool:
	return _has_player(players, user_id) and _has_player(guests, user_id)


## Guest: its own roster lists this player among the guests.
func _listed_as_guest() -> bool:
	return _has_player(_roster.get_guests(), _field_string(_roster.get_me(), "user_id"))


## Lowest controller_slot, ties broken by ascending user_id -- preserved
## verbatim from the pre-session pick so this is not a behaviour change.
func _pick_authorized_guest() -> Variant:
	var guests := _sorted_guests()
	if guests.is_empty():
		return null
	return guests[0]


## The guest ordering shared by the legacy pick and multi-mode slot assignment.
func _sorted_guests() -> Array:
	var guests: Array = _roster.get_guests().filter(func(g): return not _left_game.has_left(_field_string(g, "user_id")))
	guests.sort_custom(func(a, b):
		var slot_a := _field_int(a, "controller_slot", -1)
		var slot_b := _field_int(b, "controller_slot", -1)
		if slot_a == slot_b:
			return _field_string(a, "user_id") < _field_string(b, "user_id")
		return slot_a < slot_b
	)
	return guests


## The roster without the guests who left the game but stayed in the room
## (CouchLeftGame): to the session they have left. Updates who has left first.
## The host is never dropped here: a host leaving the game ends the room on
## the platform, and off it the session's own host checks apply.
func _in_game(players: Array) -> Array:
	var my_id := _field_string(_roster.get_me(), "user_id")
	var host_id := _field_string(_roster.get_host(), "user_id")
	var statuses := {}
	for player in players:
		var user_id := _field_string(player, "user_id")
		if user_id != my_id and user_id != host_id:
			statuses[user_id] = _field_string(player, "status")
	_left_game.observe(statuses, _now_ms)
	return players.filter(func(p): return not _left_game.has_left(_field_string(p, "user_id")))


func _has_player(players: Array, user_id: String) -> bool:
	for player in players:
		if _field_string(player, "user_id") == user_id:
			return true
	return false


## Unix MILLISECONDS. Survives a host reload because it comes from the wall clock,
## not from process state; sub-second resolution means a reload-and-restart inside
## the same second still mints a different value. ~1.75e12 today, four orders of
## magnitude under MAX_SAFE_INT, so it survives the JSON/JS double round trip
## exactly. The maxi() guard keeps it strictly increasing WITHIN a process so a
## clock step backwards cannot mint a repeat.
func _mint_epoch() -> int:
	var minted := maxi(int(Time.get_unix_time_from_system() * 1000.0), _last_minted_epoch + 1)
	_last_minted_epoch = minted
	return minted


# --- Hello --------------------------------------------------------------------


func _send_host_hello(target_peer_id: String, reconnect := false) -> void:
	var body := {
		"role": "host",
		"slots": _slots.duplicate(),
		"authorizedGuest": _authorized_peer_id,
		"name": _field_string(_roster.get_me(), "username"),
	}
	if reconnect:
		body["reconnect"] = true
	_out_seq[CouchEnvelope.KIND_HELLO] = int(_out_seq.get(CouchEnvelope.KIND_HELLO, 0)) + 1
	var envelope := CouchEnvelope.make(
		CouchEnvelope.KIND_HELLO, _epoch, _out_seq[CouchEnvelope.KIND_HELLO], body
	)
	if target_peer_id.is_empty():
		_transport.broadcast(envelope)
	else:
		_transport.send_to_peer(target_peer_id, envelope)


func _send_guest_hello() -> bool:
	var body := {
		"role": "guest",
		"name": _field_string(_roster.get_me(), "username"),
	}
	_out_seq[CouchEnvelope.KIND_HELLO] = int(_out_seq.get(CouchEnvelope.KIND_HELLO, 0)) + 1
	var envelope := CouchEnvelope.make(
		CouchEnvelope.KIND_HELLO, CouchEnvelope.UNKNOWN_EPOCH,
		_out_seq[CouchEnvelope.KIND_HELLO], body
	)
	return _transport.send_to_authority(envelope)


func _on_hello_at_host(sender_id: String) -> void:
	_peer_handshakes.erase(sender_id)
	# Rate-limited because each reply costs the host a full-world broadcast.
	var last := int(_last_hello_state_request_ms.get(sender_id, -HELLO_STATE_REQUEST_MIN_INTERVAL_MS))
	if _now_ms - last < HELLO_STATE_REQUEST_MIN_INTERVAL_MS:
		return
	_last_hello_state_request_ms[sender_id] = _now_ms
	_send_host_hello(sender_id)
	hello_received.emit(sender_id)


func _on_hello_at_guest(body: Dictionary) -> void:
	if body.get("reconnect", false):
		_baseline_pending = true
		var mark := _stops
		_restart_as_guest("link-reset")
		if not _still(mark + 1) or not _engaged:
			return   # a handler stopped the session: this hello isn't its
		_send_guest_hello()
	var my_id := _field_string(_roster.get_me(), "user_id")
	var slots: Dictionary = body.get("slots", {})
	var given := int(slots.get(my_id, SLOT_SPECTATOR))
	_peer_name = str(body.get("name", ""))
	# A slot is a guest's: one given to a player its own roster does not list
	# as a guest is not taken.
	_slot_lost = given >= SLOT_GUEST and not _listed_as_guest()
	_take_slot(SLOT_SPECTATOR if _slot_lost else given)
	if not _engaged:
		return   # a handler stopped the session
	if not _active:
		_active = true
		# Every (re)start is followed by the host's whole world. State moves
		# wait for it, then all go again.
		_state_resend_due = true
		_state_due_at_ms = _now_ms
		_warn_if_hand_wired()
		session_started.emit(_epoch, false, _local_slot, _host_id, _peer_name)


## Guest: holds `new_slot` from now on. What it kept for the host as a slot's
## holder goes with the slot.
func _take_slot(new_slot: int) -> void:
	var old_slot := _local_slot
	_local_slot = new_slot
	if _active and new_slot != old_slot:
		local_slot_changed.emit(old_slot, new_slot)
	if new_slot < SLOT_GUEST:
		_drop_held_intents("slot-lost")
		_drop_state_moves("slot-lost")
	else:
		_state_armed = true
		_state_host_id = _host_id


# --- Receive --------------------------------------------------------------------


func _on_envelope_received(envelope: Dictionary, sender_id: String) -> void:
	if not _engaged:
		return
	var kind := str(envelope.get(CouchEnvelope.KEY_KIND, ""))
	if not _is_host and _baseline_pending and not _active and kind != CouchEnvelope.KIND_HELLO:
		return
	if _is_host and _peer_handshakes.has(sender_id) and kind in [CouchEnvelope.KIND_INTENT, CouchEnvelope.KIND_INPUT, CouchEnvelope.KIND_STATE]:
		_reject(sender_id, "handshake-required")
		return

	if not CouchEnvelope.is_implemented(kind):
		# Reserved vocabulary (resync-request/-response): accept and ignore, not
		# a rejection and not a sequence gap, so a mixed-build peer degrades
		# quietly instead of log-flooding an older client. At most one warning
		# for the whole session (D14).
		if kind in CouchEnvelope.KINDS and not _warned_reserved_kind:
			_warned_reserved_kind = true
			push_warning("CouchSession: reserved kind '%s' received and ignored" % kind)
		return

	if _is_host:
		match kind:
			CouchEnvelope.KIND_HELLO, CouchEnvelope.KIND_INTENT, CouchEnvelope.KIND_INPUT, CouchEnvelope.KIND_STATE:
				if _max_input_players > 1:
					# The slots map is the authority. A hello is welcome from any
					# member (a spectator needs its map); intent/input only from
					# a slotted guest.
					var sender_slot := int(_slots.get(sender_id, SLOT_SPECTATOR))
					var allowed := _slots.has(sender_id) and sender_slot != SLOT_HOST
					if kind != CouchEnvelope.KIND_HELLO:
						allowed = sender_slot >= SLOT_GUEST
					if not allowed:
						_reject(sender_id, "unauthorized-sender")
						return
				elif sender_id != _authorized_peer_id and not (kind == CouchEnvelope.KIND_HELLO and _peer_handshakes.has(sender_id)):
					# One slot: a spectator's hello is taken only when the host
					# asked for it, after a link reset. It needs the world too.
					_reject(sender_id, "unauthorized-sender")
					return
			CouchEnvelope.KIND_SNAPSHOT, CouchEnvelope.KIND_STATE_ACK:
				_reject(sender_id, "authority-kind-from-peer")
				return
	else:
		match kind:
			CouchEnvelope.KIND_SNAPSHOT, CouchEnvelope.KIND_HELLO, CouchEnvelope.KIND_STATE_ACK:
				if sender_id != _host_id:
					_reject(sender_id, "unauthorized-sender")
					return
			CouchEnvelope.KIND_INTENT, CouchEnvelope.KIND_INPUT, CouchEnvelope.KIND_STATE:
				_reject(sender_id, "participant-kind-at-peer")
				return

	# Session-owned body shapes for state moves and their confirmations.
	# Checked before the tracker for the reason the hello body is: observe()
	# records this frame's seq, and a frame that is then not applied would
	# make the sender's next good one look like a duplicate.
	if kind == CouchEnvelope.KIND_STATE or kind == CouchEnvelope.KIND_STATE_ACK:
		if not _state_body_is_valid(kind, envelope.get(CouchEnvelope.KEY_BODY, {})):
			_reject(sender_id, "malformed-state-body")
			return

	# Foreign-epoch guard for `hello` at a host. The host is the sole epoch
	# authority and never adopts (D3). UNKNOWN_EPOCH is the one carve-out -- a
	# guest's first-contact hello cannot know the epoch yet -- and the session's
	# own epoch is accepted too, so a guest that has already adopted it and
	# re-hellos still works. ANYTHING else is a foreign epoch and is rejected
	# exactly like any other kind. This runs BEFORE the tracker is fetched and
	# before the substitution below, both of which would otherwise launder the
	# wire epoch into the live one: a pinned guest left over from a dead session
	# could then stamp any epoch it liked, advance the host's hello sequence
	# state, and force a full-state reply.
	if _is_host and kind == CouchEnvelope.KIND_HELLO:
		var hello_epoch := int(envelope.get(CouchEnvelope.KEY_EPOCH, CouchEnvelope.UNKNOWN_EPOCH))
		if hello_epoch != CouchEnvelope.UNKNOWN_EPOCH and hello_epoch != _epoch:
			_reject(sender_id, "epoch-mismatch")
			return

	# Session-owned hello body shape. Checked HERE -- after the sender/kind and
	# foreign-epoch guards, but BEFORE the tracker is fetched -- because
	# tracker.observe() COMMITS state: on a guest it adopts the wire epoch and
	# records this frame's seq. A hello that passes the codec and the tracker
	# and only then fails to apply (_on_hello_at_guest does a typed Dictionary
	# assignment and an int() coercion on fields the SESSION owns) leaves the
	# guest inactive with the epoch already adopted and this frame already
	# counted, so the very frame that should have started the session is now a
	# duplicate. Rejecting first prevents every one of those commits; the
	# guest's hello retry timer is untouched by a rejection, so it keeps asking
	# and a later well-formed hello starts the session normally. Guest-side
	# only: the host's counterpart, _on_hello_at_host, never reads the body at
	# all, so a host has no equivalent exposure and gains no guard.
	if not _is_host and kind == CouchEnvelope.KIND_HELLO:
		if not _hello_body_is_valid(envelope.get(CouchEnvelope.KEY_BODY, {})):
			_reject(sender_id, "malformed-hello-body")
			return

	var tracker: CouchEnvelope.ReceiveTracker = _trackers.get(sender_id)
	if tracker == null:
		tracker = CouchEnvelope.ReceiveTracker.new()
		_trackers[sender_id] = tracker

	# The hello that answers a link-reset handshake starts the sender's
	# sequence tracking over. Across a reset the guest may be a new process
	# (a refresh inside the hold window) whose counters restarted at 1, under
	# the high-water marks its slot's tracker kept, so without this its input
	# would be dropped as duplicates until the new counters passed the old
	# ones. rebase() lets each kind continue from the first seq it sees, with
	# no gap reported: the reset itself was already reported as a
	# transport_gap. Only a pending handshake does this, and the handshake is
	# set only by the transport, so a replayed hello is still a duplicate.
	if _is_host and kind == CouchEnvelope.KIND_HELLO and _peer_handshakes.has(sender_id):
		tracker.rebase(_epoch)

	var observed_envelope := envelope
	if _is_host and kind == CouchEnvelope.KIND_HELLO:
		# A guest's hello always carries UNKNOWN_EPOCH -- it doesn't know the
		# epoch yet -- but the host is the sole epoch authority and a hello
		# from the authorized peer (checked above) is never a foreign-epoch
		# attack. Track it against the SESSION epoch instead of what it
		# carries. The SUBSTITUTION below is load-bearing and always will be:
		# remove it and three corpus cases fail immediately. The reset above
		# it is now belt-and-braces -- _evaluate_as_host pre-seeds this
		# tracker at mint time, so across the whole corpus, the fault test and
		# every probed restart path it never fires. Kept because if it ever
		# did fire, resetting to the session epoch is exactly right.
		if tracker.epoch != _epoch:
			tracker.reset(_epoch)
		observed_envelope = envelope.duplicate()
		observed_envelope[CouchEnvelope.KEY_EPOCH] = _epoch

	var result := tracker.observe(observed_envelope, not _is_host)
	if not bool(result.get("accept", false)):
		_reject(sender_id, str(result.get("reason", "")))
		return

	# The session's own epoch mirrors whatever the tracker just adopted -- a
	# guest can learn a new epoch from ANY accepted kind, not only hello.
	if not _is_host and bool(result.get("reset", false)):
		_epoch = tracker.epoch
		# An ALREADY-ACTIVE guest adopting a new epoch has been handed a session
		# it never joined, so it stops and re-joins rather than mutating in
		# place -- see the "Guest-side restart" paragraph in this file's header.
		# This must run BEFORE _dispatch: the hello that carries the new epoch is
		# what starts the replacement session, and it can only do that if the
		# session is already inactive when it is applied. Moving it after
		# _dispatch turns the FIRST hello a guest ever receives -- which also
		# carries an epoch change, UNKNOWN_EPOCH -> the real one -- into a
		# start-then-stop; probed, it fails 11 corpus cases.
		if _active:
			var mark := _stops
			_restart_as_guest("host-restarted")
			if not _still(mark + 1) or not _engaged:
				return   # a handler stopped the session: this frame isn't its

	var gap := int(result.get("gap", 0))
	if gap > 0 and not CouchEnvelope.gap_is_ignorable(kind):
		_gap_count += 1
		sequence_gap.emit(kind, sender_id, gap)

	_dispatch(kind, envelope, sender_id)


func _dispatch(kind: String, envelope: Dictionary, sender_id: String) -> void:
	var body: Dictionary = envelope.get(CouchEnvelope.KEY_BODY, {})
	match kind:
		CouchEnvelope.KIND_HELLO:
			if _is_host:
				_on_hello_at_host(sender_id)
			else:
				_on_hello_at_guest(body)
		CouchEnvelope.KIND_INTENT:
			intent_received.emit(body, sender_id)
		CouchEnvelope.KIND_INPUT:
			input_received.emit(body, sender_id)
		CouchEnvelope.KIND_SNAPSHOT:
			# Only the host's whole world is the baseline that held intents
			# and state moves wait for.
			var world: bool = not _is_world.is_valid() or bool(_is_world.call(body))
			if world:
				_baseline_pending = false
			var mark := _stops
			snapshot_received.emit(body)
			if not world or not _still(mark):
				return
			_flush_held_intents()
			_replay_state_moves()
		CouchEnvelope.KIND_STATE:
			for pair in body["m"]:
				if not _active:
					break   # a handler stopped the session
				state_received.emit(str(pair[0]), pair[1], sender_id)
			_confirm_state(sender_id, int(body["n"]))
		CouchEnvelope.KIND_STATE_ACK:
			for raw in body["n"]:
				_on_state_confirmed(int(raw))


## Guest-only. Ends the current session WITHOUT disengaging, so the very next
## poll() re-sends the guest hello and the replacement session can start from
## the same receive that triggered this. Deliberately NOT stop(): stop() clears
## `_engaged`, `_host_id`, `_epoch` and `_trackers`, and each of those is
## load-bearing here. Probed with stop() substituted: session_started then fires
## with epoch 0 and an empty peer id, the guest stamps epoch 0 on every send and
## is rejected forever, and in the snapshot-first ordering `_engaged == false`
## gates BOTH poll()'s retry and the first line of _on_envelope_received, so the
## host's next hello is dropped on the floor and the guest is permanently deaf.
## `_out_seq` is kept for the reason envelope.gd's header states outright: a
## sender's outgoing counters are NOT reset when it adopts a new epoch, because
## restarting at 1 against a receiver already at N wedges on epoch churn.
func _restart_as_guest(reason: String) -> void:
	_stops += 1
	var was_active := _active
	if reason in [STOP_STEAM_LINK_GAP, STOP_LINK_RESET]:
		if was_active and _local_slot >= SLOT_GUEST:
			_hold_ok = true
	else:
		_drop_held_intents(reason)
	_active = false
	_local_slot = SLOT_SPECTATOR
	_slot_lost = false
	_peer_name = ""
	_next_hello_retry_ms = 0
	# A link reset stops only a session that was running; one already waiting
	# for its host stays quiet, so repeated failures report one stop.
	if was_active or not (reason in [STOP_STEAM_LINK_GAP, STOP_LINK_RESET]):
		session_stopped.emit(reason)


func _on_transport_gap(peer_id: String, reason: String) -> void:
	# A link reset can have lost messages on any backend, so the host makes that
	# guest hello again and gives it a fresh baseline: it sends reconnect hellos
	# from poll() and holds the guest's intent/input until the hello arrives.
	# Only the host acts on a non-Steam reset; a guest learns of it from the
	# reconnect hello, so a link event alone never stops a guest session (a
	# restarted host is detected by its new epoch instead). Steam guests also
	# act on their own provider gap, which invalidates the physical link.
	# Every other reason stays diagnostic.
	var steam := reason.begins_with("steam:")
	if _engaged and (steam or reason in LINK_RESET_GAPS):
		if _is_host and _slots.has(peer_id):
			_peer_handshakes[peer_id] = true
			_last_hello_state_request_ms.erase(peer_id)
			# Poll retries after a failed send; never recurse from a provider error.
		elif steam and not _is_host and peer_id == _host_id:
			_baseline_pending = true
			_restart_as_guest(STOP_STEAM_LINK_GAP)
	transport_gap.emit(peer_id, reason)


func _reject(sender_id: String, reason: String) -> void:
	_rejected_count += 1
	rejected.emit(reason, sender_id)


## Structural check on exactly the hello fields _on_hello_at_guest consumes, and
## nothing else: `slots` must be a map if present, and this player's own entry in
## it must be numeric if present. A hello carrying no `slots` at all stays legal
## and means "spectator" -- the pre-existing behaviour. `name` is read through
## str(), which never fails on any Variant, so it is not checked. Deliberately
## NOT a general schema validator: everything past these two fields is game
## payload, which this layer does not own.
func _hello_body_is_valid(body: Variant) -> bool:
	if not (body is Dictionary):
		return false
	var raw_slots: Variant = (body as Dictionary).get("slots", {})
	if not (raw_slots is Dictionary):
		return false
	var slots: Dictionary = raw_slots
	var my_id := _field_string(_roster.get_me(), "user_id")
	if not slots.has(my_id):
		return true
	var slot_value: Variant = slots[my_id]
	return slot_value is int or slot_value is float


# --- Send -----------------------------------------------------------------------


## Each send returns "accepted for send", never "delivered" -- see
## netcode/transport.gd. `requires_host` is the role gate: true means only the
## host may send this kind (snapshot), false means only a non-host may
## (intent/input).
func _send(kind: String, body: Dictionary, requires_host: bool) -> bool:
	if not _active or (not _is_host and _baseline_pending):
		return false
	if requires_host != _is_host:
		return false
	# Only a guest the host gave an input slot (>= SLOT_GUEST, the first guest
	# slot) may send a participant kind. A spectator's intent/input is rejected
	# by the host as `unauthorized-sender` without exception -- the host's slots
	# map decides, and a guest never needs to know how many slots there are --
	# so putting it on the wire is guaranteed-wasted tunnel bandwidth on the
	# platform's metered cost driver, and returning true would claim "accepted
	# for send" for a message that provably cannot be applied.
	# `_local_slot` is authoritative here: it is assigned from the host's own
	# `slots` map by the hello that sets _active (and kept current by later
	# hellos in multi mode), so it can never be stale at this point. Scoped to
	# participant kinds -- a host is SLOT_HOST and its snapshot broadcast must
	# not be caught by this.
	if not requires_host and _local_slot < SLOT_GUEST:
		return false
	_out_seq[kind] = int(_out_seq.get(kind, 0)) + 1
	var envelope := CouchEnvelope.make(kind, _epoch, _out_seq[kind], body)
	if _is_host:
		return _transport.broadcast(envelope)
	return _transport.send_to_authority(envelope)


## Guest: one intent straight to the host. The sequence number is spent only
## if the transport takes the frame, so a refused send that is held and sent
## later leaves no gap behind it.
func _send_intent_now(body: Dictionary) -> bool:
	var seq := int(_out_seq.get(CouchEnvelope.KIND_INTENT, 0)) + 1
	var envelope := CouchEnvelope.make(CouchEnvelope.KIND_INTENT, _epoch, seq, body)
	if not _transport.send_to_authority(envelope):
		return false
	_out_seq[CouchEnvelope.KIND_INTENT] = seq
	return true


func _hold_intent(body: Dictionary) -> bool:
	if _intent_hold_ms <= 0 or _held_intents.size() >= _intent_hold_limit:
		return false
	_held_intents.append({"body": body.duplicate(true), "at_ms": _now_ms})
	_hold_ok = true
	return true


## Guest: send what is held, oldest first, once the session is live with a
## fresh baseline. Stops at the first refusal and keeps the rest.
func _flush_held_intents() -> void:
	if _held_intents.is_empty() or _is_host or not _engaged:
		return
	# Called only from a snapshot, which has just cleared the baseline. A slot
	# is only ever lost in a hello, which drops the hold itself. An inactive
	# guest has no hold today (a new epoch drops it, a link reset keeps the
	# session active); the check keeps it that way if that ever changes.
	if not _active:
		return
	while not _held_intents.is_empty():
		if not _send_intent_now(_held_intents[0]["body"]):
			return
		_held_intents.pop_front()


## Drop held intents older than intent_hold_ms. The hold stays armed: the
## guest may still be inside the same outage.
func _expire_held_intents() -> void:
	var expired := 0
	while not _held_intents.is_empty() and _now_ms - int(_held_intents[0]["at_ms"]) > _intent_hold_ms:
		_held_intents.pop_front()
		expired += 1
	if expired > 0:
		held_intents_dropped.emit(expired, "expired")


func _drop_held_intents(reason: String) -> void:
	_hold_ok = false
	if _held_intents.is_empty():
		return
	var count := _held_intents.size()
	_held_intents.clear()
	held_intents_dropped.emit(count, reason)


# --- State moves -----------------------------------------------------------------


## A guest may put state moves on the wire: live with a slot, and past the
## world that follows the last (re)start.
func _state_live() -> bool:
	return (
		_active and not _is_host and not _baseline_pending
		and not _state_resend_due and _local_slot >= SLOT_GUEST
	)


## Guest: send every state move not sent yet, in order, STATE_BATCH to an
## envelope and STATE_BATCH_BYTES of moves. Stops at the first refusal; the
## next world tries again. Not retried on a timer, for the reason held intents
## are not: a refusal nearly always means the link is down, the host will ask
## for a new hello when it is back, and anything sent before that hello is
## refused. The size limits keep a batch from being refused for its size.
func _flush_state_moves() -> void:
	if not _state_unsent or not _state_live():
		return
	var keys: Array = []
	var bytes := 0
	for key in _state_moves.keys():
		if int(_state_moves[key]["n"]) != 0:
			continue
		var size := int(_state_moves[key]["size"])
		if not keys.is_empty() and (keys.size() == STATE_BATCH or bytes + size > STATE_BATCH_BYTES):
			if not _send_state_batch(keys):
				return
			keys = []
			bytes = 0
		keys.append(key)
		bytes += size
	if not keys.is_empty() and not _send_state_batch(keys):
		return
	_state_unsent = false


## Guest: one state envelope. The move number is spent only if the transport
## takes the frame.
func _send_state_batch(keys: Array) -> bool:
	var pairs: Array = []
	for key in keys:
		pairs.append([key, _state_moves[key]["value"]])
	var n := _state_seq + 1
	# The entries carry the number before the send, so a transport that
	# delivered the confirmation inside the call would still find them.
	for key in keys:
		_state_moves[key]["n"] = n
	var envelope := CouchEnvelope.make(CouchEnvelope.KIND_STATE, _epoch, n, {"n": n, "m": pairs})
	if not _transport.send_to_authority(envelope):
		for key in keys:
			if _state_moves.has(key) and int(_state_moves[key]["n"]) == n:
				_state_moves[key]["n"] = 0
		return false
	_state_seq = n
	return true


## Guest: the world that follows a (re)start has just replaced the game's
## copy (or STATE_WORLD_WAIT_MS passed without one). Tell the game which of its moves are not confirmed, and send them all
## again. A snapshot that reaches a guest still waiting to join (a new epoch's
## first frame) is not that world: the one after its hello is.
func _replay_state_moves() -> void:
	if _is_host or not _active:
		return
	if not _state_resend_due:
		_flush_state_moves()   # an ordinary world: only what the link refused
		return
	# _state_resend_due stays set while the game is told, so a send_state from
	# a handler waits for the flush below instead of overtaking the replay.
	var keys: Array = _state_moves.keys()
	for key in keys:
		_state_moves[key]["n"] = 0
	for key in keys:
		if _state_moves.has(key):
			state_replayed.emit(key, _copy_value(_state_moves[key]["value"]))
	_state_resend_due = false
	_state_unsent = not _state_moves.is_empty()
	_flush_state_moves()


## Host: confirm one state envelope to its sender. A confirmation the link
## refuses is not retried: the guest sends the move again after its resync.
func _confirm_state(peer_id: String, n: int) -> void:
	if not _active or not _is_host:
		return
	_out_seq[CouchEnvelope.KIND_STATE_ACK] = int(_out_seq.get(CouchEnvelope.KIND_STATE_ACK, 0)) + 1
	_transport.send_to_peer(peer_id, CouchEnvelope.make(
		CouchEnvelope.KIND_STATE_ACK, _epoch, _out_seq[CouchEnvelope.KIND_STATE_ACK], {"n": [n]}
	))


## Guest: the host has envelope `n`. Drop the entries it still speaks for; a
## key set again since carries a later number and stays.
func _on_state_confirmed(n: int) -> void:
	for key in _state_moves.keys():
		if _state_moves.has(key) and int(_state_moves[key]["n"]) == n:
			_state_moves.erase(key)
			state_confirmed.emit(key)


func _drop_state_moves(reason: String) -> void:
	_state_armed = false
	_state_host_id = ""
	_state_unsent = false
	if _state_moves.is_empty():
		return
	var count := _state_moves.size()
	_state_moves.clear()
	state_moves_dropped.emit(count, reason)


## state: {"n": move number >= 1, "m": 1..STATE_RECEIVE_MAX pairs of [String
## key, value]}. state-ack: {"n": up to STATE_RECEIVE_MAX move numbers >= 1}.
static func _state_body_is_valid(kind: String, body: Variant) -> bool:
	if not (body is Dictionary):
		return false
	var n: Variant = (body as Dictionary).get("n")
	if kind == CouchEnvelope.KIND_STATE_ACK:
		if not (n is Array) or (n as Array).size() > STATE_RECEIVE_MAX:
			return false
		for raw in n:
			if not (raw is int or raw is float) or int(raw) < 1:
				return false
		return true
	if not (n is int or n is float) or int(n) < 1:
		return false
	var moves: Variant = (body as Dictionary).get("m")
	if not (moves is Array) or (moves as Array).is_empty() or (moves as Array).size() > STATE_RECEIVE_MAX:
		return false
	for pair in moves:
		if not (pair is Array) or (pair as Array).size() != 2:
			return false
		if not (pair[0] is String or pair[0] is StringName):
			return false
	return true


static func _copy_value(value: Variant) -> Variant:
	if value is Dictionary or value is Array:
		return value.duplicate(true)
	return value


# --- Duck-typed roster field access ----------------------------------------------


static func _field_string(obj: Variant, field: String) -> String:
	if obj == null:
		return ""
	if obj is Dictionary:
		return str((obj as Dictionary).get(field, ""))
	if obj is Object:
		var value: Variant = obj.get(field)
		if value == null:
			return ""
		return str(value)
	return ""


static func _field_int(obj: Variant, field: String, fallback: int) -> int:
	if obj == null:
		return fallback
	var value: Variant
	if obj is Dictionary:
		value = (obj as Dictionary).get(field)
	elif obj is Object:
		value = obj.get(field)
	else:
		return fallback
	if value is int or value is float:
		return int(value)
	return fallback
