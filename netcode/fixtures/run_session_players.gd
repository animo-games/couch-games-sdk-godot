## Headless gate for N input players in CouchSession (max_input_players) --
## gate G13.
##
##   godot --headless --script res://addons/couch-games-sdk/netcode/fixtures/run_session_players.gd
##
## What this proves. CouchSession has two modes, chosen ONCE at construction by
## CouchSessionPolicy.max_input_players. LEGACY (== 1, the default, and what a
## two-argument `CouchSession.new(roster, transport)` gets) pins exactly one
## guest for the life of the session: slot 1 to the pick, -1 to every other
## guest, a roster change that loses the pin stops the session
## ("authorized-peer-left"), a spectator's hello is rejected as
## unauthorized-sender, and no player_joined/player_left ever fires. MULTI
## (> 1) makes the host's slots map the authority for who may send: the first N
## guests, in (controller_slot asc, user_id asc) order, get slots 1..N; a guest
## that leaves frees its slot WITHOUT stopping the session or changing the
## epoch; a newcomer or a waiting spectator takes the lowest free slot; every
## slot change is announced to the host's game through player_joined /
## player_left and to the affected guest through local_slot_changed.
##
## Case L1 is the LEGACY spec: it must stay green on today's code and after the
## change, because "bit-for-bit unchanged" is the promise. Cases M1-M13 are the
## multi-mode contract. M1-M10 were written first (gate-first) against inert
## stubs; M11-M13 were added after mutation testing left three mutations green
## (unsorted departures, no tracker pre-seed on a mid-session grant, an
## unconditional re-seed that erases a spectator's hello history).
##
## Cases R1-R3 are the reconnect foundations of the standard connection plan
## (docs/plans/standard-connection-design.md, step 2), in both modes. R1: a
## guest whose host leaves a two-player lobby stops "host-left", not the
## generic "roster-too-small". R2: a guest whose PROCESS restarts while the
## roster still holds it (a refresh inside the platform's hold window) is
## heard from its first message, although its counters restart at 1 below the
## host's high-water marks. The host learns of the restart the way a real
## transport reports it, a link-reset gap ("peer-rejoined"), which may land
## before or after the new process's first hello. R3: a link-reset gap at the host (peer-reconnected,
## peer-rejoined, link-rebuild) makes the host demand a fresh hello and
## baseline from that guest, on every backend rather than only Steam; a
## diagnostic gap, and any gap seen only by a guest, changes nothing.
##
## Cases Q1-Q4 are a guest who left the game but stayed in the room (platform
## decision 0078; SDK connection contract, section 4 rule 3): its row read
## "playing" and then reads "lobby" for CouchLeftGame.SETTLE_MS. To the session
## it has left, exactly as if its row had gone: Q1 multi mode frees its slot to
## a waiting spectator; Q2 legacy stops "authorized-peer-left" and pins the
## next guest; Q3 a reload's moment of "lobby", away ("disconnected") and a row
## that never read "playing" change nothing; Q4 reading "playing" again is an
## arrival, and a host whose row reads off the game is left to the platform.
## Q5 the two-member room: legacy stops "authorized-peer-left", multi stops
## "roster-too-small", drop-in keeps the host's session; a leaver still in the
## room gets no more reconnect hellos. Q6 a roster whose rows carry no `role`
## (the roster contract only promises get_host()): the session still knows the
## host's row, so a guest doesn't stop "host-left" when the host's row reads
## "lobby", and a guest's row still settles at the host.
##
## Cases S1-S5: only a guest holds a slot, and the host stays the host. S1 a
## player the roster keeps but gives no role loses its slot: legacy stops
## "authorized-peer-left" and pins the next guest, multi frees it without a
## stop. S2 the guest reads that off its own roster, when the host says nothing
## too: a late hello doesn't give the slot back, nor does being listed again
## until the host's next hello, which it asks for. S3 a host whose role is given
## to nobody stays the host; "role-changed" when another player holds it. S4
## hello_again() and send_snapshot_to(). S5 CouchSessionPolicy.is_world: held
## intents and state moves wait for a world, other snapshots are delivered.
##
## HARNESS. Entirely synchronous: no WebRTC, no await, no real clock. Each
## participant (`_Side`) is a CouchScriptedRoster + CouchScriptedTransport + a
## real CouchSession, with every signal recorded in order. `_Net` wires them
## into a star: the host's "broadcast" is delivered to every other side with the
## host as sender, "peer:<id>" to that side, and a guest's "authority" send to
## the host with the guest as sender. The scripted transport logs a send's
## fields separately, so the pump rebuilds each envelope with
## CouchEnvelope.make and delivers it raw -- no codec in the way. `pump()`
## loops until no side has a pending send, with an iteration cap whose breach
## is itself a FAIL. A leaver is simply dropped from routing; a newcomer is a
## fresh side (a fresh session, so its sequence numbers restart at 1, exactly
## like a real rejoin).
##
## VIRTUAL CLOCK. The host rate-limits hello replies per sender
## (HELLO_STATE_REQUEST_MIN_INTERVAL_MS = 250) and a not-yet-active guest
## re-sends its hello every HELLO_RETRY_MS = 500 from poll(). `_Net.now` is a
## file-wide virtual clock and `advance(ms)` poll()s every side then pumps; the
## cases advance a full second between phases so neither timer can make a
## result depend on how fast the harness happened to run.
##
## Every assertion is on an OBSERVED EFFECT: a recorded signal, an envelope the
## host actually received, a host-side `rejected`. The send gate is never
## proven by a send's return value alone: where one is checked it is paired
## with an INJECTED envelope at the host (the host gate is what actually
## protects the game, the guest's gate only saves bandwidth) and with the
## host's input_received count not moving.
##
## LOAD-BEARING GOTCHA: SceneTree.quit(code) only SCHEDULES termination; it
## does not return. `return` follows the one quit(...) in this file.
extends SceneTree

const PUMP_CAP := 200
const INJECT_SEQ_BASE := 1000

var failures := 0
var _checks := 0


func _init() -> void:
	_run.call_deferred()


func _check(condition: bool, message: String) -> void:
	_checks += 1
	if condition:
		print("  PASS: " + message)
	else:
		failures += 1
		printerr("  FAIL: " + message)


static func _p(id: String, role: String, controller_slot: int) -> Dictionary:
	return {"userId": id, "username": id.to_upper(), "role": role, "controllerSlot": controller_slot}


## One participant: roster + transport doubles, a real session, and ordered
## recordings of everything the session emitted.
class _Side extends RefCounted:
	var id: String
	var roster: CouchScriptedRoster
	var transport: CouchScriptedTransport
	var session: CouchSession
	var events: Array = []        # ordered strings: started / stopped:<r> / joined:<id>:<s> / left:<id>:<s> / slot:<old>:<new>
	var started: Array = []       # {epoch, is_host, slot, peer}
	var stopped: Array = []       # reason strings
	var joined: Array = []        # {id, slot}
	var left: Array = []          # {id, slot}
	var slot_changes: Array = []  # {old, new}
	var inputs: Array = []        # {sender, body}
	var rejects: Array = []       # {reason, sender}
	var hellos: Array = []        # sender ids (host hello_received)

	func _init(p_id: String, players: Array, policy_n: int, drop_in: bool = false, roleless: bool = false) -> void:
		id = p_id
		roster = _RolelessRoster.new(p_id, players) if roleless else CouchScriptedRoster.new(p_id, players)
		transport = CouchScriptedTransport.new()
		if policy_n <= 0:
			session = CouchSession.new(roster, transport)   # legacy: two args, no policy
		else:
			var policy := CouchSessionPolicy.new()
			policy.max_input_players = policy_n
			policy.drop_in = drop_in
			session = CouchSession.new(roster, transport, policy)
		session.session_started.connect(func(epoch: int, is_host: bool, slot: int, peer: String, _name: String):
			events.append("started")
			started.append({"epoch": epoch, "is_host": is_host, "slot": slot, "peer": peer})
		)
		session.session_stopped.connect(func(reason: String):
			events.append("stopped:" + reason)
			stopped.append(reason)
		)
		session.input_received.connect(func(body: Dictionary, sender: String):
			inputs.append({"sender": sender, "body": body})
		)
		session.rejected.connect(func(reason: String, sender: String):
			rejects.append({"reason": reason, "sender": sender})
		)
		session.hello_received.connect(func(sender: String):
			hellos.append(sender)
		)
		# Signals that do not exist yet (gate-first) must not break parsing of the
		# gate; the session declares them as inert API, so connecting is safe.
		session.player_joined.connect(func(peer: String, slot: int):
			events.append("joined:%s:%d" % [peer, slot])
			joined.append({"id": peer, "slot": slot})
		)
		session.player_left.connect(func(peer: String, slot: int):
			events.append("left:%s:%d" % [peer, slot])
			left.append({"id": peer, "slot": slot})
		)
		session.local_slot_changed.connect(func(old_slot: int, new_slot: int):
			events.append("slot:%d:%d" % [old_slot, new_slot])
			slot_changes.append({"old": old_slot, "new": new_slot})
		)

	func inputs_from(sender: String) -> int:
		var n := 0
		for entry in inputs:
			if entry["sender"] == sender:
				n += 1
		return n

	func rejects_of(sender: String, reason: String = "") -> int:
		var n := 0
		for entry in rejects:
			if entry["sender"] == sender and (reason.is_empty() or entry["reason"] == reason):
				n += 1
		return n


## A roster that keeps who is host to itself: its rows carry no `role`, and
## only get_host() / get_guests() / is_host() say who is who.
class _RolelessRoster extends CouchScriptedRoster:
	func get_players() -> Array:
		return super.get_players().map(func(row): return _strip(row))

	func get_me() -> Variant:
		return _strip(super.get_me())

	func get_host() -> Variant:
		return _strip(super.get_host())

	func get_guests() -> Array:
		return super.get_guests().map(func(row): return _strip(row))

	func is_host() -> bool:
		var me: Variant = _find(_local_user_id)
		return me != null and (me as Dictionary).get("role", "") == "host"

	static func _strip(row: Variant) -> Variant:
		if row == null:
			return null
		var out: Dictionary = (row as Dictionary).duplicate()
		out.erase("role")
		return out


## The star: sides keyed by id, the host first. `wire` logs every routed
## envelope so a case can assert on what the host actually broadcast.
class _Net extends RefCounted:
	var sides: Dictionary = {}
	var host_id: String = ""
	var policy_n: int
	var drop_in: bool = false     # CouchSessionPolicy.drop_in for every side built after it is set
	var roleless: bool = false    # every side built after it is set reads rows with no `role`
	var now: int = 1000
	var wire: Array = []          # {from, to, env}
	var players: Array = []       # the roster every side currently sees
	var _inject_seq: Dictionary = {}
	var _check_cb: Callable

	func _init(p_policy_n: int, check_cb: Callable) -> void:
		policy_n = p_policy_n
		_check_cb = check_cb

	func side(id: String) -> _Side:
		return sides[id]

	func host() -> _Side:
		return sides[host_id]

	## Build one side per player (host first so it evaluates first), evaluate
	## everyone, and pump the handshake to quiescence.
	func boot(p_players: Array) -> void:
		players = p_players
		for player in players:
			if player["role"] == "host":
				host_id = player["userId"]
				sides[host_id] = _Side.new(host_id, players, policy_n, drop_in, roleless)
		for player in players:
			if player["role"] != "host":
				sides[player["userId"]] = _Side.new(player["userId"], players, policy_n, drop_in, roleless)
		_evaluate_all()
		pump("boot")

	## Like boot(), but every GUEST evaluates (and sends its first hello) and the
	## hellos are pumped to the not-yet-engaged host BEFORE the host evaluates.
	## The host session drops envelopes while unengaged, so those hellos are lost.
	func boot_guests_first(p_players: Array) -> void:
		players = p_players
		for player in players:
			if player["role"] == "host":
				host_id = player["userId"]
				sides[host_id] = _Side.new(host_id, players, policy_n, drop_in, roleless)
		for player in players:
			if player["role"] != "host":
				sides[player["userId"]] = _Side.new(player["userId"], players, policy_n, drop_in, roleless)
		for id in sides.keys():
			if id != host_id:
				(sides[id] as _Side).session.evaluate(now)
		pump("boot_guests_first/guests")
		host().session.evaluate(now)
		pump("boot_guests_first/host")

	## Set every remaining side's roster, evaluate each, pump.
	func set_roster(p_players: Array) -> void:
		players = p_players
		for id in sides.keys():
			(sides[id] as _Side).roster.set_players(players)
		_evaluate_all()
		pump("set_roster")

	## A newcomer is a fresh side (fresh session, seqs from 1).
	func join(id: String, p_players: Array) -> void:
		sides[id] = _Side.new(id, p_players, policy_n, drop_in)
		set_roster(p_players)

	## A leaver is dropped from routing; its session is just discarded.
	func leave(id: String, remaining_players: Array) -> void:
		sides.erase(id)
		set_roster(remaining_players)

	## The process behind `id` restarts while the roster keeps it (a refresh
	## inside the hold window): a fresh side replaces the old one, its counters
	## restart at 1, and nobody else sees a roster change.
	func restart(id: String) -> void:
		sides[id] = _Side.new(id, players, policy_n, drop_in)
		(sides[id] as _Side).session.evaluate(now)
		pump("restart")

	## Fire a transport_gap on `at`'s transport about `peer`, without pumping:
	## the session must act on the gap itself, not on traffic.
	func gap(at: String, peer: String, reason: String) -> void:
		(sides[at] as _Side).transport.emit_transport_gap(peer, reason)

	func advance(ms: int) -> void:
		now += ms
		for id in sides.keys():
			(sides[id] as _Side).session.poll(now)
		pump("advance")

	## Send an input from a guest session, pump, and return send_input's result
	## (callers pair it with an observed effect).
	func guest_input(id: String, tag: String) -> bool:
		var accepted: bool = (sides[id] as _Side).session.send_input({"t": tag})
		pump("guest_input")
		return accepted

	## Deliver a raw envelope at the HOST as if `sender` sent it, stamped with
	## the host's own epoch so only the sender gate (not the epoch gate) decides.
	func inject(kind: String, sender: String, body: Dictionary = {}) -> void:
		var seq := int(_inject_seq.get(sender, INJECT_SEQ_BASE)) + 1
		_inject_seq[sender] = seq
		var epoch := host().session.epoch
		if kind == CouchEnvelope.KIND_HELLO:
			epoch = CouchEnvelope.UNKNOWN_EPOCH
		host().transport.deliver(CouchEnvelope.make(kind, epoch, seq, body), sender)
		pump("inject")

	func _evaluate_all() -> void:
		for id in sides.keys():
			(sides[id] as _Side).session.evaluate(now)

	## Route logged sends until no side has anything pending. Failing to settle
	## within PUMP_CAP rounds is itself a FAIL.
	func pump(where: String) -> void:
		for _round in PUMP_CAP:
			var moved := 0
			for id in sides.keys():
				var origin: _Side = sides[id]
				var batch: Array = origin.transport.sends.duplicate()
				origin.transport.reset_log()
				for entry in batch:
					moved += 1
					var env := CouchEnvelope.make(
						str(entry["kind"]), int(entry["epoch"]), int(entry["seq"]), entry["body"]
					)
					var to := str(entry["to"])
					wire.append({"from": origin.id, "to": to, "env": env})
					_route(origin, to, env)
			if moved == 0:
				return
		_check_cb.call(false, "pump(%s) settles within %d rounds" % [where, PUMP_CAP])

	func _route(origin: _Side, to: String, env: Dictionary) -> void:
		if to == "broadcast":
			for id in sides.keys():
				if id != origin.id:
					(sides[id] as _Side).transport.deliver(env, origin.id)
		elif to == "authority":
			if sides.has(host_id):
				(sides[host_id] as _Side).transport.deliver(env, origin.id)
		elif to.begins_with("peer:"):
			var target := to.substr(5)
			if sides.has(target):
				(sides[target] as _Side).transport.deliver(env, origin.id)


func _run() -> void:
	_case_l1()
	_case_m1()
	_case_m2()
	_case_m3()
	_case_m4()
	_case_m5()
	_case_m6()
	_case_m7()
	_case_m8()
	_case_m9()
	_case_m10()
	_case_m11()
	_case_m12()
	_case_m13()
	_case_r1()
	_case_r2()
	_case_r3()
	_case_q1()
	_case_q2()
	_case_q3()
	_case_q4()
	_case_q5()
	_case_q6()
	_case_s1()
	_case_s2()
	_case_s3()
	_case_s4()
	_case_s5()
	_case_s6()

	print("")
	if failures > 0:
		printerr("COUCH_SESSION_PLAYERS_FAILED: %d check(s)" % failures)
	else:
		print("COUCH_SESSION_PLAYERS_OK: %d check(s)" % _checks)
	quit(failures)
	return


func _net(n: int) -> _Net:
	return _Net.new(n, _check)


## Hello broadcasts the host put on the wire at or after wire index `from`.
func _host_hellos(net: _Net, from: int) -> Array:
	var out: Array = []
	for i in range(from, net.wire.size()):
		var w: Dictionary = net.wire[i]
		if w["from"] == net.host_id and w["to"] == "broadcast" and w["env"]["kind"] == CouchEnvelope.KIND_HELLO:
			out.append(w["env"])
	return out


func _slice(events: Array, from: int) -> Array:
	return events.slice(from)


# --- L1: legacy default policy ---------------------------------------------------


func _case_l1() -> void:
	print("L1: legacy (default policy), one pinned guest")
	var h := _p("h", "host", 0)
	var players := [h, _p("g1", "guest", 1), _p("g2", "guest", 2)]
	var net := _net(0)
	net.boot(players)
	net.advance(1000)
	var host := net.host()
	var g1 := net.side("g1")
	var g2 := net.side("g2")

	_check(host.session.active and host.session.epoch != CouchEnvelope.UNKNOWN_EPOCH, "L1: host active with a minted epoch")
	_check(host.started.size() == 1 and host.started[0]["peer"] == "g1", "L1: host session_started names g1 as the peer")
	_check(g1.session.active and g1.session.local_slot == 1, "L1: g1 active at slot 1")
	# A legacy spectator IS active: it adopts the host's mint-time broadcast hello,
	# which carries the slots map with its own entry at -1. Its slot is what matters.
	_check(g2.session.local_slot == -1, "L1: g2 holds slot -1 (spectator)")
	_check(
		host.session.slots == {"h": 0, "g1": 1, "g2": -1},
		"L1: host slots map is {h:0, g1:1, g2:-1}"
	)
	_check(host.rejects_of("g2", "unauthorized-sender") >= 1, "L1: g2's own hello was rejected unauthorized-sender at the host")
	_check(host.joined.is_empty() and host.left.is_empty() and g1.joined.is_empty() and g2.joined.is_empty(), "L1: no player_joined/player_left fires anywhere in legacy mode")

	net.guest_input("g1", "a")
	_check(host.inputs_from("g1") == 1, "L1: g1's input reached the host input_received from g1")

	var rejects_before := host.rejects_of("g2", "unauthorized-sender")
	var accepted := net.guest_input("g2", "x")
	_check(not accepted, "L1: g2.send_input returns false")
	net.inject(CouchEnvelope.KIND_INPUT, "g2", {"t": "x"})
	_check(host.rejects_of("g2", "unauthorized-sender") == rejects_before + 1, "L1: an injected input from g2 is rejected unauthorized-sender at the host")
	_check(host.inputs_from("g2") == 0, "L1: the host never saw an input from g2")

	var old_epoch := host.session.epoch
	var mark := host.events.size()
	net.advance(1000)
	net.leave("g1", [h, _p("g2", "guest", 2)])
	var tail := _slice(host.events, mark)
	_check(tail == ["stopped:authorized-peer-left", "started"], "L1: g1 leaving -> host session_stopped(authorized-peer-left) then a new session_started")
	_check(host.started.size() == 2 and host.started[1]["epoch"] != old_epoch and host.started[1]["peer"] == "g2", "L1: the new session has a NEW epoch and peer g2")
	net.advance(1000)
	_check(g2.session.active and g2.session.local_slot == 1, "L1: g2 becomes active at slot 1 in the new session")
	_check(host.joined.is_empty(), "L1: still no player_joined after the restart")


# --- M1: N=3, two guests ----------------------------------------------------------


func _case_m1() -> void:
	print("M1: multi N=3, two guests get slots 1 and 2")
	var players := [_p("h", "host", 0), _p("g1", "guest", 1), _p("g2", "guest", 2)]
	var net := _net(3)
	net.boot(players)
	net.advance(1000)
	var host := net.host()
	var g1 := net.side("g1")
	var g2 := net.side("g2")

	_check(host.events == ["started", "joined:g1:1", "joined:g2:2"], "M1: host emits session_started then player_joined(g1,1), player_joined(g2,2) in order")
	_check(g1.session.active and g1.session.local_slot == 1, "M1: g1 active at local_slot 1")
	_check(g2.session.active and g2.session.local_slot == 2, "M1: g2 active at local_slot 2")
	net.guest_input("g1", "a")
	net.guest_input("g2", "b")
	_check(host.inputs_from("g1") == 1 and host.inputs_from("g2") == 1, "M1: both guests' inputs reach the host with the right sender")
	_check(host.session.slots == {"h": 0, "g1": 1, "g2": 2}, "M1: host slots == {h:0, g1:1, g2:2}")
	_check(host.session.max_input_players == 3, "M1: max_input_players getter reports 3")


# --- M2: ordering -----------------------------------------------------------------


func _case_m2() -> void:
	print("M2: slots follow (controllerSlot asc, user_id asc)")
	# Roster order is deliberately scrambled; amy and zed tie on controllerSlot 1.
	var players := [_p("h", "host", 0), _p("zed", "guest", 1), _p("amy", "guest", 1), _p("bob", "guest", 0)]
	var net := _net(3)
	net.boot(players)
	net.advance(1000)
	_check(
		net.host().session.slots == {"h": 0, "bob": 1, "amy": 2, "zed": 3},
		"M2: N=3 slots are bob:1 (cs 0), amy:2, zed:3 (cs tie -> user_id)"
	)
	_check(
		net.host().events == ["started", "joined:bob:1", "joined:amy:2", "joined:zed:3"],
		"M2: player_joined fires in ascending slot order"
	)
	var net2 := _net(2)
	net2.boot(players)
	net2.advance(1000)
	_check(
		net2.host().session.slots == {"h": 0, "bob": 1, "amy": 2, "zed": -1},
		"M2: N=2 cuts off the worst-ordered guest (zed) as a spectator"
	)


# --- M3: leave ----------------------------------------------------------------------


func _case_m3() -> void:
	print("M3: a slot holder leaves without stopping the session")
	var h := _p("h", "host", 0)
	var g2p := _p("g2", "guest", 2)
	var net := _net(3)
	net.boot([h, _p("g1", "guest", 1), g2p])
	net.advance(1000)
	var host := net.host()
	var g2 := net.side("g2")
	var epoch := host.session.epoch
	var host_mark := host.events.size()
	var g2_mark := g2.events.size()
	var wire_mark := net.wire.size()

	net.leave("g1", [h, g2p])
	net.advance(1000)

	_check(_slice(host.events, host_mark) == ["left:g1:1"], "M3: host emits exactly player_left(g1,1) -- no session_stopped")
	_check(host.stopped.is_empty() and g2.stopped.is_empty(), "M3: no session_stopped on host or g2")
	_check(host.session.epoch == epoch and g2.session.epoch == epoch, "M3: epoch unchanged on host and g2")
	_check(_slice(g2.events, g2_mark).is_empty() and g2.session.local_slot == 2, "M3: g2 still at slot 2 and saw no events")
	var before := host.inputs_from("g2")
	net.guest_input("g2", "after")
	_check(host.inputs_from("g2") == before + 1, "M3: g2's next input is received by the host")
	var hellos := _host_hellos(net, wire_mark)
	var ok := not hellos.is_empty()
	for env in hellos:
		var s: Dictionary = env["body"].get("slots", {})
		ok = ok and not s.has("g1") and int(s.get("g2", -9)) == 2
	_check(ok, "M3: host broadcast a hello whose slots no longer contain g1")


# --- M4: join -----------------------------------------------------------------------


func _case_m4() -> void:
	print("M4: a newcomer takes the lowest free slot")
	var h := _p("h", "host", 0)
	var g2p := _p("g2", "guest", 2)
	var g3p := _p("g3", "guest", 3)
	var net := _net(3)
	net.boot([h, _p("g1", "guest", 1), g2p])
	net.advance(1000)
	net.leave("g1", [h, g2p])
	net.advance(1000)
	var host := net.host()
	var g2 := net.side("g2")
	var epoch := host.session.epoch
	var host_mark := host.events.size()
	var wire_mark := net.wire.size()

	net.join("g3", [h, g2p, g3p])
	net.advance(1000)
	var g3 := net.side("g3")

	_check(_slice(host.events, host_mark) == ["joined:g3:1"], "M4: host emits exactly player_joined(g3,1) (lowest free slot)")
	_check(g3.session.active and g3.session.local_slot == 1, "M4: g3 active with local_slot 1")
	_check(g3.started.size() == 1 and g3.started[0]["epoch"] == epoch, "M4: g3's session_started carries the host's epoch")
	net.guest_input("g3", "n")
	_check(host.inputs_from("g3") == 1, "M4: g3's input is received by the host")
	_check(host.stopped.is_empty() and g2.stopped.is_empty() and g3.stopped.is_empty(), "M4: no session_stopped anywhere")
	_check(g2.slot_changes.is_empty() and g2.session.local_slot == 2, "M4: g2 saw no local_slot_changed")
	var hellos := _host_hellos(net, wire_mark)
	var ok := not hellos.is_empty()
	for env in hellos:
		ok = ok and int(env["body"].get("slots", {}).get("g3", -9)) == 1
	_check(ok, "M4: the host's hello broadcast carries g3's slot")


# --- M5: cap + promotion ------------------------------------------------------------


func _case_m5() -> void:
	print("M5: cap N=2, a waiting spectator is promoted into a freed slot")
	var h := _p("h", "host", 0)
	var g2p := _p("g2", "guest", 2)
	var g3p := _p("g3", "guest", 3)
	var net := _net(2)
	net.boot([h, _p("g1", "guest", 1), g2p, g3p])
	net.advance(1000)
	var host := net.host()
	var g3 := net.side("g3")

	_check(host.session.slots == {"h": 0, "g1": 1, "g2": 2, "g3": -1}, "M5: host slots give g3 -1")
	_check(g3.session.active and g3.session.local_slot == -1, "M5: g3 is active (hello accepted and answered) at slot -1")
	_check(host.hellos.has("g3") and host.rejects_of("g3") == 0, "M5: host answered g3's hello and rejected nothing from g3")
	var accepted := net.guest_input("g3", "x")
	_check(not accepted, "M5: g3.send_input returns false")
	net.inject(CouchEnvelope.KIND_INPUT, "g3", {"t": "x"})
	_check(host.rejects_of("g3", "unauthorized-sender") == 1, "M5: an injected input from g3 is rejected unauthorized-sender at the host")
	_check(host.inputs_from("g3") == 0, "M5: the host never saw an input from g3")

	var host_mark := host.events.size()
	net.leave("g1", [h, g2p, g3p])
	net.advance(1000)
	_check(_slice(host.events, host_mark) == ["left:g1:1", "joined:g3:1"], "M5: g1 leaving -> player_left(g1,1) then player_joined(g3,1) in that order")
	_check(g3.slot_changes == [{"old": -1, "new": 1}], "M5: g3 emits local_slot_changed(-1,1)")
	_check(g3.session.local_slot == 1, "M5: g3's local_slot is now 1")
	net.guest_input("g3", "now")
	_check(host.inputs_from("g3") == 1, "M5: g3's input is now received by the host")


# --- M6: rejoin ---------------------------------------------------------------------


func _case_m6() -> void:
	print("M6: a rejoiner restarting its sequence numbers is not rejected as a duplicate")
	var h := _p("h", "host", 0)
	var g1p := _p("g1", "guest", 1)
	var g2p := _p("g2", "guest", 2)
	var net := _net(3)
	net.boot([h, g1p, g2p])
	net.advance(1000)
	var host := net.host()
	for i in 3:
		net.guest_input("g1", "old%d" % i)
	_check(host.inputs_from("g1") == 3, "M6: (setup) three inputs from the first g1 session arrived")

	net.leave("g1", [h, g2p])
	net.advance(1000)
	net.join("g1", [h, g1p, g2p])
	net.advance(1000)
	var g1 := net.side("g1")
	_check(g1.session.active and g1.session.local_slot == 1, "M6: the rejoined g1 is active at slot 1")
	for i in 2:
		net.guest_input("g1", "new%d" % i)
	_check(host.inputs_from("g1") == 5, "M6: the rejoiner's inputs are received (3 old + 2 new)")
	_check(host.rejects_of("g1") == 0, "M6: zero rejections from g1 at the host (no duplicate-style rejection)")


# --- M7: host restart ---------------------------------------------------------------


func _case_m7() -> void:
	print("M7: host restart in multi mode (D8)")
	var players := [_p("h", "host", 0), _p("g1", "guest", 1), _p("g2", "guest", 2)]
	var net := _net(3)
	net.boot(players)
	net.advance(1000)
	var host := net.host()
	var g1 := net.side("g1")
	var g2 := net.side("g2")
	var old_epoch := host.session.epoch
	var slots_before: Dictionary = host.session.slots
	var host_mark := host.events.size()
	var g1_mark := g1.events.size()
	var g2_mark := g2.events.size()

	host.session.stop("test")
	net.advance(1000)
	net.set_roster(players)
	net.advance(1000)

	var new_epoch := host.session.epoch
	_check(new_epoch != CouchEnvelope.UNKNOWN_EPOCH and new_epoch != old_epoch, "M7: the host minted a NEW epoch")
	_check(
		_slice(host.events, host_mark) == ["stopped:test", "started", "joined:g1:1", "joined:g2:2"],
		"M7: host emits session_started then player_joined for both guests again, after the restart"
	)
	for g in [g1, g2]:
		var tail := _slice((g as _Side).events, g1_mark if g == g1 else g2_mark)
		_check(tail == ["stopped:host-restarted", "started"], "M7: %s emits session_stopped(host-restarted) then session_started" % (g as _Side).id)
		_check((g as _Side).started.back()["epoch"] == new_epoch, "M7: %s's new session carries the new epoch" % (g as _Side).id)
	_check(host.session.slots == slots_before, "M7: the host's slots map is the same")
	_check(g1.session.local_slot == 1 and g2.session.local_slot == 2, "M7: guests keep slots 1 and 2")
	var b1 := host.inputs_from("g1")
	var b2 := host.inputs_from("g2")
	net.guest_input("g1", "p")
	net.guest_input("g2", "q")
	_check(host.inputs_from("g1") == b1 + 1 and host.inputs_from("g2") == b2 + 1, "M7: both guests' inputs are received at the new epoch")


# --- M8: roster shrinks to the host --------------------------------------------------


func _case_m8() -> void:
	print("M8: roster drops to host-only in multi mode")
	var h := _p("h", "host", 0)
	var net := _net(3)
	net.boot([h, _p("g1", "guest", 1), _p("g2", "guest", 2)])
	net.advance(1000)
	var host := net.host()
	var mark := host.events.size()
	# Both guests vanish in ONE roster change; two sequential leaves would hit the
	# legacy pin-absent stop on the first.
	net.sides.erase("g1")
	net.leave("g2", [h])
	_check(host.stopped.size() == 1 and host.stopped[0] == "roster-too-small", "M8: host session_stopped(roster-too-small)")
	var left_after := false
	for ev in _slice(host.events, mark):
		if str(ev).begins_with("left:"):
			left_after = true
	_check(not left_after, "M8: no player_left was emitted")
	_check(host.left.is_empty(), "M8: host recorded no player_left at all")


# --- M9: non-roster sender ------------------------------------------------------------


func _case_m9() -> void:
	print("M9: a sender who is not in the roster is rejected at a multi host")
	var net := _net(3)
	net.boot([_p("h", "host", 0), _p("g1", "guest", 1), _p("g2", "guest", 2)])
	net.advance(1000)
	var host := net.host()
	var inputs_before := host.inputs.size()
	net.inject(CouchEnvelope.KIND_INPUT, "ghost", {"t": "i"})
	net.inject(CouchEnvelope.KIND_HELLO, "ghost", {"role": "guest", "name": "x"})
	_check(host.rejects_of("ghost", "unauthorized-sender") == 2, "M9: the injected input AND hello from a non-roster sender are each rejected unauthorized-sender")
	_check(host.inputs.size() == inputs_before and not host.hellos.has("ghost"), "M9: no input accepted and no hello answered for the stranger")


# --- M10: spectator leaves ------------------------------------------------------------


func _case_m10() -> void:
	print("M10: a waiting spectator leaving does not emit player_left")
	var h := _p("h", "host", 0)
	var g1p := _p("g1", "guest", 1)
	var g2p := _p("g2", "guest", 2)
	var net := _net(2)
	net.boot([h, g1p, g2p, _p("g3", "guest", 3)])
	net.advance(1000)
	var host := net.host()
	var mark := host.events.size()
	var wire_mark := net.wire.size()
	net.leave("g3", [h, g1p, g2p])
	net.advance(1000)
	_check(host.left.is_empty() and _slice(host.events, mark).is_empty(), "M10: no player_left (and no other host event) when the spectator leaves")
	_check(host.session.slots == {"h": 0, "g1": 1, "g2": 2}, "M10: slots updated to {h:0, g1:1, g2:2}")
	var hellos := _host_hellos(net, wire_mark)
	var ok := not hellos.is_empty()
	for env in hellos:
		ok = ok and not env["body"].get("slots", {}).has("g3")
	_check(ok, "M10: the host re-broadcast a hello without g3")


# --- M11: departures in ascending slot order -------------------------------------------


func _case_m11() -> void:
	print("M11: simultaneous departures are announced in ascending slot order")
	var h := _p("h", "host", 0)
	var g1p := _p("g1", "guest", 1)
	var g2p := _p("g2", "guest", 2)
	var g3p := _p("g3", "guest", 3)
	var g4p := _p("g4", "guest", 4)
	var net := _net(3)
	net.boot([h, g1p, g2p, g4p])
	net.advance(1000)
	var host := net.host()
	_check(host.session.slots == {"h": 0, "g1": 1, "g2": 2, "g4": 3}, "M11: (setup) slots are g1:1, g2:2, g4:3")
	net.leave("g1", [h, g2p, g4p])
	net.advance(1000)
	net.join("g3", [h, g2p, g4p, g3p])
	net.advance(1000)
	_check(int(host.session.slots.get("g3", -9)) == 1, "M11: (setup) g3 took slot 1, so it sits AFTER g2 in the slots map's insertion order")
	var mark := host.events.size()
	# g2 and g3 leave in ONE roster change; the roster stays at h + g4.
	net.sides.erase("g3")
	net.leave("g2", [h, g4p])
	var tail := _slice(host.events, mark)
	_check(tail.slice(0, 2) == ["left:g3:1", "left:g2:2"], "M11: the step's events begin with left:g3:1 then left:g2:2 (ascending slot, not insertion order)")
	_check(host.stopped.is_empty(), "M11: the session did not stop")


# --- M12: promoted spectator whose hello never reached the host --------------------------


func _case_m12() -> void:
	print("M12: promotion of a spectator whose own hello was never accepted")
	var h := _p("h", "host", 0)
	var g2p := _p("g2", "guest", 2)
	var g3p := _p("g3", "guest", 3)
	var net := _net(2)
	# Guests evaluate and hello first; the unengaged host drops those hellos.
	net.boot_guests_first([h, _p("g1", "guest", 1), g2p, g3p])
	var host := net.host()
	var g3 := net.side("g3")
	_check(host.hellos.is_empty(), "M12: the host never emitted hello_received for anyone (all hellos were dropped)")
	_check(g3.session.active and g3.session.local_slot == -1, "M12: g3 is active at slot -1 off the mint-time broadcast hello alone")

	net.leave("g1", [h, g2p, g3p])
	_check(g3.slot_changes == [{"old": -1, "new": 1}], "M12: g3 is promoted: local_slot_changed(-1,1)")
	net.guest_input("g3", "p")
	_check(host.inputs_from("g3") == 1, "M12: the host received g3's input")
	_check(host.rejects_of("g3") == 0, "M12: zero rejections from g3 (no epoch-mismatch)")
	_check(not host.hellos.has("g3"), "M12: g3's own hello was still never accepted (the clock was not advanced)")


# --- M13: promoted spectator keeps its hello sequence history ----------------------------


func _case_m13() -> void:
	print("M13: a promoted spectator's tracker keeps its hello history")
	var h := _p("h", "host", 0)
	var g2p := _p("g2", "guest", 2)
	var g3p := _p("g3", "guest", 3)
	var net := _net(2)
	net.boot([h, _p("g1", "guest", 1), g2p, g3p])
	net.advance(1000)
	var host := net.host()
	_check(host.hellos.has("g3"), "M13: (setup) the host accepted a hello from g3")
	var captured: Dictionary = {}
	for w in net.wire:
		if w["from"] == "g3" and w["to"] == "authority" and w["env"]["kind"] == CouchEnvelope.KIND_HELLO:
			captured = w["env"]
	_check(not captured.is_empty(), "M13: (setup) captured the last hello g3 sent")

	net.leave("g1", [h, g2p, g3p])
	net.advance(1000)
	_check(net.side("g3").session.local_slot == 1, "M13: g3 is promoted to slot 1")
	var hellos_before := host.hellos.count("g3")
	var dup_before := host.rejects_of("g3", "duplicate")
	host.transport.deliver(captured, "g3")
	net.pump("m13 redeliver")
	_check(host.rejects_of("g3", "duplicate") == dup_before + 1, "M13: re-delivering the captured hello is rejected as duplicate")
	_check(host.hellos.count("g3") == hellos_before, "M13: no new hello_received for g3")


# --- R1: host leaves a two-player lobby ---------------------------------------------------


func _case_r1() -> void:
	print("R1: a guest whose host leaves a two-player lobby stops host-left")
	for n in [0, 3]:
		var mode := "legacy" if n == 0 else "multi"
		var g1p := _p("g1", "guest", 1)
		var net := _net(n)
		net.boot([_p("h", "host", 0), g1p])
		net.advance(1000)
		var g1 := net.side("g1")
		_check(g1.session.active, "R1 %s: (setup) g1 active" % mode)
		net.leave("h", [g1p])
		_check(g1.stopped == ["host-left"], "R1 %s: g1 stops exactly once with host-left (got %s)" % [mode, str(g1.stopped)])

		# A teardown that loses the guest too still reports the generic reason.
		var net2 := _net(n)
		net2.boot([_p("h", "host", 0), g1p])
		net2.advance(1000)
		var g1b := net2.side("g1")
		net2.leave("h", [])
		_check(g1b.stopped == ["roster-too-small"], "R1 %s: a roster that lost g1 as well stops roster-too-small (got %s)" % [mode, str(g1b.stopped)])


# --- R2: guest restarts while the roster holds it ------------------------------------------


func _case_r2() -> void:
	print("R2: a restarted guest is heard from its first message")
	for n in [0, 3]:
		for order in ["gap-first", "hello-first"]:
			var mode := "%s %s" % ["legacy" if n == 0 else "multi", order]
			var net := _net(n)
			net.boot([_p("h", "host", 0), _p("g1", "guest", 1), _p("g2", "guest", 2)])
			net.advance(1000)
			var host := net.host()
			for i in 5:
				net.guest_input("g1", "old%d" % i)
			_check(host.inputs_from("g1") == 5, "R2 %s: (setup) five inputs from the first g1 process" % mode)
			var old_hello: Dictionary = {}
			for w in net.wire:
				if w["from"] == "g1" and w["to"] == "authority" and w["env"]["kind"] == CouchEnvelope.KIND_HELLO:
					old_hello = w["env"]
			var epoch := host.session.epoch
			var host_mark := host.events.size()
			var gaps_before := host.session.gap_count

			if order == "gap-first":
				net.gap("h", "g1", "peer-rejoined")
				net.restart("g1")
			else:
				net.restart("g1")
				net.gap("h", "g1", "peer-rejoined")
			net.advance(1000)
			var g1 := net.side("g1")
			_check(g1.session.active and g1.session.local_slot == 1, "R2 %s: the restarted g1 is active at slot 1" % mode)
			_check(g1.stopped.is_empty() and g1.started.size() == 1, "R2 %s: the new process starts once and reports no stop (it had nothing to stop)" % mode)
			_check(g1.session.epoch == epoch and host.session.epoch == epoch, "R2 %s: the epoch did not change" % mode)
			_check(_slice(host.events, host_mark).is_empty(), "R2 %s: the host saw no stop, join or leave" % mode)
			host.session.broadcast_snapshot({"tick": 1})
			net.pump("r2 baseline")
			var reject_mark := host.rejects.size()
			for i in 3:
				net.guest_input("g1", "new%d" % i)
			_check(host.inputs_from("g1") == 8, "R2 %s: all three inputs from the restarted process arrive (got %d of 8)" % [mode, host.inputs_from("g1")])
			_check(host.rejects.size() == reject_mark, "R2 %s: the host rejected none of them" % mode)
			_check(host.session.gap_count == gaps_before, "R2 %s: the restarted counters report no sequence gap" % mode)

			# A stale hello from the dead process, now the handshake is done, is
			# an ordinary duplicate and does not rewind the new process.
			host.transport.deliver(old_hello, "g1")
			net.pump("r2 stale hello")
			net.guest_input("g1", "after-stale")
			_check(host.inputs_from("g1") == 9, "R2 %s: a stale hello from the old process does not reopen its tracker" % mode)


# --- R3: link-reset gaps resync on every backend -------------------------------------------


func _case_r3() -> void:
	print("R3: a link-reset gap makes the host demand a fresh hello and baseline")
	for reason in ["peer-reconnected", "peer-rejoined", "link-rebuild"]:
		for n in [0, 3]:
			var mode := "%s %s" % [reason, "legacy" if n == 0 else "multi"]
			var net := _net(n)
			net.boot([_p("h", "host", 0), _p("g1", "guest", 1), _p("g2", "guest", 2)])
			net.advance(1000)
			var host := net.host()
			var g1 := net.side("g1")
			var g2 := net.side("g2")
			var hellos_before := host.hellos.count("g1")
			var g2_mark := g2.events.size()
			for i in 4:
				net.guest_input("g1", "pre%d" % i)
			var gaps_before := host.session.gap_count

			net.gap("h", "g1", reason)
			net.inject(CouchEnvelope.KIND_INPUT, "g1", {"t": "stale"})
			_check(host.rejects_of("g1", "handshake-required") == 1, "R3 %s: input over the reset link is held until g1 re-hellos" % mode)

			net.advance(1000)
			_check(g1.stopped == ["link-reset"], "R3 %s: g1 stops once with link-reset (got %s)" % [mode, str(g1.stopped)])
			_check(g1.started.size() == 2 and g1.session.active, "R3 %s: g1 starts again" % mode)
			_check(host.hellos.count("g1") == hellos_before + 1, "R3 %s: the host heard a fresh hello from g1" % mode)
			_check(not g1.session.send_input({"t": "early"}), "R3 %s: g1 sends no input before a fresh baseline" % mode)
			host.session.broadcast_snapshot({"tick": 1})
			net.pump("r3 baseline")
			var before := host.inputs_from("g1")
			net.guest_input("g1", "after")
			_check(host.inputs_from("g1") == before + 1, "R3 %s: g1's input arrives after the baseline" % mode)
			_check(host.session.gap_count == gaps_before, "R3 %s: g1's continuing counters report no phantom sequence gap" % mode)
			_check(_slice(g2.events, g2_mark).is_empty(), "R3 %s: g2 is untouched" % mode)

	# A diagnostic gap, and a gap seen only by the guest, change nothing.
	for case in [["h", "g1", "peer-muted"], ["g1", "h", "peer-rejoined"], ["g1", "h", "peer-reconnected"]]:
		var label := "%s at %s" % [case[2], case[0]]
		var net := _net(3)
		net.boot([_p("h", "host", 0), _p("g1", "guest", 1)])
		net.advance(1000)
		var host := net.host()
		var g1 := net.side("g1")
		net.gap(case[0], case[1], case[2])
		net.advance(1000)
		_check(g1.stopped.is_empty() and g1.started.size() == 1, "R3 %s: g1's session is untouched" % label)
		var before := host.inputs_from("g1")
		net.guest_input("g1", "x")
		_check(host.inputs_from("g1") == before + 1 and host.rejects_of("g1") == 0, "R3 %s: g1's input still arrives" % label)


# --- Q: a guest who left the game but stayed in the room ---------------------------


static func _ps(id: String, role: String, controller_slot: int, status: String) -> Dictionary:
	var player := _p(id, role, controller_slot)
	player["status"] = status
	return player


func _case_q1() -> void:
	print("Q1: multi N=2, a slot holder leaves the game; its slot goes to the spectator")
	var h := _ps("h", "host", 0, "playing")
	var net := _net(2)
	net.boot([h, _ps("g1", "guest", 1, "playing"), _ps("g2", "guest", 2, "playing"), _ps("g3", "guest", 3, "playing")])
	net.advance(1000)
	var host := net.host()
	_check(host.session.slots == {"h": 0, "g1": 1, "g2": 2, "g3": -1}, "Q1: g3 waits as a spectator")
	var epoch := host.session.epoch
	var mark := host.events.size()
	net.set_roster([h, _ps("g1", "guest", 1, "lobby"), _ps("g2", "guest", 2, "playing"), _ps("g3", "guest", 3, "playing")])
	net.advance(CouchLeftGame.SETTLE_MS - 1)
	_check(_slice(host.events, mark).is_empty(), "Q1: nothing inside the settle")
	net.advance(1)
	_check(_slice(host.events, mark) == ["left:g1:1", "joined:g3:1"], "Q1: after the settle, player_left(g1,1) then player_joined(g3,1)")
	_check(host.stopped.is_empty() and host.session.epoch == epoch, "Q1: no stop, same epoch")
	_check(host.session.slots == {"h": 0, "g2": 2, "g3": 1}, "Q1: slots no longer hold g1")
	_check(net.side("g1").session.local_slot == -1, "Q1: g1's own session learns it holds no slot")
	net.advance(1000)
	_check(net.side("g3").session.local_slot == 1, "Q1: g3 now plays in slot 1")
	_check(not net.guest_input("g1", "late"), "Q1: g1's own session no longer sends input")
	var before := host.rejects_of("g1", "unauthorized-sender")
	net.inject(CouchEnvelope.KIND_INPUT, "g1", {"t": "late"})
	_check(host.inputs_from("g1") == 0 and host.rejects_of("g1", "unauthorized-sender") == before + 1, "Q1: an input from g1 is refused at the host once it left the game")


func _case_q2() -> void:
	print("Q2: legacy, the pinned guest leaves the game")
	var h := _ps("h", "host", 0, "playing")
	var net := _net(0)
	net.boot([h, _ps("g1", "guest", 1, "playing"), _ps("g2", "guest", 2, "playing")])
	net.advance(1000)
	var host := net.host()
	var old_epoch := host.session.epoch
	var mark := host.events.size()
	net.set_roster([h, _ps("g1", "guest", 1, "browsing"), _ps("g2", "guest", 2, "playing")])
	net.advance(CouchLeftGame.SETTLE_MS)
	_check(_slice(host.events, mark) == ["stopped:authorized-peer-left", "started"], "Q2: stopped(authorized-peer-left) then a new session")
	_check(host.started[-1]["peer"] == "g2" and host.started[-1]["epoch"] != old_epoch, "Q2: the new session pins g2 under a new epoch")


func _case_q3() -> void:
	print("Q3: a reload's moment of lobby, away, and a row that never played change nothing")
	var h := _ps("h", "host", 0, "playing")
	var net := _net(2)
	net.boot([h, _ps("g1", "guest", 1, "playing"), _ps("g2", "guest", 2, "lobby")])
	net.advance(1000)
	var host := net.host()
	var mark := host.events.size()
	# A reload: disconnected, back, lobby for a moment, playing.
	net.set_roster([h, _ps("g1", "guest", 1, "disconnected"), _ps("g2", "guest", 2, "lobby")])
	net.advance(1000)
	net.set_roster([h, _ps("g1", "guest", 1, "lobby"), _ps("g2", "guest", 2, "lobby")])
	net.advance(CouchLeftGame.SETTLE_MS - 1)
	net.set_roster([h, _ps("g1", "guest", 1, "playing"), _ps("g2", "guest", 2, "lobby")])
	# Away for a long time.
	net.set_roster([h, _ps("g1", "guest", 1, "disconnected"), _ps("g2", "guest", 2, "lobby")])
	net.advance(30_000)
	_check(_slice(host.events, mark).is_empty() and host.stopped.is_empty(), "Q3: no slot change and no stop")
	_check(host.session.slots == {"h": 0, "g1": 1, "g2": 2}, "Q3: g1 keeps its slot, and g2 (never playing) keeps its own")
	# A slow reload: back from the drop and straight to lobby while its game loads.
	mark = host.events.size()
	net.set_roster([h, _ps("g1", "guest", 1, "playing"), _ps("g2", "guest", 2, "lobby")])
	net.set_roster([h, _ps("g1", "guest", 1, "lobby"), _ps("g2", "guest", 2, "lobby")])
	net.advance(30_000)
	net.set_roster([h, _ps("g1", "guest", 1, "playing"), _ps("g2", "guest", 2, "lobby")])
	net.advance(1000)
	_check(_slice(host.events, mark).is_empty() and host.session.slots == {"h": 0, "g1": 1, "g2": 2}, "Q3: a reload whose game takes 30 s to load keeps its slot")


func _case_q4() -> void:
	print("Q4: a guest who left the game and comes back is an arrival")
	var h := _ps("h", "host", 0, "playing")
	var net := _net(2)
	net.boot([h, _ps("g1", "guest", 1, "playing"), _ps("g2", "guest", 2, "playing")])
	net.advance(1000)
	var host := net.host()
	net.set_roster([h, _ps("g1", "guest", 1, "lobby"), _ps("g2", "guest", 2, "playing")])
	net.advance(CouchLeftGame.SETTLE_MS)
	var mark := host.events.size()
	net.set_roster([h, _ps("g1", "guest", 1, "playing"), _ps("g2", "guest", 2, "playing")])
	net.advance(1000)
	_check(_slice(host.events, mark) == ["joined:g1:1"], "Q4: reading playing again is player_joined(g1,1)")
	_check(host.session.slots == {"h": 0, "g1": 1, "g2": 2}, "Q4: g1 has its slot back")
	# A host whose row reads off the game is the platform's to end, not the
	# session's: the guest's session carries on.
	var net2 := _net(0)
	net2.boot([h, _ps("g1", "guest", 1, "playing")])
	net2.advance(1000)
	var g1 := net2.side("g1")
	net2.set_roster([_ps("h", "host", 0, "lobby"), _ps("g1", "guest", 1, "playing")])
	net2.advance(CouchLeftGame.SETTLE_MS + 1000)
	_check(g1.stopped.is_empty() and g1.session.active, "Q4: a guest's session doesn't stop when the host's row reads lobby")


func _case_q5() -> void:
	print("Q5: two members; the guest leaves the game")
	var h := _ps("h", "host", 0, "playing")
	for mode in [[0, false, ["stopped:authorized-peer-left"]], [2, false, ["stopped:roster-too-small"]], [2, true, ["left:g1:1"]]]:
		var net := _net(int(mode[0]))
		net.drop_in = bool(mode[1])
		net.boot([h, _ps("g1", "guest", 1, "playing")])
		net.advance(1000)
		var host := net.host()
		var mark := host.events.size()
		net.set_roster([h, _ps("g1", "guest", 1, "lobby")])
		net.advance(CouchLeftGame.SETTLE_MS)
		_check(_slice(host.events, mark) == mode[2], "Q5: n=%d drop_in=%s -> %s (got %s)" % [mode[0], mode[1], mode[2], _slice(host.events, mark)])
	# A leaver whose reconnect was pending gets no more hellos once it left.
	var net2 := _net(2)
	net2.boot([h, _ps("g1", "guest", 1, "playing"), _ps("g2", "guest", 2, "playing")])
	net2.advance(1000)
	net2.sides.erase("g1")   # it stops answering, so the reconnect stays pending
	net2.set_roster([h, _ps("g1", "guest", 1, "lobby"), _ps("g2", "guest", 2, "playing")])
	net2.gap("h", "g1", "peer-reconnected")
	net2.advance(CouchLeftGame.SETTLE_MS)
	var wire_mark := net2.wire.size()
	net2.advance(2000)
	var to_g1 := 0
	for i in range(wire_mark, net2.wire.size()):
		var w: Dictionary = net2.wire[i]
		if w["from"] == "h" and w["to"] == "peer:g1":
			to_g1 += 1
	_check(to_g1 == 0, "Q5: no reconnect hellos to a guest who left the game (got %d)" % to_g1)


func _case_q6() -> void:
	print("Q6: rows with no role; the session finds the host with get_host()")
	var h := _ps("h", "host", 0, "playing")
	var net := _net(0)
	net.roleless = true
	net.boot([h, _ps("g1", "guest", 1, "playing")])
	net.advance(1000)
	var g1 := net.side("g1")
	var rows: Array = g1.roster.get_players()
	_check(not (rows[0] as Dictionary).has("role") and g1.roster.get_host() != null, "Q6: setup: the rows carry no role, get_host() still answers")
	_check(g1.session.active and net.host().session.authorized_peer_id == "g1", "Q6: setup: the session runs, g1 pinned")
	net.set_roster([_ps("h", "host", 0, "lobby"), _ps("g1", "guest", 1, "playing")])
	net.advance(CouchLeftGame.SETTLE_MS + 1000)
	_check(g1.stopped.is_empty() and g1.session.active, "Q6: a guest's session doesn't stop when the host's row reads lobby (got %s)" % [g1.stopped])
	# The guest's own row still settles at the host.
	var host := net.host()
	var mark := host.events.size()
	net.set_roster([_ps("h", "host", 0, "playing"), _ps("g1", "guest", 1, "lobby")])
	net.advance(CouchLeftGame.SETTLE_MS)
	_check(_slice(host.events, mark) == ["stopped:authorized-peer-left"], "Q6: a guest who left the game still settles at the host (got %s)" % [_slice(host.events, mark)])


# --- S: only a guest holds a slot; the host stays the host ----------------------


func _case_s1() -> void:
	print("S1: a player with no role any more holds no slot")
	var h := _p("h", "host", 0)
	var all := [h, _p("g1", "guest", 1), _p("g2", "guest", 2)]
	var demoted := [h, _p("g1", "", 1), _p("g2", "guest", 2)]
	var one := _net(1)
	one.boot(all)
	one.advance(1000)
	one.set_roster(demoted)
	one.advance(1000)
	_check(one.host().stopped == ["authorized-peer-left"], "S1 legacy: the host stops authorized-peer-left (got %s)" % [one.host().stopped])
	_check(one.host().session.authorized_peer_id == "g2" and one.host().session.slots == {"h": 0, "g1": -1, "g2": 1}, "S1 legacy: and pins the next guest (got %s)" % one.host().session.slots)
	one.inject(CouchEnvelope.KIND_INTENT, "g1")
	_check(one.host().rejects_of("g1", "unauthorized-sender") == 1, "S1 legacy: the host takes nothing more from it")
	var many := _net(2)
	many.boot(all)
	many.advance(1000)
	var epoch := many.host().session.epoch
	var mark := many.host().events.size()
	many.set_roster(demoted)
	many.advance(1000)
	_check(_slice(many.host().events, mark) == ["left:g1:1"] and many.host().session.slots == {"h": 0, "g1": -1, "g2": 2}, "S1 multi: its slot is freed without a stop (got %s)" % [_slice(many.host().events, mark)])
	_check(many.side("g1").session.local_slot == -1 and not many.guest_input("g1", "x"), "S1 multi: it is a spectator")
	many.inject(CouchEnvelope.KIND_INPUT, "g1")
	_check(many.host().rejects_of("g1", "unauthorized-sender") == 1 and many.host().inputs_from("g1") == 0, "S1 multi: the host takes nothing more from it")
	many.set_roster(all)
	many.advance(1000)
	_check(_slice(many.host().events, mark) == ["left:g1:1", "joined:g1:1"] and many.host().session.epoch == epoch and many.side("g1").session.local_slot == 1, "S1 multi: a guest again, it takes the slot under the same epoch (got %s)" % [_slice(many.host().events, mark)])
	var two := _net(2)
	two.boot(all)
	two.advance(1000)
	two.host().session.player_left.connect(func(_id: String, _slot: int) -> void: two.host().session.stop("stopped"))
	two.set_roster([h, _p("g1", "", 1), _p("g2", "", 2)])
	_check(two.host().stopped == ["stopped"] and two.host().session.slots.is_empty(), "S1 multi: a handler that stops the session as two slots go stops it cleanly (got %s)" % two.host().session.slots)
	var closed := _net(1)
	closed.boot(all)
	closed.advance(1000)
	closed.host().session.session_stopped.connect(func(_reason: String) -> void: closed.host().session.close())
	closed.set_roster(demoted)
	closed.advance(1000)
	closed.host().session.evaluate(99_000)
	_check(closed.host().stopped == ["authorized-peer-left"] and not closed.host().session.active, "S1 legacy: a session let go as its guest goes starts none for the next guest")
	var gone := _net(2)
	gone.boot([h])
	gone.host().session.player_joined.connect(func(_id: String, _slot: int) -> void: gone.host().session.stop("stopped"))
	gone.set_roster(all)
	_check(gone.host().stopped == ["stopped"] and gone.host().session.slots.is_empty(), "S1 multi: and one that stops it as the first player joins (got %s)" % [gone.host().stopped])


func _case_s2() -> void:
	print("S2: a guest reads the loss of its slot off its own roster")
	var h := _p("h", "host", 0)
	var net := _net(2)
	net.boot([h, _p("g1", "guest", 1)])
	net.advance(1000)
	var g1 := net.side("g1")
	var dropped: Array = []
	g1.session.state_moves_dropped.connect(func(count: int, reason: String) -> void: dropped.append([count, reason]))
	g1.session.send_state("cell", 1)
	g1.transport.reset_log()   # the host never gets it, so it stays unconfirmed
	var epoch := net.host().session.epoch
	# Only g1's roster changes: the host says nothing.
	g1.roster.set_players([h, _p("g1", "", 1)])
	g1.session.evaluate(net.now)
	_check(g1.session.local_slot == -1 and g1.slot_changes == [{"old": 1, "new": -1}], "S2 its slot goes without a word from the host (got %s)" % [g1.slot_changes])
	_check(dropped == [[1, "slot-lost"]] and not g1.session.send_state("k", 1), "S2 its state moves go with the slot (got %s)" % [dropped])
	net.advance(1000)
	_check(g1.transport.sends.is_empty() and net.host().hellos.size() == 1, "S2 it asks nothing while it is no guest (host heard %d hellos)" % net.host().hellos.size())
	g1.transport.deliver(CouchEnvelope.make(CouchEnvelope.KIND_HELLO, epoch, 50, {"role": "host", "slots": {"h": 0, "g1": 1}, "name": "H"}), "h")
	_check(g1.session.local_slot == -1, "S2 a hello that gives it a slot meanwhile is not taken")
	g1.roster.set_players([h, _p("g1", "guest", 1)])
	g1.session.evaluate(net.now)
	_check(g1.session.local_slot == -1, "S2 nor is the slot back when its roster lists it again")
	g1.transport.deliver(CouchEnvelope.make(CouchEnvelope.KIND_HELLO, epoch, 51, {"role": "host", "slots": {"h": 0, "g1": 1}, "name": "H"}), "h")
	_check(g1.session.local_slot == 1 and net.host().session.epoch == epoch, "S2 the host's next hello gives it")
	# And it asks for that hello itself.
	g1.roster.set_players([h, _p("g1", "", 1)])
	g1.session.evaluate(net.now)
	g1.roster.set_players([h, _p("g1", "guest", 1)])
	g1.session.evaluate(net.now)
	var heard := net.host().hellos.size()
	for i in 4:
		net.now += 250
		g1.session.poll(net.now)
	var asked := g1.transport.sends.filter(func(e): return e["kind"] == CouchEnvelope.KIND_HELLO).size()
	_check(asked == 2, "S2 listed again, it says hello every 500 ms (got %d in 1 s)" % asked)
	g1.transport.reset_log()
	_check(net.host().hellos.size() == heard, "S2 setup: the host heard none of them")


func _case_s3() -> void:
	print("S3: the host stays the host while the roster names no other")
	var net := _net(2)
	net.boot([_p("h", "host", 0), _p("g1", "guest", 1)])
	net.advance(1000)
	var epoch := net.host().session.epoch
	var host := net.host()
	host.roster.set_players([_p("h", "", 0), _p("g1", "guest", 1)])
	host.session.evaluate(net.now)
	_check(host.session.active and host.session.is_host and host.session.epoch == epoch and host.stopped.is_empty(), "S3 a role given to nobody changes nothing (got %s)" % [host.stopped])
	host.roster.set_players([_p("h", "guest", 0), _p("g1", "host", 1)])
	host.session.evaluate(net.now)
	_check(host.stopped == ["role-changed"], "S3 a role another player holds does (got %s)" % [host.stopped])
	# Both sides read the role given to nobody: the guest stops host-left and
	# follows the host again once the role is back, without losing a message.
	for n in [1, 2]:
		var both := _net(n)
		var named := [_p("h", "host", 0), _p("g1", "guest", 1)]
		both.boot(named)
		both.advance(1000)
		var g1 := both.side("g1")
		var h := both.host()
		_check(both.guest_input("g1", "a") and h.inputs_from("g1") == 1, "S3 %d: setup, the guest's input arrives" % n)
		both.set_roster([_p("h", "", 0), _p("g1", "guest", 1)])
		_check(g1.stopped == ["host-left"] and h.stopped.is_empty() and h.session.active, "S3 %d: the guest stops host-left, the host goes on (got %s %s)" % [n, g1.stopped, h.stopped])
		both.set_roster(named)
		both.advance(1000)
		_check(g1.session.active and g1.started.size() == 2, "S3 %d: the guest follows the host again (got %s)" % [n, g1.events])
		_check(both.guest_input("g1", "b") and h.inputs_from("g1") == 2 and h.rejects.is_empty(), "S3 %d: and the host takes what it sends (got %d, rejects %s)" % [n, h.inputs_from("g1"), h.rejects])
	# Only the guest read it: its kept count is what the host goes on from.
	var lone := _net(2)
	var rows := [_p("h", "host", 0), _p("g1", "guest", 1)]
	lone.boot(rows)
	lone.advance(1000)
	var guest := lone.side("g1")
	lone.guest_input("g1", "a")
	guest.roster.set_players([_p("h", "", 0), _p("g1", "guest", 1)])
	guest.session.evaluate(lone.now)
	guest.roster.set_players(rows)
	guest.session.evaluate(lone.now)
	lone.advance(1000)
	_check(lone.guest_input("g1", "b") and lone.host().inputs_from("g1") == 2 and lone.host().rejects.is_empty(), "S3 a guest following the same host again keeps its count (got %s)" % [lone.host().rejects])
	# Only the host read it: the guest's hello after its own restart is a fresh handshake.
	lone = _net(2)
	lone.boot(rows)
	lone.advance(1000)
	lone.guest_input("g1", "a")
	lone.host().roster.set_players([_p("h", "", 0), _p("g1", "guest", 1)])
	lone.host().session.evaluate(lone.now)
	lone.host().roster.set_players(rows)
	lone.host().session.evaluate(lone.now)
	lone.restart("g1")
	lone.advance(1000)
	_check(lone.guest_input("g1", "b") and lone.host().inputs_from("g1") == 2, "S3 a host that saw no host named takes a restarted guest's counters (got %s)" % [lone.host().rejects])


func _case_s6() -> void:
	print("S6: a guest that stops and starts again in the same room")
	for n in [1, 2]:
		for reason in ["stopped", "connection-lost"]:
			var net := _net(n)
			net.boot([_p("h", "host", 0), _p("g1", "guest", 1)])
			net.advance(1000)
			var g1 := net.side("g1")
			var h := net.host()
			net.guest_input("g1", "a")
			net.guest_input("g1", "b")
			g1.session.stop(reason)
			g1.session.evaluate(net.now)
			net.pump("s6")
			net.advance(1000)
			_check(g1.session.active and g1.started.size() == 2, "S6 %d %s: it starts again (got %s)" % [n, reason, g1.events])
			_check(net.guest_input("g1", "c") and h.inputs_from("g1") == 3 and h.rejects.is_empty(), "S6 %d %s: and the host takes what it sends (got %d, %s)" % [n, reason, h.inputs_from("g1"), h.rejects])


func _case_s4() -> void:
	print("S4: hello_again() and send_snapshot_to()")
	var net := _net(2)
	net.boot([_p("h", "host", 0), _p("g1", "guest", 1), _p("g2", "guest", 2)])
	net.advance(1000)
	var g1 := net.side("g1")
	var g2 := net.side("g2")
	var got := {"g1": [], "g2": []}
	for id in got:
		net.side(id).session.snapshot_received.connect(func(body: Dictionary) -> void: got[id].append(body["n"]))
	var heard := net.host().hellos.size()
	var gaps := g2.session.gap_count
	_check(g1.session.hello_again() and not net.host().session.hello_again(), "S4 a running guest can say hello again, a host can't")
	net.pump("s4")
	_check(net.host().hellos.size() == heard + 1, "S4 the host hears it")
	_check(net.host().session.send_snapshot_to("g1", {"n": 1}) and not g1.session.send_snapshot_to("h", {"n": 1}), "S4 a host can send one player a snapshot, a guest can't")
	net.host().session.broadcast_snapshot({"n": 2})
	net.pump("s4")
	_check(got == {"g1": [1, 2], "g2": [2]}, "S4 only that player gets it (got %s)" % got)
	_check(g2.session.gap_count == gaps and g2.rejects.is_empty(), "S4 the hole in the others' numbering is no fault")
	g1.session.stop("stopped")
	_check(not g1.session.hello_again(), "S4 a stopped guest says nothing")


func _case_s5() -> void:
	print("S5: is_world says which snapshots are the world")
	var h := _p("h", "host", 0)
	var roster := CouchScriptedRoster.new("g1", [h, _p("g1", "guest", 1)])
	var transport := CouchScriptedTransport.new()
	var policy := CouchSessionPolicy.new()
	policy.is_world = func(body: Dictionary) -> bool: return body.get("w", false)
	var session := CouchSession.new(roster, transport, policy)
	var got: Array = []
	session.snapshot_received.connect(func(body: Dictionary) -> void: got.append(body["n"]))
	var hello := func(seq: int, reconnect: bool) -> void:
		transport.deliver(CouchEnvelope.make(CouchEnvelope.KIND_HELLO, 7, seq, {"role": "host", "slots": {"h": 0, "g1": 1}, "name": "H", "reconnect": reconnect}), "h")
	var sent := func(kind: String) -> int: return transport.sends.filter(func(e): return e["kind"] == kind).size()
	session.evaluate(1000)
	hello.call(1, false)
	session.send_state("cell", 1)
	transport.deliver(CouchEnvelope.make(CouchEnvelope.KIND_SNAPSHOT, 7, 1, {"n": 1}), "h")
	_check(got == [1] and sent.call(CouchEnvelope.KIND_STATE) == 0, "S5 a snapshot that is no world is delivered and releases no state move")
	transport.deliver(CouchEnvelope.make(CouchEnvelope.KIND_SNAPSHOT, 7, 2, {"n": 2, "w": true}), "h")
	_check(got == [1, 2] and sent.call(CouchEnvelope.KIND_STATE) == 1, "S5 a world does")
	hello.call(2, true)
	session.send_intent({"n": 1})
	transport.deliver(CouchEnvelope.make(CouchEnvelope.KIND_SNAPSHOT, 7, 3, {"n": 3}), "h")
	_check(sent.call(CouchEnvelope.KIND_INTENT) == 0, "S5 nor a held intent")
	_check(not session.send_input({}), "S5 nor does it open the session to input")
	transport.deliver(CouchEnvelope.make(CouchEnvelope.KIND_SNAPSHOT, 7, 4, {"n": 4, "w": true}), "h")
	_check(sent.call(CouchEnvelope.KIND_INTENT) == 1, "S5 until the world")
