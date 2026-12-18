## G22: CouchLobbySession is the standard host_authoritative driver (step 6 of
## docs/plans/standard-connection-design.md).
##
##   godot --headless --script res://addons/couch-games-sdk/netcode/fixtures/run_lobby_driver.gd
##
## Real code under test: CouchLobbySession, CouchSessionTransport.pick(),
## CouchRoutedTransport, CouchLobbyTransport, CouchSession, CouchConnection. The
## lobby is G12's N-player double with player statuses and the lobby state
## signal added; the star is G12's double, links up only when a case says so.
## Drivers stay out of the tree and are polled with explicit time.
##
##   D1  default: pick() gives a routed transport; with no WebRTC here every
##       guest is on the tunnel, and snapshots, intents and the connection run.
##   D2  the first evaluate() waits until every guest is routed.
##   D3  ...or until ready_timeout_ms, when a guest never answers.
##   D4  rebuild-exhausted: the host stops "reroute", moves the guest and starts
##       a new epoch in its next poll, and its connection stays live. Run twice:
##       on the synchronous hub, and on a queued one that delivers each poll's
##       messages after every driver has polled, as a real lobby does. There
##       the guest's route ack lands after the new epoch's hellos went out, and
##       the guest still resyncs.
##   D5  refusals reach transport_refused: from pick(), and from the host.
##   D6  drop_in: a host left alone keeps its session and epoch, and the next
##       arrival joins it; without drop_in, or with one slot, it stops.
##   D7  pause_on_drop: the host pauses while a slotted guest is away, a guest
##       while its connection is reconnecting; nothing without the flag.
##   D8  the session's slot and hold signals reach the driver.
##   D9  stop() releases everything, ends the connection "left", and a second
##       start() works.
##   D10 Steam keeps its lobby wire under PREFER_ROUTED.
##   D11 the connection's clock reads the driver's time from bind: a guest
##       away at start, or leaving the game before the next poll, gets the
##       full quiet stretch or settle, not one measured from 0.
##   D12 the host role moves to a guest (contract rule 3.4c): both guests'
##       connections end host-left, the new host is never reconnecting
##       role-changed, and each driver stops its session and transport, so no
##       new host session starts and no world reaches the other guest.
##       A host who leaves with no role move (off the web) ends host-left too,
##       and the driver stops at its next poll.
##   D13 a guest queued for a re-route leaves the roster before the host's
##       next poll: nothing is left to move, so the driver doesn't stop
##       "reroute" or start a new epoch for it.
##   D14 a guest is syncing until it holds the host's whole world for its
##       session's epoch, which the host's driver marks. A change before it is
##       not delivered; a world that beat its hello waits for it; one of
##       another epoch does not count.
##   D15 a guest with no world asks 0.5, 1.5, 3.5, 7.5, 15.5 and 31.5 s after
##       the start. 63.5 s after it the connection ends connection-lost and the
##       session stops with the same reason; start() is a new match, also from
##       a handler of that end. A spectator's wait ends the same way.
##   D16 the host answers a hello with the world for that guest alone; what its
##       game sends beside is a change. A host with no snapshot_provider says
##       so: its guests stop asking and wait for what its game sends.
##   D17 the role: a solo player with no role becomes the host when a guest
##       joins, on a transport made for a host and with the same connection; a
##       host whose role is given to nobody stays the host; a stop() or start()
##       from the role change's stop has the last word.
##   D18 once the connection has ended, a new role starts nothing, also when it
##       ends while the pick for that role runs.
##   D19 the role moves while a pick runs: the pick is made again. stop()
##       ends a running pick, and the connection.
##
## Exit codes: 0 = every check passed, 1 = at least one failed.
extends SceneTree

var _failures := 0
var _checks := 0


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	print("== G22 lobby driver ==")
	await _case_d1_default_routed()
	await _case_d2_waits_for_routes()
	await _case_d3_ready_timeout()
	await _case_d4_reroute()
	await _case_d5_refusals()
	await _case_d6_drop_in()
	await _case_d7_pause_on_drop()
	await _case_d8_forwarded()
	await _case_d9_stop()
	await _case_d10_steam()
	await _case_d11_clock_at_bind()
	await _case_d12_host_role_moves()
	await _case_d13_rerouted_guest_left()
	await _case_d14_world_mark()
	await _case_d15_world_asks()
	await _case_d16_world_to_one()
	await _case_d17_role_changes()
	await _case_d18_ended_stays_ended()
	await _case_d19_role_moves_during_pick()
	await _case_d20_connection_ends_session()
	await _case_d21_handlers_have_the_last_word()
	await _case_d22_own_outage()
	if _failures == 0:
		print("COUCH_LOBBY_DRIVER_OK: %d check(s)" % _checks)
	else:
		printerr("G22 lobby driver: %d of %d checks FAILED" % [_failures, _checks])
	quit(0 if _failures == 0 else 1)


# --- harness ---------------------------------------------------------------

## A world: the hub, the star net, the clock and the drivers by id.
func _world(ids: Array, queued := false) -> Dictionary:
	var hub := _Hub.new()
	hub.queued = queued
	var w := {"hub": hub, "stars": _StarNet.new(), "now": 1000, "d": {}, "lobby": {}}
	for id in ids:
		w["lobby"][id] = hub.endpoint(id, id == "host")
	hub.set_roster(ids)
	return w


## A driver for `id`, with the game's fields applied. `routed` options build an
## injected CouchRoutedTransport over the star double; without them start()
## picks. Records what the game would see.
func _driver(w: Dictionary, id: String, fields: Dictionary = {}, routed: Dictionary = {}) -> Dictionary:
	var lobby: _HubLobby = w["lobby"][id]
	var net := CouchLobbySession.new()
	for key in fields:
		net.set(key, fields[key])
	var rec := {"net": net, "id": id, "snapshots": [], "intents": [], "started": [], "stopped": [], "refused": [], "pauses": [], "states": [], "joined": [], "left": [], "hellos": [], "slot_changes": [], "dropped": [], "ready_at_start": []}
	var world := {"rev": 1}
	rec["world"] = world
	net.snapshot_provider = func() -> Dictionary: return {"rev": world["rev"]}
	net.snapshot_received.connect(func(body: Dictionary) -> void: rec["snapshots"].append(int(body.get("rev", -1))))
	net.intent_received.connect(func(body: Dictionary, sender: String) -> void: rec["intents"].append([sender, body.get("n")]))
	net.session_started.connect(func(epoch: int, is_host: bool, _slot: int, _p: String, _n: String) -> void:
		rec["started"].append(epoch)
		if net.transport != null and net.transport.has_method("is_ready"):
			rec["ready_at_start"].append(bool(net.transport.is_ready())))
	net.session_stopped.connect(func(reason: String) -> void: rec["stopped"].append(reason))
	net.transport_refused.connect(func(error: String) -> void: rec["refused"].append(error))
	net.pause_changed.connect(func(p: bool, why: String) -> void: rec["pauses"].append([p, why]))
	net.player_joined.connect(func(peer: String, slot: int) -> void: rec["joined"].append([peer, slot]))
	net.player_left.connect(func(peer: String, slot: int) -> void: rec["left"].append([peer, slot]))
	net.hello_received.connect(func(sender: String) -> void: rec["hellos"].append(sender))
	net.local_slot_changed.connect(func(a: int, b: int) -> void: rec["slot_changes"].append([a, b]))
	net.held_intents_dropped.connect(func(count: int, why: String) -> void: rec["dropped"].append([count, why]))
	var override: Object = null
	if not routed.is_empty():
		var probe_ok: bool = routed.get("probe_ok", true)
		var star: _Star = (w["stars"] as _StarNet).endpoint(id, id == "host") if probe_ok else null
		var opts := {"probe_ok": probe_ok, "probe_reason": "" if probe_ok else "webrtc-blocked:test", "link_deadline_ms": 5000}
		opts.merge(routed.get("options", {}), true)
		override = CouchRoutedTransport.new(lobby, CouchLobbyTransport.new(lobby), star, opts)
	net.poll(w["now"])
	await net.start(lobby, override)
	if net.connection != null:
		net.connection.log_enabled = false
		net.connection.state_changed.connect(func(s: String, r: String) -> void: rec["states"].append([s, r]))
	w["d"][id] = rec
	return rec


func _tick(w: Dictionary, steps: int = 1, step_ms: int = 500) -> void:
	for i in steps:
		w["now"] += step_ms
		for id in w["d"]:
			(w["d"][id]["net"] as CouchLobbySession).poll(w["now"])
		(w["hub"] as _Hub).pump()


func _free(w: Dictionary) -> void:
	for id in w["d"]:
		var net: CouchLobbySession = w["d"][id]["net"]
		net.stop()
		net.free()
	w["d"].clear()


func _net(w: Dictionary, id: String) -> CouchLobbySession:
	return w["d"][id]["net"]


# --- D1 ----------------------------------------------------------------------

func _case_d1_default_routed() -> void:
	var w := _world(["host", "ga"])
	var host := await _driver(w, "host")
	var ga := await _driver(w, "ga")
	_check(_net(w, "host").transport is CouchRoutedTransport and _net(w, "host").transport_kind == CouchSessionTransport.KIND_ROUTED, "D1 the default pick is the routed transport (got %s)" % _net(w, "host").transport_kind)
	_check(not (_net(w, "ga").transport as CouchRoutedTransport).has_star, "D1 no signaling here, so the guest has no star")
	_tick(w, 6)
	_check((_net(w, "ga").transport as CouchRoutedTransport).local_route == "lobby", "D1 the guest is routed to the tunnel")
	_check(_net(w, "host").is_host() and _net(w, "ga").is_active() and not _net(w, "ga").is_host(), "D1 host and guest sessions run")
	_check(ga["snapshots"].has(1), "D1 the guest got the host's baseline (got %s)" % [ga["snapshots"]])
	_check(_net(w, "ga").send_intent({"n": 7}), "D1 the guest's intent is accepted")
	_tick(w, 2)
	_check(host["intents"] == [["ga", 7]], "D1 the host hears the intent once (got %s)" % [host["intents"]])
	_check(_net(w, "host").connection is CouchConnection and _net(w, "host").connection.state == CouchConnection.STATE_LIVE, "D1 the host's connection is live")
	_check(_net(w, "ga").connection.state == CouchConnection.STATE_LIVE, "D1 the guest's connection is live after the baseline (got %s)" % _net(w, "ga").connection.state)
	_check(bool(_net(w, "host").session.get("_connection_bound")) and bool(_net(w, "ga").session.get("_connection_bound")), "D1 the sessions are marked bound (no hand-wired warning)")
	_check(_net(w, "host").connection.get_parent() == _net(w, "host"), "D1 the connection is the driver's child")
	_check(_net(w, "host").process_mode == Node.PROCESS_MODE_ALWAYS, "D1 the driver runs while the game is paused")
	_check(not _net(w, "host").connection.require_datagram, "D1 require_datagram off: the connection doesn't watch for TCP paths")
	_free(w)


# --- D2 ----------------------------------------------------------------------

func _case_d2_waits_for_routes() -> void:
	var w := _world(["host", "ga"])
	var host := await _driver(w, "host", {}, {"probe_ok": true})
	var ga := await _driver(w, "ga", {}, {"probe_ok": true})
	var hub: _Hub = w["hub"]
	_tick(w, 3)
	_check(not _net(w, "host").session.active and host["started"].is_empty(), "D2 no host session while the guest's link is not up")
	var session_frames := hub.log.filter(func(e): return e["event"] == "couch-net").size()
	_check(session_frames == 0, "D2 nothing goes out on the session wire before routes are settled (got %d)" % session_frames)
	hub.set_roster(["host", "ga"])
	_check(host["started"].is_empty(), "D2 a roster change while waiting does not start the session early")
	(w["stars"] as _StarNet).connect_link("ga")
	_tick(w, 4)
	_check(host["started"].size() == 1 and host["ready_at_start"] == [true], "D2 the host's session starts once every guest is routed (got %s / %s)" % [host["started"], host["ready_at_start"]])
	_check((_net(w, "host").transport as CouchRoutedTransport).route_for("ga") == "star", "D2 the guest is on the star")
	_check(ga["snapshots"].has(1) and (w["stars"] as _StarNet).frames_to("ga") > 0, "D2 the baseline reached the guest over the star")
	_free(w)


# --- D3 ----------------------------------------------------------------------

func _case_d3_ready_timeout() -> void:
	# "gx" is in the roster but runs no game, so it never reports a route.
	var w := _world(["host", "gx"])
	var host := await _driver(w, "host", {"ready_timeout_ms": 3000}, {"probe_ok": true})
	_tick(w, 5)
	_check(host["started"].is_empty(), "D3 no start before ready_timeout_ms")
	_tick(w, 1)
	_check(host["started"].size() == 1, "D3 the host starts at ready_timeout_ms anyway (got %s)" % [host["started"]])
	_free(w)


# --- D4 ----------------------------------------------------------------------

func _case_d4_reroute() -> void:
	await _d4_reroute(false, "")
	await _d4_reroute(true, " (queued hub)")


func _d4_reroute(queued: bool, via: String) -> void:
	var w := _world(["host", "ga"], queued)
	var host := await _driver(w, "host", {}, {"probe_ok": true})
	var ga := await _driver(w, "ga", {}, {"probe_ok": true})
	(w["stars"] as _StarNet).connect_link("ga")
	_tick(w, 6)
	var first_epoch: int = _net(w, "host").session.epoch
	_check(host["started"].size() == 1 and ga["snapshots"].has(1), "D4 setup: live on the star" + via)
	(w["stars"] as _StarNet).gap("host", "ga", "rebuild-exhausted")
	_check(_net(w, "host").session.active and _net(w, "host").session.epoch == first_epoch, "D4 nothing moves inside the transport's signal" + via)
	host["world"]["rev"] = 2
	_tick(w, 1)
	_check(host["stopped"] == ["reroute"], "D4 the host stops with reason reroute in its next poll (got %s)%s" % [host["stopped"], via])
	_check(host["started"].size() == 2 and _net(w, "host").session.epoch != first_epoch, "D4 a new epoch starts right after" + via)
	_check((_net(w, "host").transport as CouchRoutedTransport).route_for("ga") == "lobby", "D4 the guest moved to the tunnel" + via)
	_tick(w, 6)
	_check(ga["snapshots"].has(2), "D4 the guest resyncs on the new route (got %s)%s" % [ga["snapshots"], via])
	var states: Array = host["states"]
	_check(states.filter(func(s): return s[0] != CouchConnection.STATE_LIVE).is_empty() and _net(w, "host").connection.state == CouchConnection.STATE_LIVE, "D4 the host's connection stays live through the reroute (got %s)%s" % [states, via])
	_check(_net(w, "ga").send_intent({"n": 9}), "D4 the guest sends after the reroute" + via)
	_tick(w, 2)
	_check(host["intents"].has(["ga", 9]), "D4 the host hears it on the tunnel" + via)
	_free(w)


# --- D13 ---------------------------------------------------------------------

func _case_d13_rerouted_guest_left() -> void:
	var w := _world(["host", "ga", "gb"])
	# Two input slots: a guest leaving frees its slot, the epoch runs on.
	var host := await _driver(w, "host", {"policy": _policy(2)}, {"probe_ok": true})
	await _driver(w, "ga", {"policy": _policy(2)}, {"probe_ok": true})
	var gb := await _driver(w, "gb", {"policy": _policy(2)}, {"probe_ok": true})
	(w["stars"] as _StarNet).connect_link("ga")
	(w["stars"] as _StarNet).connect_link("gb")
	_tick(w, 6)
	var first_epoch: int = _net(w, "host").session.epoch
	_check(host["started"].size() == 1 and gb["snapshots"].has(1), "D13 setup: live on the star")
	(w["stars"] as _StarNet).gap("host", "ga", "rebuild-exhausted")
	(w["hub"] as _Hub).set_roster(["host", "gb"])
	var routed: CouchRoutedTransport = _net(w, "host").transport
	_check(routed.pending_reroutes().is_empty(), "D13 the guest that left is no longer pending (got %s)" % [routed.pending_reroutes()])
	_tick(w, 2)
	_check(not host["stopped"].has("reroute"), "D13 the host doesn't stop reroute with nothing to move (got %s)" % [host["stopped"]])
	_check(_net(w, "host").session.active and _net(w, "host").session.epoch == first_epoch, "D13 the epoch carries on (got %d, was %d)" % [_net(w, "host").session.epoch, first_epoch])
	_check(routed.route_for("gb") == "star", "D13 the other guest stays on the star (got %s)" % routed.route_for("gb"))
	_free(w)


# --- D5 ----------------------------------------------------------------------

func _case_d5_refusals() -> void:
	# From pick(): require_datagram, and this machine has no signaling.
	var w := _world(["host", "ga"])
	var ga := await _driver(w, "ga", {"require_datagram": true})
	_check(ga["refused"].size() == 1 and not str(ga["refused"][0]).is_empty(), "D5 pick()'s refusal reaches transport_refused (got %s)" % [ga["refused"]])
	_check(_net(w, "ga").session == null and _net(w, "ga").transport == null and _net(w, "ga").connection == null, "D5 nothing starts after a refusal")
	_free(w)
	# From the host: require_datagram, and the guest's probe failed.
	w = _world(["host", "ga"])
	var host := await _driver(w, "host", {}, {"probe_ok": true, "options": {"require_datagram": true}})
	ga = await _driver(w, "ga", {}, {"probe_ok": false, "options": {"require_datagram": true}})
	_tick(w, 4)
	_check(ga["refused"] == ["webrtc-blocked:test"], "D5 the host's refusal reaches the guest's transport_refused (got %s)" % [ga["refused"]])
	_check(not ga["snapshots"].has(1), "D5 a refused guest gets no gameplay")
	_free(w)
	# The driver passes require_datagram on to its connection.
	w = _world(["host"])
	await _driver(w, "host", {"require_datagram": true}, {"probe_ok": true})
	_check(_net(w, "host").connection != null and _net(w, "host").connection.require_datagram, "D5 require_datagram reaches the driver's connection")
	_free(w)


# --- D6 ----------------------------------------------------------------------

func _case_d6_drop_in() -> void:
	var w := _world(["host", "ga"])
	var host := await _driver(w, "host", {"drop_in": true, "policy": _policy(2)})
	await _driver(w, "ga", {"policy": _policy(2)})
	_tick(w, 6)
	var epoch: int = _net(w, "host").session.epoch
	_check(host["joined"] == [["ga", 1]], "D6 setup: ga holds slot 1")
	(w["hub"] as _Hub).set_roster(["host"])
	_tick(w, 2)
	_check(host["stopped"].is_empty() and _net(w, "host").session.active and _net(w, "host").session.epoch == epoch, "D6 drop_in: a host left alone keeps its session and epoch (stopped %s)" % [host["stopped"]])
	_check(host["left"] == [["ga", 1]], "D6 the leaver's slot is freed (got %s)" % [host["left"]])
	_check(_net(w, "host").connection.state == CouchConnection.STATE_LIVE, "D6 the host is live while it waits")
	host["world"]["rev"] = 5
	w["lobby"]["gb"] = (w["hub"] as _Hub).endpoint("gb", false)
	(w["hub"] as _Hub).set_roster(["host", "gb"])
	var gb := await _driver(w, "gb", {"policy": _policy(2)})
	_tick(w, 6)
	_check(host["joined"] == [["ga", 1], ["gb", 1]] and _net(w, "host").session.epoch == epoch, "D6 the next arrival takes the free slot under the same epoch (got %s)" % [host["joined"]])
	_check(gb["snapshots"].has(5), "D6 the arrival gets the running world (got %s)" % [gb["snapshots"]])
	_check(host["started"].size() == 1, "D6 the host never restarted")
	_free(w)
	# Without drop_in the host stops.
	w = _world(["host", "ga"])
	host = await _driver(w, "host", {"policy": _policy(2)})
	await _driver(w, "ga", {"policy": _policy(2)})
	_tick(w, 6)
	(w["hub"] as _Hub).set_roster(["host"])
	_tick(w, 1)
	_check(host["stopped"] == ["roster-too-small"], "D6 without drop_in a host left alone stops (got %s)" % [host["stopped"]])
	_free(w)
	# One input slot: drop_in is ignored (with a warning).
	w = _world(["host", "ga"])
	host = await _driver(w, "host", {"drop_in": true})
	await _driver(w, "ga")
	_tick(w, 6)
	(w["hub"] as _Hub).set_roster(["host"])
	_tick(w, 1)
	_check(host["stopped"] == ["authorized-peer-left"], "D6 drop_in needs more than one slot (got %s)" % [host["stopped"]])
	_free(w)
	# A teardown that loses the host itself still stops.
	w = _world(["host", "ga"])
	host = await _driver(w, "host", {"drop_in": true, "policy": _policy(2)})
	await _driver(w, "ga", {"policy": _policy(2)})
	_tick(w, 6)
	(w["hub"] as _Hub).set_roster([])
	_tick(w, 1)
	_check(host["stopped"] == ["roster-too-small"], "D6 a roster without the host still stops (got %s)" % [host["stopped"]])
	_free(w)


# --- D7 ----------------------------------------------------------------------

func _case_d7_pause_on_drop() -> void:
	var w := _world(["host", "ga"])
	var host := await _driver(w, "host", {"pause_on_drop": true, "policy": _policy(2)})
	var ga := await _driver(w, "ga", {"pause_on_drop": true, "policy": _policy(2)})
	_tick(w, 6)
	_check(host["pauses"].is_empty() and not _net(w, "host").paused, "D7 no pause while everyone is here")
	var hub: _Hub = w["hub"]
	hub.set_status("ga", "disconnected")
	_tick(w, 18)
	_check(host["pauses"].is_empty(), "D7 no pause in the first 10 quiet seconds")
	_tick(w, 3)
	_check(host["pauses"] == [[true, CouchLobbySession.PAUSE_PLAYER_AWAY]] and _net(w, "host").paused, "D7 the host pauses while a slotted guest is away (got %s)" % [host["pauses"]])
	hub.set_status("ga", "playing")
	_tick(w, 1)
	_check(host["pauses"].back() == [false, ""] and not _net(w, "host").paused, "D7 the host resumes when the guest is back (got %s)" % [host["pauses"]])
	# The guest's own resync after its away paused it too; look from here on.
	var before: int = ga["pauses"].size()
	_check(not _net(w, "ga").paused, "D7 setup: the guest is not paused")
	(w["lobby"]["ga"] as _HubLobby).state_changed.emit("reconnecting")
	_check(ga["pauses"].slice(before) == [[true, CouchLobbySession.PAUSE_RECONNECTING]], "D7 a guest pauses while its connection is reconnecting (got %s)" % [ga["pauses"].slice(before)])
	(w["lobby"]["ga"] as _HubLobby).state_changed.emit("joined")
	_check(ga["pauses"].back() == [false, ""], "D7 and resumes when it is back (got %s)" % [ga["pauses"]])
	hub.set_status("ga", "disconnected")
	_tick(w, 21)
	_check(_net(w, "host").paused, "D7 setup: paused again")
	_net(w, "host").stop()
	_check(host["pauses"].back() == [false, ""] and not _net(w, "host").paused, "D7 stop() lifts the pause")
	_free(w)
	# Off by default.
	w = _world(["host", "ga"])
	host = await _driver(w, "host", {"policy": _policy(2)})
	await _driver(w, "ga", {"policy": _policy(2)})
	_tick(w, 6)
	(w["hub"] as _Hub).set_status("ga", "disconnected")
	_tick(w, 24)
	_check(host["pauses"].is_empty() and _net(w, "host").connection.get_player_state("ga") == CouchConnection.PLAYER_AWAY, "D7 without pause_on_drop an away guest pauses nothing")
	_free(w)


# --- D8 ----------------------------------------------------------------------

func _case_d8_forwarded() -> void:
	var w := _world(["host", "ga"])
	var host := await _driver(w, "host", {"policy": _policy(2)})
	var ga := await _driver(w, "ga", {"policy": _policy(2)})
	_tick(w, 6)
	_check(host["hellos"].has("ga"), "D8 hello_received is forwarded")
	_check(host["joined"] == [["ga", 1]], "D8 player_joined is forwarded")
	_net(w, "ga").session.local_slot_changed.emit(1, 2)
	_net(w, "ga").session.held_intents_dropped.emit(3, "expired")
	_check(ga["slot_changes"] == [[1, 2]] and ga["dropped"] == [[3, "expired"]], "D8 local_slot_changed and held_intents_dropped are forwarded")
	(w["hub"] as _Hub).set_roster(["host"])
	_tick(w, 1)
	_check(host["left"].is_empty() and host["stopped"] == ["roster-too-small"], "D8 setup check: roster-too-small frees no slot without drop_in")
	_free(w)


# --- D9 ----------------------------------------------------------------------

func _case_d9_stop() -> void:
	var w := _world(["host", "ga"])
	var host := await _driver(w, "host")
	await _driver(w, "ga")
	_tick(w, 6)
	var net := _net(w, "host")
	var lobby: _HubLobby = w["lobby"]["host"]
	var routed: CouchRoutedTransport = net.transport
	var old_connection := net.connection
	net.stop()
	_check(not net.is_active() and net.session == null and net.transport == null, "D9 stop releases the session and transport")
	_check(not routed.is_ready(), "D9 the transport is closed")
	_check(not lobby.players_changed.is_connected(net._reevaluate) and not lobby.state_changed.is_connected(net._reevaluate), "D9 the lobby signals are released")
	_check(old_connection.state == CouchConnection.STATE_ENDED and old_connection.end_reason == CouchConnection.END_LEFT, "D9 the connection ends left and stays readable")
	_check(not lobby.players_changed.is_connected(old_connection._on_players), "D9 the connection lets go of the lobby")
	net.stop()
	_check(net.connection == old_connection, "D9 a second stop is a no-op")
	await net.start(lobby)
	_check(net.session != null and net.connection != old_connection and net.connection.state == CouchConnection.STATE_CONNECTING, "D9 a second start builds a fresh session and connection")
	_tick(w, 6)
	_check(host["started"].size() == 2, "D9 the restarted host runs again")
	_free(w)


# --- D10 ---------------------------------------------------------------------

func _case_d10_steam() -> void:
	var hub := _Hub.new()
	var lobby := _SteamLobby.new(hub, "host", true)
	hub.endpoints["host"] = lobby
	hub.set_roster(["host"])
	var picked: Dictionary = await CouchSessionTransport.pick(lobby, null, CouchSessionTransport.PREFER_ROUTED)
	_check(picked.kind == CouchSessionTransport.KIND_LOBBY and picked.transport is CouchLobbyTransport, "D10 Steam keeps its lobby wire under PREFER_ROUTED (got %s)" % picked.kind)
	picked.transport.close()


# --- D11 ---------------------------------------------------------------------

func _case_d11_clock_at_bind() -> void:
	# Well past 0, so a timer started from 0 would already have run out.
	var w := _world(["host", "ga"])
	w["now"] = 50_000
	var hub: _Hub = w["hub"]
	hub.set_status("ga", "disconnected")
	await _driver(w, "host")
	var connection := _net(w, "host").connection
	_tick(w, 1)
	_check(connection.get_player_state("ga") == CouchConnection.PLAYER_CONNECTED, "D11 a guest away when the driver starts isn't away at its first poll (got %s)" % connection.get_player_state("ga"))
	_tick(w, 18)
	_check(connection.get_player_state("ga") == CouchConnection.PLAYER_CONNECTED, "D11 nor inside the 10 s quiet stretch")
	_tick(w, 2)
	_check(connection.get_player_state("ga") == CouchConnection.PLAYER_AWAY, "D11 the guest is away once the quiet stretch from start has run (got %s)" % connection.get_player_state("ga"))
	_free(w)
	# A guest leaves the game before the driver's first poll after start().
	w = _world(["host", "ga"])
	w["now"] = 50_000
	await _driver(w, "host")
	connection = _net(w, "host").connection
	(w["hub"] as _Hub).set_status("ga", "lobby")
	_tick(w, 1)
	_check(connection.get_player_state("ga") == CouchConnection.PLAYER_CONNECTED, "D11 a guest who leaves the game before the first poll isn't gone at once (got %s)" % connection.get_player_state("ga"))
	_tick(w, 4)
	_check(connection.get_player_state("ga") == CouchConnection.PLAYER_CONNECTED, "D11 nor inside the 3 s settle")
	_tick(w, 1)
	_check(connection.get_player_state("ga") == CouchConnection.PLAYER_GONE, "D11 the guest is gone once the settle from its lobby read has run (got %s)" % connection.get_player_state("ga"))
	_free(w)


# --- D12 ---------------------------------------------------------------------

func _case_d12_host_role_moves() -> void:
	var w := _world(["host", "ga", "gb"])
	await _driver(w, "host", {"policy": _policy(2)})
	var ga := await _driver(w, "ga", {"policy": _policy(2)})
	var gb := await _driver(w, "gb", {"policy": _policy(2)})
	_tick(w, 6)
	_check(_net(w, "ga").connection.state == CouchConnection.STATE_LIVE and _net(w, "gb").connection.state == CouchConnection.STATE_LIVE, "D12 setup: both guests are live")
	# The host leaves: its game stops, and the platform passes the role to ga.
	var old_host := _net(w, "host")
	old_host.stop()
	old_host.free()
	w["d"].erase("host")
	var ga_starts: int = ga["started"].size()
	var gb_snapshots: int = gb["snapshots"].size()
	var ga_lobby: _HubLobby = w["lobby"]["ga"]
	var ga_connection := _net(w, "ga").connection
	(w["hub"] as _Hub).move_host("ga", ["ga", "gb"])
	_tick(w, 4)
	for id in ["ga", "gb"]:
		var c := _net(w, id).connection
		_check(c.state == CouchConnection.STATE_ENDED and c.end_reason == CouchConnection.END_HOST_LEFT and CouchConnection.describe_end(c.end_reason, c._host_name) == "host left the game", "D12 %s's connection ends host-left, named for the old host (got %s %s %s)" % [id, c.state, c.end_reason, c._host_name])
	_check(not ga["states"].has([CouchConnection.STATE_RECONNECTING, "role-changed"]), "D12 the new host is never reconnecting role-changed (got %s)" % [ga["states"]])
	_check(ga["started"].size() == ga_starts, "D12 the new host's driver starts no host session after the move (got %s)" % [ga["started"]])
	_check(gb["snapshots"].size() == gb_snapshots, "D12 the other guest gets no world from the new host (got %s)" % [gb["snapshots"]])
	for id in ["ga", "gb"]:
		var net := _net(w, id)
		_check(net.session == null and net.transport == null and not net.is_active(), "D12 %s's driver stops its session and transport on host-left" % id)
		_check(w["d"][id]["stopped"].has("host-left") and not w["d"][id]["stopped"].has("stopped"), "D12 %s's game hears session_stopped(host-left) (got %s)" % [id, w["d"][id]["stopped"]])
	_check(_net(w, "ga").connection == ga_connection and ga_connection.end_reason == CouchConnection.END_HOST_LEFT, "D12 the ended connection stays readable")
	var ga_lobby_now: Object = w["lobby"]["ga"]
	await _net(w, "ga").start(ga_lobby_now)
	_check(not ga_lobby.players_changed.is_connected(ga_connection._on_players), "D12 and lets go of the lobby at the next start")
	# A new match: both start again under ga, the host now.
	await _net(w, "ga").start(ga_lobby)
	await _net(w, "gb").start(w["lobby"]["gb"])
	_tick(w, 6)
	_check(_net(w, "ga").is_host() and _net(w, "gb").is_active() and _net(w, "gb").connection.state == CouchConnection.STATE_LIVE, "D12 a second start() after host-left runs a new match under the new host")
	_free(w)
	# No role move: the host's row just goes (off the web). The session stops
	# host-left mid-evaluate; the driver stops at its next poll.
	w = _world(["host", "ga"])
	await _driver(w, "host")
	var gc := await _driver(w, "ga")
	_tick(w, 6)
	old_host = _net(w, "host")
	old_host.stop()
	old_host.free()
	w["d"].erase("host")
	(w["hub"] as _Hub).set_roster(["ga"])
	_check(_net(w, "ga").connection.end_reason == CouchConnection.END_HOST_LEFT and gc["stopped"] == ["host-left"], "D12 a host who left with no role move: host-left (got %s / %s)" % [_net(w, "ga").connection.end_reason, gc["stopped"]])
	_tick(w, 1)
	_check(_net(w, "ga").session == null and _net(w, "ga").transport == null, "D12 and the driver stops at its next poll")
	_free(w)
	# A game that starts a new match from its session_stopped handler.
	w = _world(["host", "ga", "gb"])
	await _driver(w, "host", {"policy": _policy(2)})
	for id in ["ga", "gb"]:
		await _driver(w, id, {"policy": _policy(2)})
	_tick(w, 6)
	var restarted: Array = []
	for id in ["ga", "gb"]:
		var net := _net(w, id)
		var lobby: _HubLobby = w["lobby"][id]
		net.session_stopped.connect(func(reason: String) -> void:
			if reason == "host-left":
				restarted.append(id)
				net.start(lobby))
	old_host = _net(w, "host")
	old_host.stop()
	old_host.free()
	w["d"].erase("host")
	(w["hub"] as _Hub).move_host("ga", ["ga", "gb"])
	_tick(w, 8)
	_check(restarted.size() == 2 and _net(w, "ga").is_host() and _net(w, "gb").is_active() and _net(w, "gb").connection.state == CouchConnection.STATE_LIVE, "D12 start() from the session_stopped(host-left) handler runs a new match under the new host (got %s, ga host %s, gb %s)" % [restarted, _net(w, "ga").is_host(), _net(w, "gb").connection.state])
	_free(w)


# --- D14, D15: a guest and a silent host -------------------------------------

const EPOCH := 1_750_000_000_123

## A started guest on the tunnel, whose host runs no driver: `_from_host` hands
## it a frame as the host would send it.
func _lone_guest() -> Dictionary:
	var w := _world(["host", "ga"])
	await _driver(w, "ga", {"prefer": CouchSessionTransport.PREFER_LOBBY, "policy": _policy(1)})
	_tick(w, 1)
	return w


func _from_host(w: Dictionary, kind: String, seq: int, body: Dictionary, epoch := EPOCH) -> void:
	(w["hub"] as _Hub).route("host", "couch-net", CouchEnvelope.to_json_frame(CouchEnvelope.make(kind, epoch, seq, body)), {"user_id": "ga"})


func _host_hello(w: Dictionary, epoch := EPOCH, slot := 1, seq := 1, reconnect := false) -> void:
	var body := {"role": "host", "slots": {"host": 0, "ga": slot}, "authorizedGuest": "ga", "name": "H"}
	if reconnect:
		body["reconnect"] = true
	_from_host(w, "hello", seq, body, epoch)


func _host_world(w: Dictionary, seq: int, rev: int, epoch := EPOCH) -> void:
	_from_host(w, "snapshot", seq, {"couch": "world", "body": {"rev": rev}}, epoch)


func _host_update(w: Dictionary, seq: int, rev: int, epoch := EPOCH) -> void:
	_from_host(w, "snapshot", seq, {"couch": "update", "body": {"rev": rev}}, epoch)


## Frames of `kind` ga sent since the last call.
func _sent(w: Dictionary, kind: String) -> int:
	var hub: _Hub = w["hub"]
	var n := hub.log.filter(func(e): return e["from"] == "ga" and e["event"] == "couch-net" and CouchEnvelope.from_json_frame(e["data"]).envelope.kind == kind).size()
	hub.log.clear()
	return n


func _case_d14_world_mark() -> void:
	# Hello, then changes, then the world.
	var w := await _lone_guest()
	var ga: Dictionary = w["d"]["ga"]
	var c := _net(w, "ga").connection
	_host_hello(w)
	_host_update(w, 1, 7)
	_check(c.state == CouchConnection.STATE_SYNCING and ga["snapshots"].is_empty(), "D14 a change before the world is not delivered and the guest is syncing (got %s %s)" % [c.state, ga["snapshots"]])
	_from_host(w, "snapshot", 2, {"rev": 8})
	_check(c.state == CouchConnection.STATE_SYNCING and ga["snapshots"].is_empty(), "D14 nor is a body with no mark a world")
	_sent(w, "state")
	_check(_net(w, "ga").send_state("cell", 1), "D14 setup: a state move is kept")
	_check(_sent(w, "state") == 0, "D14 a state move waits for the world, not for a change")
	_host_world(w, 3, 5)
	_check(c.state == CouchConnection.STATE_LIVE and ga["snapshots"] == [5], "D14 the world makes it live, without the mark (got %s %s)" % [c.state, ga["snapshots"]])
	_check(_sent(w, "state") == 1, "D14 and the state move goes out")
	_host_update(w, 4, 9)
	_check(ga["snapshots"] == [5, 9], "D14 a change after the world is delivered (got %s)" % [ga["snapshots"]])
	# A link reset: syncing again, and held intents wait for the world.
	_host_hello(w, EPOCH, 1, 2, true)
	_check(c.state == CouchConnection.STATE_SYNCING, "D14 a link reset needs the world again (got %s)" % c.state)
	_sent(w, "intent")
	_check(_net(w, "ga").send_intent({"n": 1}), "D14 setup: an intent is held")
	_host_update(w, 5, 10)
	_check(_sent(w, "intent") == 0 and ga["snapshots"] == [5, 9], "D14 a change releases no held intent")
	_host_world(w, 6, 11)
	_check(_sent(w, "intent") == 1 and c.state == CouchConnection.STATE_LIVE, "D14 the world does")
	_free(w)
	# The world first.
	w = await _lone_guest()
	ga = w["d"]["ga"]
	_host_world(w, 1, 5)
	_host_world(w, 2, 6)
	_check(ga["snapshots"].is_empty() and ga["started"].is_empty(), "D14 no world from a session the guest has not joined")
	_host_hello(w)
	_check(ga["snapshots"] == [6] and _net(w, "ga").connection.state == CouchConnection.STATE_LIVE, "D14 the latest early world is delivered with its hello (got %s)" % [ga["snapshots"]])
	_free(w)
	w = await _lone_guest()
	ga = w["d"]["ga"]
	_host_world(w, 1, 5)
	_host_update(w, 2, 6)
	_host_hello(w)
	_check(ga["snapshots"].is_empty() and _net(w, "ga").connection.state == CouchConnection.STATE_SYNCING, "D14 a change after an early world voids it (got %s)" % [ga["snapshots"]])
	_free(w)
	w = await _lone_guest()
	ga = w["d"]["ga"]
	_host_world(w, 1, 5)
	_host_hello(w, EPOCH + 1)
	_check(ga["started"] == [EPOCH + 1] and ga["snapshots"].is_empty(), "D14 another epoch's early world is not this session's (got %s)" % [ga["snapshots"]])
	_free(w)


func _case_d15_world_asks() -> void:
	for slot in [1, -1]:
		var w := await _lone_guest()
		var ga: Dictionary = w["d"]["ga"]
		var net := _net(w, "ga")
		var old := net.connection
		_host_hello(w, EPOCH, slot)
		_sent(w, "hello")
		var asked: Array = []
		for i in 253:
			_tick(w, 1, 250)
			if _sent(w, "hello") > 0:
				asked.append((i + 1) * 250)
		_check(asked == [500, 1500, 3500, 7500, 15500, 31500], "D15 slot %d: six asks, each wait twice the last (got %s)" % [slot, asked])
		_check(old.state == CouchConnection.STATE_SYNCING, "D15 slot %d: still syncing at 63.25 s" % slot)
		_tick(w, 1, 250)
		_check(old.state == CouchConnection.STATE_ENDED and old.end_reason == CouchConnection.END_CONNECTION_LOST, "D15 slot %d: connection-lost at 63.5 s (got %s %s)" % [slot, old.state, old.end_reason])
		_check(ga["stopped"] == ["connection-lost"] and net.session == null and net.transport == null, "D15 slot %d: the session and transport go with it (got %s)" % [slot, ga["stopped"]])
		_check(not net.send_intent({"n": 1}), "D15 slot %d: nothing more is sent" % slot)
		_host_world(w, 1, 5)
		_check(ga["snapshots"].is_empty(), "D15 slot %d: a world too late reaches nobody" % slot)
		_tick(w, 20)
		_check(_sent(w, "hello") == 0, "D15 slot %d: no more asks" % slot)
		await net.start(w["lobby"]["ga"])
		_host_hello(w, EPOCH + 1)
		_host_world(w, 1, 6, EPOCH + 1)
		_check(net.connection != old and net.connection.state == CouchConnection.STATE_LIVE and ga["snapshots"] == [6], "D15 slot %d: start() begins a new match" % slot)
		_free(w)
	# A handler of the end that starts the next match itself keeps it.
	var w := await _lone_guest()
	var net := _net(w, "ga")
	net.connection.state_changed.connect(func(s: String, _r: String) -> void:
		if s == CouchConnection.STATE_ENDED:
			net.stop()
			net.start(w["lobby"]["ga"]))
	_host_hello(w)
	_tick(w, 128)
	_check(net.session != null and net.connection.state == CouchConnection.STATE_CONNECTING, "D15 a match started from the end's handler is kept (got %s)" % net.connection.state)
	_free(w)


# --- D16 ---------------------------------------------------------------------

func _case_d16_world_to_one() -> void:
	var w := _world(["host", "ga", "gb"])
	var host := await _driver(w, "host", {"policy": _policy(2)})
	var ga := await _driver(w, "ga", {"policy": _policy(2)})
	var gb := await _driver(w, "gb", {"policy": _policy(2)})
	_tick(w, 6)
	var before := [ga["snapshots"].size(), gb["snapshots"].size()]
	host["world"]["rev"] = 8
	_check(_net(w, "ga").session.hello_again() and not _net(w, "host").session.hello_again(), "D16 a guest can say hello again, a host can't")
	_tick(w, 1)
	_check(ga["snapshots"].size() == before[0] + 1 and ga["snapshots"].back() == 8 and gb["snapshots"].size() == before[1], "D16 the world goes to the guest that said hello alone (got %s / %s)" % [ga["snapshots"], gb["snapshots"]])
	(w["hub"] as _Hub).log.clear()
	_net(w, "host").send_snapshot({"rev": 9})
	var sent: Array = (w["hub"] as _Hub).log.map(func(e): return CouchEnvelope.from_json_frame(e["data"]).envelope.body.get("couch"))
	_check(sent == ["update", "update"] and gb["snapshots"].back() == 9, "D16 what the game sends beside its snapshot_provider is a change (got %s)" % [sent])
	_free(w)
	# No snapshot_provider.
	w = _world(["host", "ga"])
	host = await _driver(w, "host")
	_net(w, "host").snapshot_provider = Callable()
	await _driver(w, "ga")
	_tick(w, 6)
	var hellos: int = host["hellos"].size()
	_tick(w, 200)
	var c := _net(w, "ga").connection
	_check(host["hellos"].size() == hellos and c.state == CouchConnection.STATE_SYNCING, "D16 with no snapshot_provider the guest stops asking and waits, 100 s on (got %d more, %s)" % [host["hellos"].size() - hellos, c.state])
	_net(w, "host").send_snapshot({"rev": 3})
	_check(c.state == CouchConnection.STATE_LIVE and w["d"]["ga"]["snapshots"] == [3], "D16 then each send_snapshot is the world (got %s)" % c.state)
	_free(w)


# --- D17, D18, D19 -----------------------------------------------------------

func _roles(w: Dictionary, roles: Dictionary) -> void:
	var hub: _Hub = w["hub"]
	hub.roles = roles
	for id in roles:
		if roles[id] == "host":
			hub.host_id = id
	hub.set_roster(roles.keys())


func _case_d17_role_changes() -> void:
	var w := _world(["host"])
	_roles(w, {"host": ""})
	var host := await _driver(w, "host")
	var net := _net(w, "host")
	var connection := net.connection
	var first := net.transport
	_tick(w, 4)
	_check(not net.is_active(), "D17 a solo player with no role runs no session")
	w["lobby"]["ga"] = (w["hub"] as _Hub).endpoint("ga", false)
	_roles(w, {"host": "host", "ga": "guest"})
	var ga := await _driver(w, "ga")
	_tick(w, 8)
	_check(net.is_host() and net.transport != first and not (first as CouchRoutedTransport).is_ready(), "D17 it becomes the host on a new transport")
	_check((net.transport as CouchRoutedTransport).route_for("ga") == "lobby" and ga["snapshots"].has(1), "D17 the guest is routed and gets the world")
	_check(net.connection == connection and connection.state == CouchConnection.STATE_LIVE, "D17 on the same connection (got %s)" % connection.state)
	# The guest goes and the role is given to nobody.
	var transport := net.transport
	_roles(w, {"host": ""})
	_tick(w, 8)
	_check(net.transport == transport and not host["stopped"].has("role-changed") and connection.state == CouchConnection.STATE_LIVE, "D17 a host left alone whose role goes to nobody stays the host (got %s)" % [host["stopped"]])
	w["lobby"]["gb"] = (w["hub"] as _Hub).endpoint("gb", false)
	_roles(w, {"host": "host", "gb": "guest"})
	var gb := await _driver(w, "gb")
	_tick(w, 8)
	_check(net.is_host() and gb["snapshots"].has(1), "D17 and hosts the next guest")
	_free(w)
	# A guest saying hello to a host that never started becomes the host; the
	# game stops, or starts for itself, from the role change's stop.
	for answer in ["stop", "start"]:
		w = _world(["host", "ga", "gb"])
		ga = await _driver(w, "ga", {"ready_timeout_ms": 0})
		_tick(w, 1)
		net = _net(w, "ga")
		connection = net.connection
		var lobby: Object = w["lobby"]["ga"]
		net.session_stopped.connect(func(reason: String) -> void:
			if reason == "role-changed" and answer == "stop":
				net.stop()
			elif reason == "role-changed":
				net.start(lobby))
		_roles(w, {"ga": "host", "gb": "guest"})
		_tick(w, 12)
		_check(ga["stopped"] == ["role-changed"], "D17 %s: one stop, role-changed (got %s)" % [answer, ga["stopped"]])
		if answer == "stop":
			_check(net.session == null and net.transport == null and connection.end_reason == CouchConnection.END_LEFT, "D17 stop() from it wins; the connection ends left (got %s)" % connection.end_reason)
		else:
			_check(net.is_host() and net.connection != connection and ga["started"].size() == 1, "D17 start() from it is the start that stays (got %s)" % [ga["started"]])
		_free(w)


func _case_d18_ended_stays_ended() -> void:
	var w := _world(["host", "ga", "gb"])
	var ga := await _driver(w, "ga", {"ready_timeout_ms": 0})
	_tick(w, 1)
	var net := _net(w, "ga")
	var connection := net.connection
	connection.fail()
	_roles(w, {"ga": "host", "gb": "guest"})
	_tick(w, 12)
	_check(connection.state == CouchConnection.STATE_ENDED and connection.end_reason == CouchConnection.END_CONNECTION_LOST and net.connection == connection, "D18 an ended connection stays ended (got %s)" % connection.end_reason)
	_check(net.session == null and net.transport == null and ga["stopped"] == ["connection-lost"] and ga["started"].is_empty(), "D18 the old role's session goes and nothing starts (got %s %s)" % [ga["stopped"], ga["started"]])
	await net.start(w["lobby"]["ga"])
	_tick(w, 12)
	_check(net.is_host(), "D18 until the game calls start()")
	_free(w)
	# No pick is made for it.
	w = _world(["host"])
	_roles(w, {"host": ""})
	var over := await _held_driver(w)
	over.release()
	_tick(w, 1)
	over.connection.fail()
	_roles(w, {"host": "host", "ga": "guest"})
	_tick(w, 2)
	_check(over.picks == 1 and over.session == null, "D18 nor is a transport picked for it (got %d)" % over.picks)
	_free(w)
	# It ends while the pick for the new role runs.
	w = _world(["host"])
	_roles(w, {"host": ""})
	var held := await _held_driver(w)
	held.release()
	_tick(w, 1)
	connection = held.connection
	_roles(w, {"host": "host", "ga": "guest"})
	_check(held.session == null and held.picks == 2, "D18 setup: the pick for the new role runs (got %d)" % held.picks)
	connection.fail()
	held.release()
	_tick(w, 4)
	_check(held.session == null and connection.end_reason == CouchConnection.END_CONNECTION_LOST and held.made.back().is_ready() == false, "D18 a connection that ends during that pick starts nothing either")
	_free(w)


func _held_driver(w: Dictionary) -> _HeldDriver:
	var net := _HeldDriver.new()
	net.snapshot_provider = func() -> Dictionary: return {"rev": 1}
	net.poll(w["now"])
	net.start(w["lobby"]["host"])
	w["d"]["host"] = {"net": net}
	return net


func _case_d20_connection_ends_session() -> void:
	for role in ["host", "ga"]:
		var w := _world(["host", "ga"])
		for id in ["host", "ga"]:
			await _driver(w, id, {"ready_timeout_ms": 0})
		_tick(w, 12)
		var net := _net(w, role)
		var connection := net.connection
		var seen: Array = w["d"][role]["stopped"]
		_check(connection.state == CouchConnection.STATE_LIVE and seen.is_empty(), "D20 %s: the match runs first" % role)
		var heard := []
		connection.state_changed.connect(func(s: String, _r: String) -> void: heard.append([s, net.is_active(), net.session.send_intent({"a": 1}), seen.duplicate()]))
		connection.fail()
		_check(heard == [[CouchConnection.STATE_ENDED, false, false, []]], "D20 %s: the session is halted when the game hears ended, and told stopped after (got %s)" % [role, heard])
		_check(seen == ["connection-lost"] and net.session == null and net.transport == null and net.connection == connection, "D20 %s: then at once it stops with the connection's end reason (got %s)" % [role, seen])
		_check(not net.send_intent({"a": 1}) and not net.send_snapshot({"a": 1}), "D20 %s: and sends nothing more" % role)
		await net.start(w["lobby"][role])
		_tick(w, 14)
		_check(net.is_active() and net.connection.state == CouchConnection.STATE_LIVE, "D20 %s: start() begins a new match (got %s)" % [role, net.connection.state])
		if role == "ga":
			# In the same room, under the same host: the host takes what it sends.
			for i in 2:
				net.send_intent({"n": i})
				_tick(w, 1)
			_check(w["d"]["host"]["intents"].slice(-2) == [["ga", 0], ["ga", 1]], "D20 ga: the host takes the new match's intents (got %s)" % [w["d"]["host"]["intents"]])
			net.stop()
			await net.start(w["lobby"]["ga"])
			_tick(w, 14)
			net.send_intent({"n": 2})
			_tick(w, 1)
			_check(w["d"]["host"]["intents"].back() == ["ga", 2], "D20 ga: also after stop() and start() (got %s)" % [w["d"]["host"]["intents"]])
		_free(w)
	# The roster comes first: no poll between.
	var w := _world(["host", "ga", "gb"])
	var ga := await _driver(w, "ga", {"ready_timeout_ms": 0})
	_tick(w, 1)
	_net(w, "ga").connection.fail()
	_roles(w, {"ga": "host", "gb": "guest"})
	_check(_net(w, "ga").session == null and ga["started"].is_empty(), "D20 a roster that comes before the poll stops it too, and starts nothing")
	_free(w)
	# The game leaves through the connection.
	w = _world(["host", "ga"])
	var host := await _driver(w, "host", {"ready_timeout_ms": 0})
	_tick(w, 12)
	_net(w, "host").connection.close()
	_tick(w, 1)
	_check(host["stopped"] == ["left"] and _net(w, "host").session == null, "D20 its own close() stops the session left (got %s)" % [host["stopped"]])
	_free(w)


## A handler that stops the driver: the stopped session starts, sends and
## delivers nothing more.
func _case_d21_handlers_have_the_last_word() -> void:
	for state in [CouchConnection.STATE_SYNCING, CouchConnection.STATE_LIVE]:
		var w := _world(["host", "ga"])
		var ga := await _driver(w, "ga", {"ready_timeout_ms": 0})
		var net := _net(w, "ga")
		net.connection.state_changed.connect(func(s: String, _r: String) -> void:
			if s == state:
				net.stop())
		await _driver(w, "host", {"ready_timeout_ms": 0})
		_tick(w, 12)
		_check(net.session == null and ga["snapshots"].is_empty() and ga["started"].size() == (0 if state == CouchConnection.STATE_SYNCING else 1), "D21 a stop on %s: no start or world after it (got %s %s)" % [state, ga["started"], ga["snapshots"]])
		_free(w)
	# The next guest gets no session from a host that stopped as its guest left.
	var w := _world(["host", "ga", "gb"])
	var host := await _driver(w, "host", {"ready_timeout_ms": 0})
	for id in ["ga", "gb"]:
		await _driver(w, id, {"ready_timeout_ms": 0})
	_tick(w, 12)
	var net := _net(w, "host")
	var starts: int = host["started"].size()
	net.session_stopped.connect(func(reason: String) -> void:
		if reason == "authorized-peer-left":
			net.stop())
	_roles(w, {"host": "host", "ga": "", "gb": "guest"})
	_tick(w, 12)
	_check(host["stopped"] == ["authorized-peer-left"] and host["started"].size() == starts and net.session == null, "D21 a stop as the guest goes: no session for the next one (got %s %d)" % [host["stopped"], host["started"].size()])
	_free(w)


	# On a resync: the old match's stop isn't told again, nor after a new start.
	for restarts in [false, true]:
		w = await _lone_guest()
		var ga: Dictionary = w["d"]["ga"]
		_host_hello(w)
		_host_world(w, 1, 1)
		var guest := _net(w, "ga")
		var lobby: Object = w["lobby"]["ga"]
		guest.connection.state_changed.connect(func(s: String, _r: String) -> void:
			if s == CouchConnection.STATE_RECONNECTING:
				guest.stop()
				if restarts:
					guest.start(lobby))
		_host_hello(w, EPOCH, 1, 2, true)
		_check(ga["stopped"] == ["stopped"] and ga["started"].size() == 1 and (guest.session != null) == restarts, "D21 a stop on reconnecting%s: one stop told (got %s)" % [" and a start" if restarts else "", ga["stopped"]])
		_free(w)
	# A start() that waits for an end and is called off closes the transport it was given.
	w = _world(["host"])
	host = await _driver(w, "host", {"ready_timeout_ms": 0})
	var given := CouchLobbyTransport.new(w["lobby"]["host"])
	var waits := CouchRoutedTransport.new(w["lobby"]["host"], given)
	net = _net(w, "host")
	net.connection.fail()
	net.start(w["lobby"]["host"], waits)
	net.stop()
	_check(waits._closed and net.session == null, "D21 a start() called off closes the transport it was given")
	_free(w)


## The player's own link to the lobby drops and comes back (Steam): the session
## stops, the connection waits for it, and the same match resyncs.
func _case_d22_own_outage() -> void:
	for id in ["ga", "host"]:
		var w := _world(["host", "ga"])
		for each in ["host", "ga"]:
			await _driver(w, each, {"ready_timeout_ms": 0})
		_tick(w, 12)
		var net := _net(w, id)
		var connection := net.connection
		var lobby: _HubLobby = w["lobby"][id]
		# Bound after the driver, so it hears the lobby after the session stopped.
		var late := CouchConnection.new()
		late.log_enabled = false
		late.bind(net, lobby)
		net.session_started.emit(net.session.epoch, net.is_host(), net.session.local_slot, "host", "H")
		net.snapshot_received.emit({"rev": 1})
		lobby.is_available = false
		lobby.state = "reconnecting"
		lobby.state_changed.emit("reconnecting")
		_tick(w, 4)
		_check(late.state == CouchConnection.STATE_RECONNECTING, "D22 %s: also for a connection that hears it last (got %s %s)" % [id, late.state, late.end_reason])
		late.free()
		_check(w["d"][id]["stopped"] == ["lobby-unavailable"] and connection.state == CouchConnection.STATE_RECONNECTING and net.session != null, "D22 %s: its own outage is reconnecting (got %s %s)" % [id, w["d"][id]["stopped"], connection.state])
		lobby.is_available = true
		lobby.state = "joined"
		lobby.state_changed.emit("joined")
		lobby.players_changed.emit(lobby.get_players())
		_tick(w, 14)
		_check(net.is_active() and net.connection == connection and connection.state == CouchConnection.STATE_LIVE, "D22 %s: and live again once back (got %s)" % [id, connection.state])
		_free(w)
	# A connection the game binds to the driver itself hears it as any session.
	var w := _world(["host", "ga"])
	await _driver(w, "ga", {"ready_timeout_ms": 0})
	var own := CouchConnection.new()
	own.log_enabled = false
	own.bind(_net(w, "ga"), w["lobby"]["ga"])
	await _driver(w, "host", {"ready_timeout_ms": 0})
	_tick(w, 12)
	_check(own.state == CouchConnection.STATE_LIVE, "D22 a connection the game binds to the driver follows it (got %s)" % own.state)
	own.free()
	_free(w)


func _case_d19_role_moves_during_pick() -> void:
	var w := _world(["host"])
	_roles(w, {"host": ""})
	var net := await _held_driver(w)
	_roles(w, {"host": "host", "ga": "guest"})
	net.release()
	_check(net.session == null and net.picks == 2 and not net.made[0].made_for(true), "D19 a pick made for the old role is made again (got %d)" % net.picks)
	net.release()
	_tick(w, 14)
	_check(net.is_host() and net.transport == net.made[1], "D19 and the session runs on the second")
	_free(w)
	# A handler that starts for itself: its pick is the only one.
	w = _world(["host", "gb"])
	_roles(w, {"gb": "host", "host": "guest"})
	net = await _held_driver(w)
	net.ready_timeout_ms = 0   # it says hello at once, so a stop is heard
	net.release()
	_tick(w, 1)
	var lobby: Object = w["lobby"]["host"]
	net.session_stopped.connect(func(_reason: String) -> void: net.start(lobby))
	_roles(w, {"host": "host", "gb": "guest"})
	_check(net.picks == 2, "D19 start() from the role change's stop makes the only pick (got %d)" % net.picks)
	net.release()
	_free(w)
	# The connection ends while it runs, and the game starts from that end.
	w = _world(["host"])
	_roles(w, {"host": ""})
	net = await _held_driver(w)
	net.release()
	_tick(w, 1)
	var me: Object = w["lobby"]["host"]
	net.connection.state_changed.connect(func(s: String, _r: String) -> void:
		if s == CouchConnection.STATE_ENDED:
			net.start(me))
	_roles(w, {"host": "host", "ga": "guest"})
	net.connection.fail()
	# A star leaves the signaling it shares with the next one when it closes.
	_check(net.picks == 2, "D19 start() waits for a pick whose connection has ended to let go (got %d)" % net.picks)
	net.release()
	_check(net.picks == 3 and net.made[1]._closed, "D19 and then takes its place (got %d)" % net.picks)
	net.release()
	_tick(w, 14)
	_check(net.is_host() and net.connection.state == CouchConnection.STATE_LIVE, "D19 and that match runs (got %s)" % net.connection.state)
	_free(w)
	# A star keeps the role it was started for, and so does the transport over it.
	w = _world(["host"])
	var lobby_h: _HubLobby = w["lobby"]["host"]
	var star := _GuestStar.new(w["stars"], "host", false)
	var over_star := CouchRoutedTransport.new(lobby_h, CouchLobbyTransport.new(lobby_h), star)
	_check(not over_star.made_for(true), "D19 a host's transport over a star made for a guest is not made for a host")
	over_star.close()
	# The game's policy is read, never written.
	w = _world(["host", "ga"])
	var policy := _policy(1)
	await _driver(w, "host", {"policy": policy})
	_check(not policy.is_world.is_valid(), "D19 the game's policy object is left as it was")
	_free(w)
	# stop() while the pick for a new role runs.
	w = _world(["host"])
	_roles(w, {"host": ""})
	net = await _held_driver(w)
	net.release()
	_tick(w, 1)
	_roles(w, {"host": "host", "ga": "guest"})
	net.stop()
	_check(net.connection.end_reason == CouchConnection.END_LEFT, "D19 stop() during the pick ends the connection left (got %s)" % net.connection.state)
	net.release()
	_tick(w, 4)
	_check(net.session == null and net.transport == null and net.picks == 2, "D19 and the pick's result is dropped")
	_free(w)


class _GuestStar extends _Star:
	func made_for(as_host: bool) -> bool:
		return not as_host


## A driver whose picks wait for release().
class _HeldDriver extends CouchLobbySession:
	signal _go
	var picks := 0
	var made: Array = []

	func release() -> void:
		_go.emit()

	func _pick_transport(p_lobby: Object) -> Dictionary:
		picks += 1
		var t := CouchRoutedTransport.new(p_lobby, CouchLobbyTransport.new(p_lobby))
		made.append(t)
		await _go
		return {"transport": t, "kind": CouchSessionTransport.KIND_ROUTED, "error": "", "probe": {}}


func _policy(slots: int) -> CouchSessionPolicy:
	var p := CouchSessionPolicy.default_policy()
	p.max_input_players = slots
	return p


func _check(ok: bool, label: String) -> void:
	_checks += 1
	if ok:
		print("  PASS: " + label)
	else:
		_failures += 1
		printerr("  FAIL: " + label)


# --- doubles -----------------------------------------------------------------

## G12's N-player lobby with the server's targeting, plus player statuses.
class _Hub extends RefCounted:
	var endpoints: Dictionary = {}     # id -> _HubLobby
	var roster_ids: Array = []
	var status: Dictionary = {}        # id -> "disconnected" while away
	var log: Array = []
	var host_id := "host"
	var roles: Dictionary = {}         # id -> "host" | "guest" | "", when a case names them
	## Queued: send_event only queues; pump() delivers, after every driver
	## polled, until nothing is left (a reply sent while delivering waits its
	## turn behind what was already queued).
	var queued := false
	var _queue: Array = []

	func endpoint(id: String, is_host: bool) -> _HubLobby:
		var e := _HubLobby.new(self, id, is_host)
		endpoints[id] = e
		return e

	func set_roster(ids: Array) -> void:
		roster_ids = ids
		_announce()

	## The platform passes the host role on (decision 0096): one roster update
	## drops the old host and names the new one. The old host's endpoint goes.
	func move_host(new_host: String, ids: Array) -> void:
		endpoints.erase(host_id)
		host_id = new_host
		for id in endpoints:
			(endpoints[id] as _HubLobby).host_role = id == new_host
		set_roster(ids)

	func set_status(id: String, value: String) -> void:
		status[id] = value
		_announce()

	func _announce() -> void:
		for id in endpoints:
			var e: _HubLobby = endpoints[id]
			e.players_changed.emit(e.get_players())

	func rows() -> Array:
		var out: Array = []
		for id in roster_ids:
			out.append({"user_id": id, "username": id, "role": role_of(id), "controller_slot": 0 if id == host_id else 1, "status": status.get(id, "playing")})
		return out

	func role_of(id: String) -> String:
		return roles.get(id, "host" if id == host_id else "guest")

	func pump() -> void:
		var budget := 500
		while not _queue.is_empty() and budget > 0:
			budget -= 1
			var m: Array = _queue.pop_front()
			_deliver(m[0], m[1], m[2], m[3])

	func route(from: String, event: String, data: Variant, target: Dictionary) -> void:
		if queued:
			_queue.append([from, event, JSON.parse_string(JSON.stringify(data)), target.duplicate()])
			return
		_deliver(from, event, data, target)

	func _deliver(from: String, event: String, data: Variant, target: Dictionary) -> void:
		for id in endpoints.keys():
			if id == from or not roster_ids.has(id):
				continue
			if target.has("user_id") and str(target["user_id"]) != id:
				continue
			if target.has("role") and str(target["role"]) != role_of(id):
				continue
			var wire: Variant = JSON.parse_string(JSON.stringify(data))
			log.append({"event": event, "from": from, "to": id, "data": wire})
			(endpoints[id] as _HubLobby).event_received.emit(event, wire, from)


class _HubLobby extends RefCounted:
	signal event_received(event: String, data: Variant, sender_user_id: String)
	signal players_changed(players: Array)
	signal state_changed(state: String)
	var is_available: bool = true
	var state := "joined"
	var hub: _Hub
	var id: String
	var host_role: bool

	func _init(p_hub: _Hub, p_id: String, p_host: bool) -> void:
		hub = p_hub
		id = p_id
		host_role = p_host

	func send_event(event: String, data: Variant, target: Dictionary = {}) -> void:
		hub.route(id, event, data, target)

	func is_host() -> bool:
		return hub.roles.get(id, "host" if host_role else "guest") == "host"

	func get_players() -> Array:
		return hub.rows()

	func get_me() -> Variant:
		return {"user_id": id, "username": id, "role": hub.roles.get(id, "host" if host_role else "guest")}

	func get_host() -> Variant:
		for row in hub.rows():
			if row["role"] == "host":
				return row
		return null

	func get_guests() -> Array:
		return hub.rows().filter(func(row): return row["role"] == "guest")


class _SteamLobby extends _HubLobby:
	func get_backend_name() -> String:
		return "steam"


## G12's star links, under the case's control.
class _StarNet extends RefCounted:
	var endpoints: Dictionary = {}     # id -> _Star
	var up: Dictionary = {}            # guest id -> true
	var _to: Dictionary = {}

	func endpoint(id: String, is_host: bool) -> _Star:
		var s := _Star.new(self, id, is_host)
		endpoints[id] = s
		return s

	func connect_link(guest: String) -> void:
		up[guest] = true
		for id in ["host", guest]:
			if endpoints.has(id) and not (endpoints[id] as _Star).closed:
				(endpoints[id] as _Star).peer_ready.emit(guest if id == "host" else "host")

	func deliver(from: String, to: String, envelope: Dictionary) -> bool:
		var guest := to if from == "host" else from
		if not up.has(guest) or not endpoints.has(to) or (endpoints[to] as _Star).closed:
			return false
		_to[to] = int(_to.get(to, 0)) + 1
		(endpoints[to] as _Star).envelope_received.emit(envelope.duplicate(true), from)
		return true

	func gap(at: String, peer: String, reason: String) -> void:
		(endpoints[at] as _Star).transport_gap.emit(peer, reason)

	func frames_to(id: String) -> int:
		return int(_to.get(id, 0))


class _Star extends RefCounted:
	signal envelope_received(envelope: Dictionary, sender_peer_id: String)
	signal peer_ready(peer_id: String)
	signal peer_lost(peer_id: String)
	signal transport_gap(peer_id: String, reason: String)
	var net: _StarNet
	var id: String
	var host_role: bool
	var closed := false

	func _init(p_net: _StarNet, p_id: String, p_host: bool) -> void:
		net = p_net
		id = p_id
		host_role = p_host

	func send_to_authority(envelope: Dictionary) -> bool:
		return not host_role and not closed and net.deliver(id, "host", envelope)

	func send_to_peer(peer_id: String, envelope: Dictionary) -> bool:
		return not closed and net.deliver(id, peer_id, envelope)

	func broadcast(envelope: Dictionary) -> bool:
		if not host_role:
			return send_to_authority(envelope)
		var any := false
		for guest in net.up:
			any = net.deliver(id, guest, envelope) or any
		return any

	func is_ready() -> bool:
		return not closed

	func poll(_now_ms: int) -> void:
		pass

	func close() -> void:
		closed = true
