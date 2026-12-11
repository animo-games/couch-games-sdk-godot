## G24: a guest's state moves are kept until the host confirms them (SDK
## connection contract, section 6, "Moves during a drop", rule 1).
##
##   godot --headless --script res://addons/couch-games-sdk/netcode/fixtures/run_state_moves.gd
##
## A state move sets something with a key (a tile, a letter, a cell) where the
## latest value wins, so sending it twice is harmless. An event intent happens
## once and keeps its short hold (G21). CouchSession.send_state(key, value)
## keeps the latest unconfirmed value per key on the guest, for as long as the
## guest plays with the same host and with no time limit. The host confirms
## each state envelope to its sender; after every world that follows a
## (re)start of the guest's session, the guest sends every move not yet
## confirmed again, in order.
##
##   S1  live: the move reaches the host's game once, the host confirms it to
##       the sender only, and the guest drops it (both slot modes).
##   S2  link down, then rebuilt: moves made meanwhile are kept, reported as
##       replayed and sent after the resync world, in order, once each.
##   S3  the latest value per key wins, and setting a key again moves it to
##       the end of the order.
##   S4  a confirmation for an older envelope does not drop a newer value.
##   S5  no time limit: a move kept for two minutes still arrives.
##   S6  a new host epoch keeps the moves (it drops held intents).
##   S7  a state envelope lost with no reset reported stays unconfirmed, is not
##       a sequence gap, and goes out again at the next resync.
##   S8  cancel_state / cancel_all_state forget moves without reporting a drop.
##   S9  what drops them, each reported once: leaving, coming back without a
##       slot, a different host, drop_unconfirmed_state(). A host that was
##       only away keeps them.
##   S10 the limit: a full set refuses a new key and still takes a new value
##       for a key it holds; 0 turns the feature off.
##   S11 who may send: not a host, not a spectator, not before the first
##       session.
##   S12 the host refuses a state move between a link reset and the guest's
##       new hello, and does not confirm it.
##   S13 a send the transport refuses, with no reset reported, goes out after
##       the next world, as a first send and not a replay.
##   S14 a large replay is split into envelopes of 64 moves, order kept.
##   S15 authorisation and malformed bodies.
##   S16 the kept value is a copy, and unconfirmed_state() returns copies.
##   S17 Steam's provider gap keeps and replays the same way.
##   S18 a move made before the first world waits for it, and a world that
##       reaches a guest still waiting to join a new epoch is not that world.
##   S19 a connection that ends drops the moves with its end reason
##       (CouchConnection), and CouchLobbySession carries the calls and
##       signals.
##   S20 a world that never arrives after a start (the star sends snapshots
##       unreliably) does not block state moves for good: after 2 s they go
##       anyway. After a link reset they wait, as intents and inputs do.
##   S21 size: a move too big for one envelope is refused, and a replay is
##       split by bytes as well as by count.
##   S22 handlers that call back in: send_state and cancel_state from
##       state_replayed and state_confirmed, stop() from state_received.
##   S23 a replay the link refuses halfway keeps the rest for the next world.
##   S24 a confirmation for a number from before a replay confirms nothing.
##   S25 the other stops that keep the moves, and a guest that becomes host.
##   S26 the receive limits.
##
## HARNESS. The synchronous one from G21: a CouchScriptedRoster, a
## CouchScriptedTransport that can be taken down, a real CouchSession per
## side. The host answers every hello_received with a snapshot unless a case
## turns that off. The net can hold the host's confirmations or lose a state
## envelope. Assertions are on what the HOST's game received and on the wire.
extends SceneTree

const PUMP_CAP := 200
const KIND_STATE := "state"
const KIND_STATE_ACK := "state-ack"

var _failures := 0
var _checks := 0


func _init() -> void:
	_run.call_deferred()


func _check(condition: bool, message: String) -> void:
	_checks += 1
	if condition:
		print("  PASS: " + message)
	else:
		_failures += 1
		printerr("  FAIL: " + message)


static func _p(id: String, role: String, controller_slot: int) -> Dictionary:
	return {"userId": id, "username": id.to_upper(), "role": role, "controllerSlot": controller_slot}


class _Link extends CouchScriptedTransport:
	var down := false
	var refuse := false   # sends refused, receives still delivered
	var accept_states := -1   # >= 0: that many more state envelopes, then refuse them
	var refuse_state_in := -1 # >= 0: refuse the state envelope after that many more

	func send_to_authority(envelope: Dictionary) -> bool:
		if down or refuse:
			return false
		if accept_states >= 0 and str(envelope.get(CouchEnvelope.KEY_KIND, "")) == "state":
			if accept_states == 0:
				return false
			accept_states -= 1
		if refuse_state_in >= 0 and str(envelope.get(CouchEnvelope.KEY_KIND, "")) == "state":
			refuse_state_in -= 1
			if refuse_state_in < 0:
				return false
		return super.send_to_authority(envelope)

	func send_to_peer(peer_id: String, envelope: Dictionary) -> bool:
		if down:
			return false
		return super.send_to_peer(peer_id, envelope)

	func broadcast(envelope: Dictionary) -> bool:
		if down:
			return false
		return super.broadcast(envelope)


class _Side extends RefCounted:
	var id: String
	var roster: CouchScriptedRoster
	var transport: _Link
	var session: CouchSession
	var moves: Array = []       # host: [sender, key, value]
	var intents: Array = []     # host: [sender, n]
	var confirmed: Array = []   # guest: keys
	var replayed: Array = []    # guest: [key, value]
	var dropped: Array = []     # guest: [count, reason]
	var rejects: Array = []     # [reason, sender]
	var gaps: Array = []        # [kind, sender]
	var stopped: Array = []
	var auto_snapshot := true

	func _init(p_id: String, players: Array, policy: CouchSessionPolicy) -> void:
		id = p_id
		roster = CouchScriptedRoster.new(p_id, players)
		transport = _Link.new()
		session = CouchSession.new(roster, transport, policy)
		session.intent_received.connect(func(body: Dictionary, sender: String) -> void:
			intents.append([sender, int(body.get("n", -1))]))
		session.rejected.connect(func(reason: String, sender: String) -> void:
			rejects.append([reason, sender]))
		session.sequence_gap.connect(func(kind: String, sender: String, _missing: int) -> void:
			gaps.append([kind, sender]))
		session.session_stopped.connect(func(reason: String) -> void: stopped.append(reason))
		session.hello_received.connect(func(_sender: String) -> void:
			if auto_snapshot:
				session.broadcast_snapshot({"w": 1}))
		if session.has_signal("state_received"):
			session.connect("state_received", func(key: String, value: Variant, sender: String) -> void:
				moves.append([sender, key, value]))
		if session.has_signal("state_confirmed"):
			session.connect("state_confirmed", func(key: String) -> void: confirmed.append(key))
		if session.has_signal("state_replayed"):
			session.connect("state_replayed", func(key: String, value: Variant) -> void:
				replayed.append([key, value]))
		if session.has_signal("state_moves_dropped"):
			session.connect("state_moves_dropped", func(count: int, reason: String) -> void:
				dropped.append([count, reason]))

	func send(key: String, value: Variant) -> bool:
		if not session.has_method("send_state"):
			return false
		return bool(session.call("send_state", key, value))

	func pending() -> int:
		var v: Variant = session.get("unconfirmed_state_count")
		return -1 if v == null else int(v)

	func moves_from(sender: String) -> Array:
		var out: Array = []
		for entry in moves:
			if entry[0] == sender:
				out.append([entry[1], entry[2]])
		return out

	func reject_count(reason: String, sender: String) -> int:
		var n := 0
		for r in rejects:
			if r[0] == reason and r[1] == sender:
				n += 1
		return n


class _Net extends RefCounted:
	var sides: Dictionary = {}
	var host_id := ""
	var now := 1000
	var wire: Array = []        # {from, to, kind, body}
	var players: Array = []
	var hold_acks := false
	var held_acks: Array = []   # [origin_id, to, envelope]
	var lose_states := 0        # that many state envelopes vanish on the wire
	var _check_cb: Callable

	func _init(check_cb: Callable) -> void:
		_check_cb = check_cb

	func side(id: String) -> _Side:
		return sides[id]

	func host() -> _Side:
		return sides[host_id]

	func boot(p_players: Array, policy: CouchSessionPolicy, settle := true) -> void:
		players = p_players
		for player in players:
			if player["role"] == "host":
				host_id = player["userId"]
				sides[host_id] = _Side.new(host_id, players, policy)
		for player in players:
			if player["role"] != "host":
				sides[player["userId"]] = _Side.new(player["userId"], players, policy)
		if not settle:
			return
		for id in sides.keys():
			(sides[id] as _Side).session.evaluate(now)
		pump("boot")
		advance(1000)

	func advance(ms: int) -> void:
		now += ms
		for id in sides.keys():
			(sides[id] as _Side).session.poll(now)
		pump("advance")

	func state(id: String, key: String, value: Variant) -> bool:
		var ok: bool = side(id).send(key, value)
		pump("state")
		return ok

	func intent(id: String, n: int) -> bool:
		var ok: bool = side(id).session.send_intent({"n": n})
		pump("intent")
		return ok

	func snapshot() -> void:
		host().session.broadcast_snapshot({"w": 2})
		pump("snapshot")

	func gap(at: String, peer: String, reason: String) -> void:
		side(at).transport.emit_transport_gap(peer, reason)

	func set_players(p_players: Array) -> void:
		players = p_players
		for id in sides.keys():
			var s: _Side = sides[id]
			s.roster.set_players(players)
			s.session.evaluate(now)
		pump("roster")

	## Deliver the held confirmations that name move number `n` (all if < 0).
	func release_acks(n: int = -1) -> void:
		var keep: Array = []
		for held in held_acks:
			var numbers: Array = (held[2][CouchEnvelope.KEY_BODY] as Dictionary).get("n", [])
			if n < 0 or n in numbers:
				_route(sides[held[0]], held[1], held[2])
			else:
				keep.append(held)
		held_acks = keep
		pump("acks")

	func count_wire(from: String, kind: String, after: int = 0) -> int:
		var n := 0
		for i in range(after, wire.size()):
			if wire[i]["from"] == from and wire[i]["kind"] == kind:
				n += 1
		return n

	func wire_index(from: String, kind: String, after: int = 0) -> int:
		for i in range(after, wire.size()):
			if wire[i]["from"] == from and wire[i]["kind"] == kind:
				return i
		return -1

	func pump(where: String) -> void:
		for _round in PUMP_CAP:
			var moved := 0
			for id in sides.keys():
				var origin: _Side = sides[id]
				var batch: Array = origin.transport.sends.duplicate()
				origin.transport.reset_log()
				for entry in batch:
					moved += 1
					var kind := str(entry["kind"])
					var env := CouchEnvelope.make(kind, int(entry["epoch"]), int(entry["seq"]), entry["body"])
					var to := str(entry["to"])
					wire.append({"from": origin.id, "to": to, "kind": kind, "body": entry["body"]})
					if kind == KIND_STATE and lose_states > 0:
						lose_states -= 1
						continue
					if kind == KIND_STATE_ACK and hold_acks:
						held_acks.append([origin.id, to, env])
						continue
					_route(origin, to, env)
			if moved == 0:
				return
		_check_cb.call(false, "pump(%s) settles within %d rounds" % [where, PUMP_CAP])

	func _deliver(target: String, env: Dictionary, from: String) -> void:
		if not sides.has(target):
			return
		var t: _Side = sides[target]
		if t.transport.down:
			return
		t.transport.deliver(env, from)

	func _route(origin: _Side, to: String, env: Dictionary) -> void:
		if to == "broadcast":
			for id in sides.keys():
				if id != origin.id:
					_deliver(id, env, origin.id)
		elif to == "authority":
			_deliver(host_id, env, origin.id)
		elif to.begins_with("peer:"):
			_deliver(to.substr(5), env, origin.id)


func _policy(n: int, limit: int = -1) -> CouchSessionPolicy:
	var policy := CouchSessionPolicy.new()
	policy.max_input_players = n
	if limit >= 0:
		policy.set("state_hold_limit", limit)
	return policy


func _net(n: int, limit: int = -1, extra_guest := false) -> _Net:
	var net := _Net.new(_check)
	var players := [_p("host", "host", 0), _p("ga", "guest", 1)]
	if extra_guest:
		players.append(_p("gb", "guest", 2))
	net.boot(players, _policy(n, limit))
	return net


## The full recovery a star link rebuild drives: the host hears the gap, asks
## for a hello, answers it, and (auto_snapshot) sends the world.
func _rebuild(net: _Net, guest: String) -> void:
	net.side(guest).transport.down = false
	net.gap("host", guest, "link-rebuild")
	net.advance(1000)
	net.advance(1000)


func _run() -> void:
	print("== G24 state moves ==")
	for mode in [1, 2]:
		_case_s1(mode)
	for mode in [1, 2]:
		_case_s2(mode)
	_case_s3()
	_case_s4()
	_case_s5()
	_case_s6()
	_case_s7()
	_case_s8()
	_case_s9()
	_case_s10()
	_case_s11()
	_case_s12()
	_case_s13()
	_case_s14()
	_case_s15()
	_case_s16()
	_case_s17()
	_case_s18()
	_case_s19()
	_case_s20()
	_case_s21()
	_case_s22()
	_case_s23()
	_case_s24()
	_case_s25()
	_case_s26()
	if _failures == 0:
		print("COUCH_STATE_MOVES_OK: %d check(s)" % _checks)
	else:
		printerr("G24 state moves: %d of %d checks FAILED" % [_failures, _checks])
	quit(0 if _failures == 0 else 1)
	return


func _case_s1(mode: int) -> void:
	print("-- S1[%d] live: delivered, confirmed to the sender, dropped --" % mode)
	var net := _net(mode, -1, mode == 2)
	var ga := net.side("ga")
	var r := net.state("ga", "cell:4", 2)
	_check(r, "S1[%d] send_state accepts the move" % mode)
	_check(net.host().moves_from("ga") == [["cell:4", 2]], "S1[%d] the host's game receives it once (got %s)" % [mode, net.host().moves_from("ga")])
	_check(ga.confirmed == ["cell:4"], "S1[%d] the guest hears it confirmed (got %s)" % [mode, ga.confirmed])
	_check(ga.pending() == 0, "S1[%d] nothing is left unconfirmed (got %d)" % [mode, ga.pending()])
	var ack_at := net.wire_index("host", KIND_STATE_ACK)
	_check(ack_at >= 0 and net.wire[ack_at]["to"] == "peer:ga", "S1[%d] the confirmation goes to the sender only (got %s)" % [mode, "none" if ack_at < 0 else str(net.wire[ack_at]["to"])])
	_check(net.count_wire("host", KIND_STATE_ACK) == 1, "S1[%d] one confirmation for one envelope (got %d)" % [mode, net.count_wire("host", KIND_STATE_ACK)])
	_check(ga.replayed.is_empty() and ga.dropped.is_empty(), "S1[%d] nothing is replayed or dropped (got %s, %s)" % [mode, ga.replayed, ga.dropped])
	if mode == 2:
		# Each guest numbers its own moves from 1, so a confirmation that
		# reached the wrong guest would drop the wrong move.
		net.hold_acks = true
		net.state("gb", "cell:9", 1)
		net.state("ga", "cell:5", 1)
		net.release_acks()
		var gb := net.side("gb")
		_check(gb.confirmed == ["cell:9"] and ga.confirmed == ["cell:4", "cell:5"], "S1[2] each guest hears only its own confirmations (ga %s, gb %s)" % [ga.confirmed, gb.confirmed])


func _case_s2(mode: int) -> void:
	print("-- S2[%d] link down, rebuilt: kept, replayed after the world, in order --" % mode)
	var net := _net(mode, -1, mode == 2)
	var ga := net.side("ga")
	net.state("ga", "a", 1)
	ga.transport.down = true
	var r2 := net.state("ga", "b", 2)
	var r3 := net.state("ga", "c", 3)
	_check(r2 and r3, "S2 moves made into a dead link are accepted")
	_check(ga.pending() == 2, "S2 two moves are unconfirmed (got %d)" % ga.pending())
	_check(net.host().moves_from("ga") == [["a", 1]], "S2 nothing reaches the host while down (got %s)" % [net.host().moves_from("ga")])
	var wire_before := net.wire.size()
	_rebuild(net, "ga")
	_check(ga.session.active, "S2 the guest is live again")
	_check(net.host().moves_from("ga") == [["a", 1], ["b", 2], ["c", 3]], "S2 the kept moves arrive once each, in order (got %s)" % [net.host().moves_from("ga")])
	_check(ga.replayed == [["b", 2], ["c", 3]], "S2 the game is told which moves were replayed (got %s)" % [ga.replayed])
	_check(ga.pending() == 0 and ga.confirmed == ["a", "b", "c"], "S2 they are confirmed and dropped (pending %d, confirmed %s)" % [ga.pending(), ga.confirmed])
	var snap_at := net.wire_index("host", CouchEnvelope.KIND_SNAPSHOT, wire_before)
	var state_at := net.wire_index("ga", KIND_STATE, wire_before)
	_check(snap_at >= 0 and state_at > snap_at, "S2 the replay goes out after the resync world (snapshot %d, state %d)" % [snap_at, state_at])
	_check(net.host().reject_count("handshake-required", "ga") == 0 and net.host().reject_count("duplicate", "ga") == 0, "S2 the host rejects none of them (got %s)" % [net.host().rejects])
	_check(ga.dropped.is_empty(), "S2 nothing is reported dropped (got %s)" % [ga.dropped])
	# A later world with nothing unconfirmed replays nothing.
	var wire_mid := net.wire.size()
	net.snapshot()
	_check(net.count_wire("ga", KIND_STATE, wire_mid) == 0, "S2 an ordinary world with nothing unconfirmed sends nothing")


func _case_s3() -> void:
	print("-- S3 the latest value per key wins --")
	var net := _net(1)
	var ga := net.side("ga")
	ga.transport.down = true
	net.state("ga", "a", 1)
	net.state("ga", "b", 1)
	net.state("ga", "a", 2)
	net.state("ga", "a", 3)
	_check(ga.pending() == 2, "S3 one entry per key (got %d)" % ga.pending())
	_rebuild(net, "ga")
	_check(net.host().moves_from("ga") == [["b", 1], ["a", 3]], "S3 only the latest value is sent, and the re-set key goes last (got %s)" % [net.host().moves_from("ga")])


func _case_s4() -> void:
	print("-- S4 an older confirmation does not drop a newer value --")
	var net := _net(1)
	var ga := net.side("ga")
	net.hold_acks = true
	net.state("ga", "a", 1)   # move number 1
	net.state("ga", "a", 2)   # move number 2
	_check(net.host().moves_from("ga") == [["a", 1], ["a", 2]], "S4 both values reach the host (got %s)" % [net.host().moves_from("ga")])
	_check(net.held_acks.size() == 2, "S4 the host confirmed each envelope (got %d)" % net.held_acks.size())
	net.release_acks(1)
	_check(ga.pending() == 1 and ga.confirmed.is_empty(), "S4 the confirmation of the older value leaves the newer one unconfirmed (pending %d, confirmed %s)" % [ga.pending(), ga.confirmed])
	net.release_acks(2)
	_check(ga.pending() == 0 and ga.confirmed == ["a"], "S4 its own confirmation drops it (pending %d, confirmed %s)" % [ga.pending(), ga.confirmed])


func _case_s5() -> void:
	print("-- S5 no time limit --")
	var net := _net(1)
	var ga := net.side("ga")
	ga.transport.down = true
	net.state("ga", "a", 1)
	net.intent("ga", 7)
	for _i in 12:
		net.advance(10000)
	_check(ga.pending() == 1 and ga.dropped.is_empty(), "S5 after two minutes the move is still kept (pending %d, dropped %s)" % [ga.pending(), ga.dropped])
	_rebuild(net, "ga")
	_check(net.host().moves_from("ga") == [["a", 1]], "S5 and it arrives (got %s)" % [net.host().moves_from("ga")])
	_check(net.host().intents.is_empty(), "S5 the event intent from the same outage expired, as before (got %s)" % [net.host().intents])


func _case_s6() -> void:
	print("-- S6 a new host epoch keeps the moves --")
	var net := _net(1)
	var ga := net.side("ga")
	ga.transport.down = true
	net.state("ga", "a", 1)
	net.intent("ga", 7)
	var host := net.host()
	var old_epoch := host.session.epoch
	host.session.stop("test-restart")
	host.session.evaluate(net.now)
	net.pump("s6-restart")
	ga.transport.down = false
	net.snapshot()
	net.advance(1000)
	net.advance(1000)
	_check(host.session.epoch != old_epoch and ga.session.active and ga.session.epoch == host.session.epoch, "S6 the guest joins the new epoch")
	_check(host.moves_from("ga") == [["a", 1]], "S6 the kept move reaches the new session (got %s)" % [host.moves_from("ga")])
	_check(ga.dropped.is_empty(), "S6 no state move is reported dropped (got %s)" % [ga.dropped])
	_check(host.intents.is_empty(), "S6 the held intent was dropped, as before (got %s)" % [host.intents])
	_check(host.reject_count("epoch-mismatch", "ga") == 0, "S6 the move is not sent stamped with the dead epoch (got %s)" % [host.rejects])
	_check(ga.pending() == 0, "S6 it is confirmed (pending %d)" % ga.pending())


func _case_s7() -> void:
	print("-- S7 a lost state envelope stays unconfirmed until the next resync --")
	var net := _net(1)
	var ga := net.side("ga")
	net.lose_states = 1
	net.state("ga", "a", 1)
	_check(net.host().moves_from("ga").is_empty() and ga.pending() == 1, "S7 the lost move is still unconfirmed (host %s, pending %d)" % [net.host().moves_from("ga"), ga.pending()])
	net.state("ga", "b", 1)
	_check(net.host().moves_from("ga") == [["b", 1]], "S7 the next move arrives (got %s)" % [net.host().moves_from("ga")])
	var state_gaps := 0
	for g in net.host().gaps:
		if g[0] == KIND_STATE:
			state_gaps += 1
	_check(state_gaps == 0, "S7 the hole is not reported as a sequence gap (got %s)" % [net.host().gaps])
	net.advance(5000)
	_check(ga.pending() == 1, "S7 nothing resends it on a timer (pending %d)" % ga.pending())
	var wire_before := net.wire.size()
	net.snapshot()
	_check(net.count_wire("ga", KIND_STATE, wire_before) == 0 and ga.replayed.is_empty(), "S7 an ordinary world is not a resync: nothing is replayed (sent %d, replayed %s)" % [net.count_wire("ga", KIND_STATE, wire_before), ga.replayed])
	_rebuild(net, "ga")
	_check(net.host().moves_from("ga") == [["b", 1], ["a", 1]], "S7 the resync sends it again (got %s)" % [net.host().moves_from("ga")])
	_check(ga.pending() == 0, "S7 and it is confirmed (pending %d)" % ga.pending())


func _case_s8() -> void:
	print("-- S8 cancel_state and cancel_all_state --")
	var net := _net(1)
	var ga := net.side("ga")
	ga.transport.down = true
	net.state("ga", "a", 1)
	net.state("ga", "b", 1)
	net.state("ga", "c", 1)
	var had: bool = ga.session.has_method("cancel_state") and bool(ga.session.call("cancel_state", "b"))
	var missing: bool = ga.session.has_method("cancel_state") and bool(ga.session.call("cancel_state", "zz"))
	_check(had and not missing, "S8 cancel_state says whether the key was held (got %s, %s)" % [had, missing])
	_check(ga.pending() == 2, "S8 one move is forgotten (pending %d)" % ga.pending())
	_rebuild(net, "ga")
	_check(net.host().moves_from("ga") == [["a", 1], ["c", 1]], "S8 the cancelled move is never sent (got %s)" % [net.host().moves_from("ga")])
	ga.transport.down = true
	net.state("ga", "d", 1)
	net.state("ga", "e", 1)
	if ga.session.has_method("cancel_all_state"):
		ga.session.call("cancel_all_state")
	_check(ga.pending() == 0, "S8 cancel_all_state forgets everything (pending %d)" % ga.pending())
	_rebuild(net, "ga")
	_check(net.host().moves_from("ga") == [["a", 1], ["c", 1]], "S8 none of them is sent (got %s)" % [net.host().moves_from("ga")])
	_check(ga.dropped.is_empty(), "S8 a cancel is the game's own choice and reports no drop (got %s)" % [ga.dropped])
	var r := net.state("ga", "f", 1)
	_check(r and net.host().moves_from("ga").back() == ["f", 1], "S8 the guest can still send afterwards")


func _case_s9() -> void:
	print("-- S9 what drops the moves --")
	# Leaving.
	var net := _net(1)
	var ga := net.side("ga")
	ga.transport.down = true
	net.state("ga", "a", 1)
	net.state("ga", "b", 1)
	ga.session.stop("left")
	_check(ga.pending() == 0 and ga.dropped == [[2, "left"]], "S9 leaving drops them and says so (pending %d, dropped %s)" % [ga.pending(), ga.dropped])
	ga.transport.down = false
	ga.session.evaluate(net.now)
	net.pump("s9-left")
	net.advance(1000)
	net.advance(1000)
	_check(net.host().moves_from("ga").is_empty(), "S9 nothing from before leaving is replayed (got %s)" % [net.host().moves_from("ga")])

	# Coming back without a slot.
	net = _net(1)
	ga = net.side("ga")
	net.host().auto_snapshot = false
	ga.transport.down = true
	net.state("ga", "a", 1)
	ga.transport.down = false
	var epoch := net.host().session.epoch
	ga.transport.deliver(CouchEnvelope.make(CouchEnvelope.KIND_HELLO, epoch, 900,
		{"role": "host", "slots": {"host": 0, "ga": 1}, "name": "HOST", "reconnect": true}), "host")
	ga.transport.reset_log()
	ga.transport.deliver(CouchEnvelope.make(CouchEnvelope.KIND_HELLO, epoch, 901,
		{"role": "host", "slots": {"host": 0}, "name": "HOST"}), "host")
	ga.transport.deliver(CouchEnvelope.make(CouchEnvelope.KIND_SNAPSHOT, epoch, 902, {"w": 3}), "host")
	_check(ga.dropped == [[1, "slot-lost"]], "S9 coming back as a spectator drops them as slot-lost (got %s)" % [ga.dropped])
	var sent := 0
	for s in ga.transport.sends:
		if s["kind"] == KIND_STATE:
			sent += 1
	_check(sent == 0 and not ga.send("b", 1), "S9 a spectator sends and keeps nothing (sent %d)" % sent)

	# The host was only away (the web leaves an away host out of the roster):
	# the session stops host-left, and the same host coming back gets the moves.
	net = _net(1)
	ga = net.side("ga")
	net.state("ga", "z", 0)
	ga.roster.set_players([_p("ga", "guest", 1)])
	ga.session.evaluate(net.now)
	_check(ga.stopped == ["host-left"], "S9 the guest's session stops host-left (got %s)" % [ga.stopped])
	var r_away := net.state("ga", "a", 1)
	_check(r_away and ga.pending() == 1 and ga.dropped.is_empty(), "S9 a move made while the host is away is kept (ok %s, pending %d, dropped %s)" % [r_away, ga.pending(), ga.dropped])
	ga.roster.set_players(net.players)
	ga.session.evaluate(net.now)
	net.pump("s9-back")
	net.advance(1000)
	net.advance(1000)
	_check(net.host().moves_from("ga") == [["z", 0], ["a", 1]], "S9 the same host coming back receives it (got %s)" % [net.host().moves_from("ga")])

	# A different host.
	net = _net(1)
	ga = net.side("ga")
	ga.transport.down = true
	net.state("ga", "a", 1)
	ga.roster.set_players([_p("ga", "guest", 1)])
	ga.session.evaluate(net.now)
	_check(ga.pending() == 1, "S9 host gone: still kept (pending %d)" % ga.pending())
	ga.roster.set_players([_p("other", "host", 0), _p("ga", "guest", 1)])
	ga.session.evaluate(net.now)
	_check(ga.pending() == 0 and ga.dropped == [[1, "host-changed"]], "S9 a different host drops them as host-changed (pending %d, dropped %s)" % [ga.pending(), ga.dropped])

	# The connection ended (CouchConnection calls this).
	net = _net(1)
	ga = net.side("ga")
	ga.transport.down = true
	net.state("ga", "a", 1)
	if ga.session.has_method("drop_unconfirmed_state"):
		ga.session.call("drop_unconfirmed_state", "connection-lost")
		ga.session.call("drop_unconfirmed_state", "connection-lost")
	_check(ga.pending() == 0 and ga.dropped == [[1, "connection-lost"]], "S9 drop_unconfirmed_state drops and reports once (pending %d, dropped %s)" % [ga.pending(), ga.dropped])
	_check(not ga.send("b", 1), "S9 and nothing more is kept for that connection")


func _case_s10() -> void:
	print("-- S10 the limit --")
	var net := _net(1, 2)
	var ga := net.side("ga")
	ga.transport.down = true
	var r1 := net.state("ga", "a", 1)
	var r2 := net.state("ga", "b", 1)
	var r3 := net.state("ga", "c", 1)
	var r4 := net.state("ga", "a", 2)
	_check(r1 and r2 and not r3, "S10 a full set refuses a new key (got %s %s %s)" % [r1, r2, r3])
	_check(r4 and ga.pending() == 2, "S10 and still takes a new value for a key it holds (got %s, pending %d)" % [r4, ga.pending()])
	_rebuild(net, "ga")
	_check(net.host().moves_from("ga") == [["b", 1], ["a", 2]], "S10 what was kept arrives (got %s)" % [net.host().moves_from("ga")])
	var r5 := net.state("ga", "c", 1)
	_check(r5, "S10 confirmed moves free their place")

	net = _net(1, 0)
	ga = net.side("ga")
	var r := net.state("ga", "a", 1)
	_check(not r and ga.pending() == 0 and net.count_wire("ga", KIND_STATE) == 0, "S10 a limit of 0 turns state moves off (got %s, pending %d)" % [r, ga.pending()])


func _case_s11() -> void:
	print("-- S11 who may send --")
	var net := _net(1, -1, true)
	var r_host := net.state("host", "a", 1)
	_check(not r_host and net.host().pending() == 0, "S11 a host's send_state is refused: it applies its own moves (got %s)" % r_host)
	var gb := net.side("gb")
	_check(gb.session.active and gb.session.local_slot == CouchSession.SLOT_SPECTATOR, "S11 gb is a spectator")
	var r_spec := net.state("gb", "a", 1)
	_check(not r_spec and gb.pending() == 0 and net.count_wire("gb", KIND_STATE) == 0, "S11 a spectator's move is refused and never sent (got %s)" % r_spec)

	var cold := _Net.new(_check)
	cold.boot([_p("host", "host", 0), _p("ga", "guest", 1)], _policy(1), false)
	var r_cold: bool = cold.side("ga").send("a", 1)
	_check(not r_cold and cold.side("ga").pending() == 0, "S11 before its first session a guest's move is refused (got %s)" % r_cold)


func _case_s12() -> void:
	print("-- S12 the host refuses a move before the guest's new hello --")
	var net := _net(1)
	var ga := net.side("ga")
	net.gap("host", "ga", "link-rebuild")   # the host knows; the guest doesn't yet
	net.state("ga", "a", 1)
	_check(net.host().moves_from("ga").is_empty(), "S12 the host's game does not receive it (got %s)" % [net.host().moves_from("ga")])
	_check(net.host().reject_count("handshake-required", "ga") == 1, "S12 it is refused as handshake-required (got %s)" % [net.host().rejects])
	_check(net.count_wire("host", KIND_STATE_ACK) == 0 and ga.pending() == 1, "S12 and not confirmed (acks %d, pending %d)" % [net.count_wire("host", KIND_STATE_ACK), ga.pending()])
	net.advance(1000)
	net.advance(1000)
	_check(net.host().moves_from("ga") == [["a", 1]], "S12 the resync delivers it (got %s)" % [net.host().moves_from("ga")])
	_check(ga.pending() == 0, "S12 and confirms it (pending %d)" % ga.pending())


func _case_s13() -> void:
	print("-- S13 a refused send with no reset goes out after the next world --")
	var net := _net(1)
	var ga := net.side("ga")
	ga.transport.refuse = true
	var r := net.state("ga", "a", 1)
	_check(r and ga.pending() == 1 and net.count_wire("ga", KIND_STATE) == 0, "S13 the refused move is kept (got %s, pending %d)" % [r, ga.pending()])
	net.snapshot()
	_check(net.host().moves_from("ga").is_empty() and ga.pending() == 1, "S13 still refused at the next world: kept (pending %d)" % ga.pending())
	ga.transport.refuse = false
	net.advance(5000)
	_check(net.host().moves_from("ga").is_empty(), "S13 nothing retries it on a timer")
	net.snapshot()
	_check(net.host().moves_from("ga") == [["a", 1]], "S13 the next world the guest accepts sends it (got %s)" % [net.host().moves_from("ga")])
	_check(ga.replayed.is_empty(), "S13 that is a first send, not a replay (got %s)" % [ga.replayed])
	_check(ga.pending() == 0, "S13 and it is confirmed (pending %d)" % ga.pending())


func _case_s14() -> void:
	print("-- S14 a large replay is split --")
	var net := _net(1)
	var ga := net.side("ga")
	ga.transport.down = true
	var expected: Array = []
	for i in 150:
		ga.send("k%d" % i, i)
		expected.append(["k%d" % i, i])
	var wire_before := net.wire.size()
	_rebuild(net, "ga")
	_check(net.host().moves_from("ga") == expected, "S14 all 150 arrive in order (got %d)" % net.host().moves_from("ga").size())
	var sizes: Array = []
	for i in range(wire_before, net.wire.size()):
		var w: Dictionary = net.wire[i]
		if w["from"] == "ga" and w["kind"] == KIND_STATE:
			sizes.append(((w["body"] as Dictionary).get("m", []) as Array).size())
	_check(sizes == [64, 64, 22], "S14 in envelopes of at most 64 moves (got %s)" % [sizes])
	_check(net.count_wire("host", KIND_STATE_ACK, wire_before) == 3 and ga.pending() == 0, "S14 one confirmation per envelope clears them all (acks %d, pending %d)" % [net.count_wire("host", KIND_STATE_ACK, wire_before), ga.pending()])


func _case_s15() -> void:
	print("-- S15 authorisation and malformed bodies --")
	var net := _net(1, -1, true)
	var host := net.host()
	var ga := net.side("ga")
	var epoch := host.session.epoch
	var gb_rejects := host.reject_count("unauthorized-sender", "gb")
	host.transport.deliver(CouchEnvelope.make(KIND_STATE, epoch, 50, {"n": 1, "m": [["a", 1]]}), "gb")
	_check(host.reject_count("unauthorized-sender", "gb") == gb_rejects + 1 and host.moves.is_empty(), "S15 a spectator's state move is rejected (got %s)" % [host.rejects])
	host.transport.deliver(CouchEnvelope.make(KIND_STATE_ACK, epoch, 51, {"n": [1]}), "ga")
	_check(host.reject_count("authority-kind-from-peer", "ga") == 1, "S15 a confirmation sent to the host is rejected (got %s)" % [host.rejects])
	ga.transport.deliver(CouchEnvelope.make(KIND_STATE, epoch, 60, {"n": 1, "m": [["a", 1]]}), "host")
	_check(ga.reject_count("participant-kind-at-peer", "host") == 1, "S15 a state move sent to a guest is rejected (got %s)" % [ga.rejects])
	net.hold_acks = true
	net.state("ga", "a", 1)
	ga.transport.deliver(CouchEnvelope.make(KIND_STATE_ACK, epoch, 61, {"n": [1]}), "gb")
	_check(ga.reject_count("unauthorized-sender", "gb") == 1 and ga.pending() == 1, "S15 a confirmation from another guest confirms nothing (rejects %s, pending %d)" % [ga.rejects, ga.pending()])
	net.hold_acks = false

	var bad := [
		{"m": [["a", 1]]},
		{"n": "x", "m": [["a", 1]]},
		{"n": 2, "m": "nope"},
		{"n": 2, "m": [["a"]]},
		{"n": 2, "m": [[7, 1]]},
		{"n": 2, "m": []},
	]
	var acks_before := net.count_wire("host", KIND_STATE_ACK)
	var moves_before := host.moves.size()
	var seq := 100
	for body in bad:
		seq += 1
		host.transport.deliver(CouchEnvelope.make(KIND_STATE, epoch, seq, body), "ga")
	net.pump("s15")
	_check(host.reject_count("malformed-state-body", "ga") == bad.size(), "S15 each malformed state body is rejected (got %d of %d: %s)" % [host.reject_count("malformed-state-body", "ga"), bad.size(), host.rejects])
	_check(host.moves.size() == moves_before and net.count_wire("host", KIND_STATE_ACK) == acks_before, "S15 and neither applied nor confirmed")
	# A malformed confirmation is ignored without an error.
	ga.transport.deliver(CouchEnvelope.make(KIND_STATE_ACK, epoch, 900, {"n": "x"}), "host")
	ga.transport.deliver(CouchEnvelope.make(KIND_STATE_ACK, epoch, 901, {}), "host")
	_check(ga.pending() == 1, "S15 a malformed confirmation confirms nothing (pending %d)" % ga.pending())
	# A move not sent yet carries no number; a confirmation naming 0 must not
	# be taken for it.
	ga.transport.refuse = true
	ga.send("unsent", 1)
	ga.transport.deliver(CouchEnvelope.make(KIND_STATE_ACK, epoch, 902, {"n": [0]}), "host")
	_check(ga.pending() == 2 and ga.reject_count("malformed-state-body", "host") == 3, "S15 a confirmation naming 0 is malformed and confirms nothing (pending %d, rejects %s)" % [ga.pending(), ga.rejects])


func _case_s16() -> void:
	print("-- S16 values are copies --")
	var net := _net(1)
	var ga := net.side("ga")
	ga.transport.down = true
	var value := {"letter": "A", "path": [1, 2]}
	ga.send("tile", value)
	value["letter"] = "Z"
	(value["path"] as Array).append(3)
	var view: Variant = ga.session.call("unconfirmed_state") if ga.session.has_method("unconfirmed_state") else null
	_check(view is Dictionary and (view as Dictionary).get("tile") == {"letter": "A", "path": [1, 2]}, "S16 the kept value is a copy of what was sent (got %s)" % [view])
	if view is Dictionary:
		(view as Dictionary)["tile"]["letter"] = "Q"
		(view as Dictionary).erase("tile")
	_check(ga.pending() == 1, "S16 changing the returned view changes nothing (pending %d)" % ga.pending())
	_rebuild(net, "ga")
	_check(net.host().moves_from("ga") == [["tile", {"letter": "A", "path": [1, 2]}]], "S16 the host receives the value as it was sent (got %s)" % [net.host().moves_from("ga")])


func _case_s17() -> void:
	print("-- S17 Steam's provider gap keeps and replays --")
	var net := _net(1)
	var ga := net.side("ga")
	net.gap("ga", "host", "steam:session-failed")
	_check(not ga.session.active, "S17 the guest's session is waiting on its link")
	var r := net.state("ga", "a", 1)
	_check(r and ga.pending() == 1, "S17 a move while waiting is kept (got %s, pending %d)" % [r, ga.pending()])
	net.gap("host", "ga", "steam:session-failed")
	net.advance(1000)
	net.advance(1000)
	_check(ga.session.active and net.host().moves_from("ga") == [["a", 1]], "S17 it arrives after the recovery (got %s)" % [net.host().moves_from("ga")])


func _case_s18() -> void:
	print("-- S18 a move made before the first world waits for it --")
	var net := _Net.new(_check)
	net.boot([_p("host", "host", 0), _p("ga", "guest", 1)], _policy(1), false)
	net.host().auto_snapshot = false
	for id in net.sides.keys():
		(net.sides[id] as _Side).session.evaluate(net.now)
	net.pump("s18-boot")
	net.advance(400)
	var ga := net.side("ga")
	_check(ga.session.active, "S18 the guest's session started, with no world yet")
	var r := net.state("ga", "a", 1)
	net.advance(400)   # well inside STATE_WORLD_WAIT_MS (S20)
	_check(r and ga.pending() == 1 and net.count_wire("ga", KIND_STATE) == 0, "S18 the move is kept, not sent (got %s, pending %d, sent %d)" % [r, ga.pending(), net.count_wire("ga", KIND_STATE)])
	net.snapshot()
	_check(net.host().moves_from("ga") == [["a", 1]], "S18 the first world releases it (got %s)" % [net.host().moves_from("ga")])
	_check(ga.replayed == [["a", 1]], "S18 and the game is told to put it back on the new world (got %s)" % [ga.replayed])


func _case_s19() -> void:
	print("-- S19 the connection and the driver --")
	var net := _net(1)
	var ga := net.side("ga")
	var connection := CouchConnection.new()
	connection.overlay_enabled = false
	connection.log_enabled = false
	connection.platform = "steam"
	connection.bind(ga.session, ga.roster)
	ga.transport.down = true
	net.state("ga", "a", 1)
	net.state("ga", "b", 1)
	connection.fail()
	_check(connection.state == CouchConnection.STATE_ENDED, "S19 the connection ended (state %s)" % connection.state)
	_check(ga.pending() == 0 and ga.dropped == [[2, connection.end_reason]], "S19 its end drops the moves with the end reason (pending %d, dropped %s, reason %s)" % [ga.pending(), ga.dropped, connection.end_reason])
	connection.free()

	var driver := CouchLobbySession.new()
	var missing: Array = []
	for name in ["send_state", "cancel_state", "cancel_all_state", "unconfirmed_state"]:
		if not driver.has_method(name):
			missing.append(name)
	for name in ["state_received", "state_confirmed", "state_replayed", "state_moves_dropped"]:
		if not driver.has_signal(name):
			missing.append(name)
	_check(missing.is_empty(), "S19 CouchLobbySession has the state calls and signals (missing %s)" % [missing])
	_check(not driver.send_state("a", 1) and driver.unconfirmed_state().is_empty() and not driver.cancel_state("a"), "S19 before start() they refuse quietly")
	driver.free()

	# The same wait, with a host that restarted before sending any world: the
	# new epoch's first frame is a snapshot, which reaches a guest that has not
	# joined the new session yet. The replay belongs to the world after its hello.
	net = _Net.new(_check)
	net.boot([_p("host", "host", 0), _p("ga", "guest", 1)], _policy(1), false)
	net.host().auto_snapshot = false
	for id in net.sides.keys():
		(net.sides[id] as _Side).session.evaluate(net.now)
	net.pump("s18b-boot")
	net.advance(1000)
	ga = net.side("ga")
	net.state("ga", "a", 1)
	ga.transport.down = true
	net.host().session.stop("test-restart")
	net.host().session.evaluate(net.now)
	net.pump("s18b-restart")
	ga.transport.down = false
	net.snapshot()
	_check(not ga.session.active and ga.replayed.is_empty(), "S18 a world that arrives before the guest has joined the new epoch replays nothing (active %s, replayed %s)" % [ga.session.active, ga.replayed])
	net.advance(1000)
	net.advance(1000)
	net.snapshot()
	_check(ga.replayed == [["a", 1]] and net.host().moves_from("ga") == [["a", 1]], "S18 the world after its hello replays it once (replayed %s, host %s)" % [ga.replayed, net.host().moves_from("ga")])


func _cold_net() -> _Net:
	var net := _Net.new(_check)
	net.boot([_p("host", "host", 0), _p("ga", "guest", 1)], _policy(1), false)
	net.host().auto_snapshot = false
	for id in net.sides.keys():
		(net.sides[id] as _Side).session.evaluate(net.now)
	net.pump("cold-boot")
	net.advance(500)
	return net


func _case_s20() -> void:
	print("-- S20 a world that never arrives --")
	var net := _cold_net()
	var ga := net.side("ga")
	_check(ga.session.active, "S20 the guest joined; its world was lost")
	net.state("ga", "a", 1)
	net.advance(1400)
	_check(net.count_wire("ga", KIND_STATE) == 0, "S20 under 2 s it still waits for the world")
	net.advance(200)
	_check(net.host().moves_from("ga") == [["a", 1]], "S20 after 2 s with no world the move goes anyway (got %s)" % [net.host().moves_from("ga")])
	_check(ga.replayed == [["a", 1]] and ga.pending() == 0, "S20 reported as replayed, then confirmed (replayed %s, pending %d)" % [ga.replayed, ga.pending()])
	var r := net.state("ga", "b", 1)
	_check(r and net.host().moves_from("ga") == [["a", 1], ["b", 1]], "S20 and later moves go at once (got %s)" % [net.host().moves_from("ga")])
	# After a link reset the session itself sends nothing until a world
	# arrives (intents and inputs wait too), so there the wait has no limit.
	ga.transport.down = true
	net.state("ga", "c", 1)
	ga.transport.down = false
	net.gap("host", "ga", "link-rebuild")
	net.advance(1000)
	net.advance(5000)
	_check(not (["c", 1] in ga.replayed), "S20 and is not reported as replayed before that world (got %s)" % [ga.replayed])
	_check(ga.session.active and net.host().moves_from("ga").size() == 2 and ga.pending() == 1, "S20 after a link reset the move waits for the world like everything else (host %s, pending %d)" % [net.host().moves_from("ga"), ga.pending()])
	net.snapshot()
	_check(net.host().moves_from("ga") == [["a", 1], ["b", 1], ["c", 1]], "S20 and goes when it comes (got %s)" % [net.host().moves_from("ga")])


func _case_s21() -> void:
	print("-- S21 size --")
	var net := _net(1)
	var ga := net.side("ga")
	var r_big := net.state("ga", "huge", "x".repeat(40000))
	_check(not r_big and ga.pending() == 0 and net.count_wire("ga", KIND_STATE) == 0, "S21 a move over the size limit is refused, not kept (got %s, pending %d)" % [r_big, ga.pending()])
	ga.transport.down = true
	var blob := "y".repeat(20000)
	for i in 10:
		ga.send("k%d" % i, blob)
	var wire_before := net.wire.size()
	_rebuild(net, "ga")
	var sizes: Array = []
	var biggest := 0
	for i in range(wire_before, net.wire.size()):
		var w: Dictionary = net.wire[i]
		if w["from"] == "ga" and w["kind"] == KIND_STATE:
			sizes.append(((w["body"] as Dictionary).get("m", []) as Array).size())
			biggest = maxi(biggest, var_to_bytes(w["body"]).size())
	_check(net.host().moves_from("ga").size() == 10 and ga.pending() == 0, "S21 all ten large moves arrive and are confirmed (got %d, pending %d)" % [net.host().moves_from("ga").size(), ga.pending()])
	_check(sizes.size() > 1 and biggest <= 70000, "S21 the replay is split by bytes (envelopes %s, biggest %d bytes)" % [sizes, biggest])


func _case_s22() -> void:
	print("-- S22 handlers that call back in --")
	var net := _net(1)
	var ga := net.side("ga")
	ga.transport.down = true
	net.state("ga", "a", 1)
	net.state("ga", "b", 1)
	net.state("ga", "c", 1)
	var seen: Array = []
	ga.session.connect("state_replayed", func(key: String, _value: Variant) -> void:
		seen.append(key)
		if key == "a":
			ga.session.call("cancel_state", "b")
			ga.session.call("send_state", "d", 4))
	_rebuild(net, "ga")
	_check(seen == ["a", "c"], "S22 a move cancelled from the handler is not replayed (got %s)" % [seen])
	_check(net.host().moves_from("ga") == [["a", 1], ["c", 1], ["d", 4]], "S22 a move sent from the handler follows the replay, once (got %s)" % [net.host().moves_from("ga")])
	_check(ga.pending() == 0, "S22 all confirmed (pending %d)" % ga.pending())

	net = _net(1)
	ga = net.side("ga")
	var chained := [false]
	ga.session.connect("state_confirmed", func(key: String) -> void:
		if key == "a" and not chained[0]:
			chained[0] = true
			ga.session.call("send_state", "a", 2)
			ga.session.call("cancel_state", "b"))
	ga.transport.down = true
	net.state("ga", "a", 1)
	net.state("ga", "b", 1)
	_rebuild(net, "ga")
	_check(net.host().moves_from("ga") == [["a", 1], ["b", 1], ["a", 2]], "S22 a key set again from its own confirmation is sent again (got %s)" % [net.host().moves_from("ga")])
	_check(ga.pending() == 0 and ga.confirmed == ["a", "a"], "S22 and the set ends empty without an error (pending %d, confirmed %s)" % [ga.pending(), ga.confirmed])

	net = _net(1)
	ga = net.side("ga")
	var host := net.host()
	host.session.connect("state_received", func(_key: String, _value: Variant, _sender: String) -> void:
		host.session.stop("left"))
	ga.transport.down = true
	net.state("ga", "a", 1)
	net.state("ga", "b", 1)
	ga.transport.down = false
	ga.transport.deliver(CouchEnvelope.make(CouchEnvelope.KIND_SNAPSHOT, host.session.epoch, 500, {"w": 9}), "host")
	net.pump("s22-stop")
	_check(host.moves.size() == 1, "S22 a host that stops in its handler receives no more moves from that message (got %s)" % [host.moves])
	_check(net.count_wire("host", KIND_STATE_ACK) == 0, "S22 and confirms nothing")


func _case_s23() -> void:
	print("-- S23 a replay refused halfway --")
	var net := _net(1)
	var ga := net.side("ga")
	ga.transport.down = true
	var expected: Array = []
	for i in 150:
		ga.send("k%d" % i, i)
		expected.append(["k%d" % i, i])
	ga.transport.accept_states = 1
	_rebuild(net, "ga")
	_check(net.host().moves_from("ga").size() == 64 and ga.pending() == 86, "S23 the first envelope went and was confirmed, the rest are kept (host %d, pending %d)" % [net.host().moves_from("ga").size(), ga.pending()])
	ga.transport.accept_states = -1
	net.snapshot()
	_check(net.host().moves_from("ga") == expected and ga.pending() == 0, "S23 the next world sends the rest, in order, once each (host %d, pending %d)" % [net.host().moves_from("ga").size(), ga.pending()])
	_check(ga.replayed.size() == 150, "S23 and they are not reported as replayed a second time (got %d)" % ga.replayed.size())

	# One refusal in the middle: nothing after it may go ahead of it.
	net = _net(1)
	ga = net.side("ga")
	ga.transport.down = true
	for i in 150:
		ga.send("k%d" % i, i)
	ga.transport.refuse_state_in = 1
	_rebuild(net, "ga")
	_check(net.host().moves_from("ga").size() == 64 and ga.pending() == 86, "S23 a refusal stops the replay there (host %d, pending %d)" % [net.host().moves_from("ga").size(), ga.pending()])
	net.snapshot()
	_check(net.host().moves_from("ga") == expected and ga.pending() == 0, "S23 and the next world carries on from it, in order (host %d, pending %d)" % [net.host().moves_from("ga").size(), ga.pending()])


func _case_s24() -> void:
	print("-- S24 a confirmation from before a replay --")
	var net := _net(1)
	var ga := net.side("ga")
	net.hold_acks = true
	net.state("ga", "a", 1)               # move number 1, its confirmation held
	net.state("ga", "b", 1)               # move number 2, its confirmation held
	_rebuild(net, "ga")                   # replayed: a and b travel again as number 3
	_check(net.host().moves_from("ga") == [["a", 1], ["b", 1], ["a", 1], ["b", 1]], "S24 both are sent again (got %s)" % [net.host().moves_from("ga")])
	net.release_acks(1)
	net.release_acks(2)
	_check(ga.pending() == 2 and ga.confirmed.is_empty(), "S24 the old numbers confirm nothing (pending %d, confirmed %s)" % [ga.pending(), ga.confirmed])
	net.release_acks()
	_check(ga.pending() == 0 and ga.confirmed == ["a", "b"], "S24 the replay's own confirmation does (pending %d, confirmed %s)" % [ga.pending(), ga.confirmed])


func _case_s25() -> void:
	print("-- S25 other kept stops, and a guest that becomes host --")
	# The lobby goes away and comes back.
	var net := _net(1)
	var ga := net.side("ga")
	ga.transport.down = true
	net.state("ga", "a", 1)
	ga.roster.is_available = false
	ga.session.evaluate(net.now)
	_check(ga.stopped == ["lobby-unavailable"] and ga.pending() == 1 and ga.dropped.is_empty(), "S25 lobby-unavailable keeps the moves (stopped %s, pending %d)" % [ga.stopped, ga.pending()])
	ga.roster.is_available = true
	ga.transport.down = false
	ga.session.evaluate(net.now)
	net.pump("s25-lobby")
	net.gap("host", "ga", "peer-reconnected")
	net.advance(1000)
	net.advance(1000)
	_check(net.host().moves_from("ga") == [["a", 1]], "S25 and they arrive when it is back (got %s)" % [net.host().moves_from("ga")])

	# The roster shrinks around a guest whose host is still listed.
	net = _net(1)
	ga = net.side("ga")
	ga.transport.down = true
	net.state("ga", "a", 1)
	ga.roster.set_players([_p("host", "host", 0)])
	ga.session.evaluate(net.now)
	_check(ga.stopped == ["roster-too-small"] and ga.pending() == 1, "S25 roster-too-small keeps the moves (stopped %s, pending %d)" % [ga.stopped, ga.pending()])

	# The guest becomes the host: its kept moves were for another host's game.
	net = _net(1)
	ga = net.side("ga")
	ga.transport.down = true
	net.state("ga", "a", 1)
	ga.roster.set_players([_p("ga", "guest", 1)])
	ga.session.evaluate(net.now)
	_check(ga.pending() == 1, "S25 host gone: kept (pending %d)" % ga.pending())
	ga.roster.set_players([_p("ga", "host", 0), _p("gz", "guest", 1)])
	ga.session.evaluate(net.now)
	_check(ga.pending() == 0 and ga.dropped == [[1, "role-changed"]], "S25 becoming the host drops them as role-changed (pending %d, dropped %s)" % [ga.pending(), ga.dropped])
	_check(not ga.send("b", 1), "S25 and a host keeps nothing")


func _case_s26() -> void:
	print("-- S26 the receive limits --")
	var net := _net(1)
	var host := net.host()
	var epoch := host.session.epoch
	var at_limit: Array = []
	for i in 256:
		at_limit.append(["k%d" % i, i])
	host.transport.deliver(CouchEnvelope.make(KIND_STATE, epoch, 10, {"n": 10, "m": at_limit}), "ga")
	_check(host.moves.size() == 256, "S26 256 moves in one envelope are accepted (got %d)" % host.moves.size())
	var over: Array = at_limit.duplicate()
	over.append(["one-more", 1])
	host.transport.deliver(CouchEnvelope.make(KIND_STATE, epoch, 11, {"n": 11, "m": over}), "ga")
	_check(host.moves.size() == 256 and host.reject_count("malformed-state-body", "ga") == 1, "S26 257 are rejected (got %d, rejects %s)" % [host.moves.size(), host.rejects])
	var ga := net.side("ga")
	var numbers: Array = []
	for i in 257:
		numbers.append(i + 1)
	ga.transport.deliver(CouchEnvelope.make(KIND_STATE_ACK, epoch, 700, {"n": numbers}), "host")
	_check(ga.reject_count("malformed-state-body", "host") == 1, "S26 a confirmation naming 257 numbers is rejected (got %s)" % [ga.rejects])
