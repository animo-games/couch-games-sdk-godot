# Connections: drops, away and restarts

How a Couch game should behave when a player's connection drops, when a player
reloads, and when players come and go mid-game. It covers what the platform does
for you, what the SDK does for you, and what your game still has to do.

This guide grows as the standard connection work lands. Each section says what
works today. "Coming" notes mark the parts the SDK will take over later, so you
know which code of yours is temporary.

For SDK maintainers: this behaviour is defined for every Couch SDK in the
platform's SDK connection contract (`docs/sdk-connection-contract.md` in the
private platform repo, decision 0095). This SDK is its reference: a change to
the connection behaviour here changes the contract in the same step.

The contract also has a machine-readable side, `connection/manifest.json` in
`couch-netcode-fixtures`: its version, the states, end reasons, timings, limits
and words, and every rule with the gate cases that check it. Every SDK keeps a
`connection-conformance.json` at its root that says, rule by rule, what it
builds and what it doesn't yet ("today" notes), and CI checks that table
against the manifest pinned in `tests/steam/dependency-lock.json`:

```sh
python3 scripts/check_connection_conformance.py
```

It fails when a rule is missing from the table, a claimed gate case isn't
printed by its gate, or a constant or word here differs from the manifest. A
change to connection behaviour therefore changes the contract, the manifest
(bumping `contractVersion`) and this SDK together: merge the change into the
fixtures repo with a merge commit, set that commit and its content digest in
`tests/steam/dependency-lock.json`, refresh the snapshot with
`tests/steam/snapshot_fixtures.py <fixtures checkout>`, then update the table. A
rule this SDK doesn't meet yet stays `partial` or `not-built` with a "today"
note.

## What players see on Couch

The platform owns the running game (platform decision 0078):

- **Away is not leaving.** A locked phone, a reload or a network drop makes a
  player *away*. Pressing Leave, or going to another page, is leaving.
- **Away for 60 seconds is leaving the room.** The same limit applies to host and guest.
- **The host away:** after 10 quiet seconds the platform covers the guest's game
  with "<host>'s away" and a Leave button, and lifts the cover when the host is back.
- **A guest away:** the host keeps playing. After 10 seconds the host sees a
  "<name>'s away" notice.
- **Someone leaves:** a game ends for everyone when a player it needs has left.
  The host is always needed. A guest is needed unless your game handles guest
  departures (see [Your game's settings](#your-games-settings)). The platform
  then returns the frame to its start and shows "<name> left the game". Your game
  doesn't end the session itself, and there is no SDK call for it.
- **Your own connection drops:** the platform shows "Reconnecting…". That word
  only ever means your own connection.

Lobby events (everything sent with `CouchGames.lobby.send_event`, including the
`CouchLobbyTransport` session traffic) are held through a drop and delivered in
order when the player is back. Two exceptions: a reload loses the reloading
tab's own unsent events, and a queue past 256 events or about 48,000 characters
is dropped. The platform doesn't hold messages over WebRTC. For a guest's
intents the SDK does that itself (see
[Intents sent during a drop](#intents-sent-during-a-drop)).

## Your game's settings

Two switches in the developer portal decide what a mid-game change means for
your game:

| Setting | Off (default) | On |
|---|---|---|
| **Handles a guest leaving** (`handles_guest_departure`) | A guest leaving ends the game for everyone | A guest leaving ends nothing; the roster change is all your game is told |
| **Takes mid-game arrivals** (`takes_mid_game_arrivals`) | An arrival waits ("<host> is mid-game…") until the host presses **Start together**, which restarts the game with both | An arrival launches straight into the host's running game; your game learns of it from the roster |

Both on is **drop-in, drop-out**. An arrival includes a player who left the game,
stayed in the room and asked back in.

The SDK can't read these settings. If you turn them on, your game must handle
what they allow: a guest disappearing mid-match, and a new guest joining a
running world. See [Drop-in, drop-out](#drop-in-drop-out).

## What the SDK does for you

With `CouchSession` (see [Sessions](../README.md#sessions)):

- **A player who is away keeps their place.** An away guest stays in the roster
  with the status `"disconnected"`, so it keeps its input slot for the platform's
  60 seconds. After that the player has left, and a multi-slot session frees the
  slot (`player_left`).
- **A player who leaves the game but stays in the room has left it.** Their
  row read `"playing"` and now reads `"lobby"` or `"browsing"`. After 3 seconds
  (`CouchLeftGame.SETTLE_MS`) the session treats them as gone from the roster:
  a multi-slot session frees their slot (`player_left`), and with one slot the
  session stops `"authorized-peer-left"` and pins the next guest. A reloading
  web guest reads `"lobby"` until its game has loaded again, right after its
  row comes back from `"disconnected"`. A row that goes off the game within
  5 seconds of such a return is treated as reloading and keeps its place for
  up to the platform's 60 second away limit (`RELOAD_SETTLE_MS`). Reading
  `"playing"` again is an arrival. Away (`"disconnected"`) is never leaving and
  cancels the wait, and a row that hasn't read `"playing"` yet is still
  arriving.
  A host whose row reads off the game is left to the platform, which ends the
  game for everyone.
- **A reconnect is resynced.** When a guest comes back, the host asks it to hello
  again and sends it a fresh baseline. The guest's session emits
  `session_stopped("link-reset")`, then `session_started`, and sends no gameplay
  until the next snapshot arrives. Other players are not affected.
- **A guest's intents survive a short drop.** An intent your guest sends while
  its link is down, or while it waits for the resync snapshot, is held for up to
  3 seconds and sent in order right after that snapshot. See
  [Intents sent during a drop](#intents-sent-during-a-drop).
- **A restarted guest is heard.** A guest whose game reloaded comes back with its
  message counters at 1. The resync makes the host accept them instead of
  rejecting them as duplicates.
- **One reconnect, one resync.** The SDK listens for the platform's reserved
  events `couchgames:peer-reconnected` and `couchgames:reconnected`, and for a
  roster row coming back from `"disconnected"`. One reconnect raises one
  `transport_gap(peer_id, "peer-reconnected")`, even when both report it.

## CouchLobbySession: the standard driver

For a host-authoritative game (the host runs the world, guests send intents or
input and get snapshots), `CouchLobbySession` does all of the wiring in this
guide for you. It picks the transport, runs the session, binds a
`CouchConnection`, re-routes a guest whose WebRTC link dies, and can keep a
drop-in host's world or pause the game while a player is missing.

```gdscript
var _net := CouchLobbySession.new()


func _ready() -> void:
    await CouchGames.init()
    _net.snapshot_provider = func() -> Dictionary: return _world.to_snapshot()
    _net.policy = CouchSessionPolicy.new()
    _net.policy.max_input_players = 3          # more than one guest plays
    _net.drop_in = true                        # only if both portal settings are on
    add_child(_net)
    _net.snapshot_received.connect(_world.apply_snapshot)
    _net.intent_received.connect(_on_intent)   # host: check, apply, then send_snapshot
    _net.transport_refused.connect(_on_refused)
    await _net.start()                         # CouchGames.lobby by default
    _net.connection.state_changed.connect(_on_connection_state)
```

What it does for you:

- **Picks the transport once, at start.** `prefer` is
  `CouchSessionTransport.PREFER_ROUTED` by default: WebRTC per guest, and the
  lobby tunnel for a guest who can't use it (see
  [Routing](#routing-webrtc-where-it-works-the-tunnel-where-it-doesnt)). On
  Steam it is always the lobby wire, Steam's own networking. `transport` and
  `transport_kind` tell you what it picked.
- **Waits for routes before the session starts.** The first `evaluate()` is
  held until every guest has its route, or `ready_timeout_ms` (5 s), because a
  guest that misses the start still gets in through its hello retry.
- **Sends the world.** The host answers every guest hello with the whole world
  from `snapshot_provider`, to that guest alone, and sends it to everyone when
  its own session starts. A guest is `syncing` until it has it, and asks again
  if it doesn't come. See [The world](#the-world).
- **Follows the host role.** A solo player has no role until a guest joins and
  makes it the host. The WebRTC transports are made for one role, so when it
  changes the driver stops the session with `"role-changed"` and picks a
  transport again. `transport` and `session` are then new objects (and `null`
  while the pick runs); `connection` stays the same one. A host whose guests
  have all left, and whom the platform gives no role, stays the host. While no
  one holds the role, its guests are `reconnecting` (`host-away`): their
  sessions stop `host-left`, intents are refused and state moves kept. When the
  role is back on the same host they say hello again and resync, without
  losing a message. If the host's row leaves or another player takes the role
  instead, they end `host-left`. Once the connection has ended, a new role
  starts nothing: call `start()`.
- **Re-routes a dead WebRTC link.** When a guest's link can't be rebuilt or
  reconnected, the host ends the session with `"reroute"`, moves that guest to
  the tunnel and starts a new epoch in its next frame. Every guest resyncs
  once, the moved one too, and the host's connection stays `live`.
- **Binds a `CouchConnection`**, as `connection`, and polls it. Read states
  and player states from it as in the next section. Its overlay runs too.
- **Forwards the session's signals**: `session_started`, `session_stopped`,
  `snapshot_received`, `intent_received`, `input_received`, `hello_received`,
  `player_joined`, `player_left`, `local_slot_changed`,
  `held_intents_dropped`, `state_received`, `state_confirmed`,
  `state_replayed`, `state_moves_dropped`, `rejected`, `transport_gap`.
  `session` is the `CouchSession` underneath if you need more.

Set these before `start()`:

| Setting | Default | What it does |
|---|---|---|
| `prefer` | `PREFER_ROUTED` | The transport preference. Every player in a lobby must use the same one |
| `require_datagram` | `false` | Never use the tunnel: a player who can't use WebRTC gets `transport_refused` instead. Also warns when a WebRTC link lands on TCP (see [TCP paths](#tcp-paths)). For fast action games |
| `drop_in` | `false` | A host whose last guest leaves keeps its session and world. See [Drop-in, drop-out](#drop-in-drop-out) |
| `pause_on_drop` | `false` | Emit `pause_changed` while a needed player is missing. See below |
| `policy` | defaults | A `CouchSessionPolicy`: `max_input_players`, `intent_hold_ms`, `state_hold_limit`, ... |
| `ready_timeout_ms` | `5000` | How long the first `evaluate()` waits for routes |

**`transport_refused(error)`** means this player can't play: `require_datagram`
is on and WebRTC doesn't work here, either found at `start()` or by the host.
For an error that starts with `webrtc-blocked:`,
`CouchWebRTCProbe.describe(<the rest>)` is a line you can show the player.

`stop()` ends the session and closes the transport. The connection ends with
`left` and stays readable until the next `start()`. Leaving the tree calls
`stop()` for you.

A guest that calls `start()` again in the same room, after `stop()` or after
the connection ended, goes on numbering its messages from where its last
session with that host left off. The host had taken the earlier ones, so a
new session that started again at 1 would have its input dropped as
duplicates (contract rule 6.restart.1). A `CouchSession` you drive yourself
does this across its own stops; to hand it to a new one, call
`new_session.carry_counts(old_session.counts())` before its first
`evaluate()`.

When the connection ends, the driver stops by itself, whatever ended it: the
host left or the host role moved to another player (see
[The host role moves](#the-host-role-moves)), a drop outlasted the hold, the
world never arrived (see [The world](#the-world)), or your game called
`connection.fail()` or `connection.close()`. The session halts the moment
the connection ends, so nothing your `ended` handler does is sent. Once every
handler of `ended` has run, you hear `session_stopped` with the connection's
`end_reason`, and the transport closes: nothing more is sent or delivered, and
no session starts for a new host or a new role. A `start()` from your `ended`
handler begins right after that stop. The connection keeps its end, readable until the next `start()`.
Show the end, then go back to your menu or call `start()` for a new match.

### The world

The driver marks what it sends, so a guest can tell the whole world from a
change to it:

| The host sends | With a `snapshot_provider` | Without one |
|---|---|---|
| The answer to a hello, and at its session's start | The world | "No world here": the guest stops asking and stays `syncing` |
| `send_snapshot(body)` | A change. It may be a part of the world | The world. Send all of it every time |

- **Nothing is delivered before the world.** A guest drops changes until it has
  the world of its session, so `snapshot_received` starts with a whole one
  after every start and resync. Held intents wait for it too, and so do state
  moves: after a link reset for as long as it takes, after a start for 2
  seconds at most (see [State moves](#state-moves)).
- **The world can beat the hello** that starts the guest's session, because
  WebRTC sends them on different channels. The driver keeps it and delivers it
  right after `session_started`.
- **A guest without the world asks again** 0.5, 1.5, 3.5, 7.5, 15.5 and 31.5
  seconds after its session starts. 63.5 seconds after the start it gives up:
  the connection ends `connection-lost`, and the session with it. Call
  `start()` for a new match.
- **With one input slot, a spectator** can't ask, because the host takes no
  hello from it unless its link was reset, when the host asks for one. If it
  misses the world it was sent, it ends `connection-lost` the same way.
- **You can call `start()` from a handler of an end** (the connection's
  `ended`, or `session_stopped`). The new match begins once your game has been
  told all of that end, so the old match's `session_stopped` always comes
  before the new one's `session_started`.

`snapshot_received` carries your body, without the mark. A hand-wired
`CouchSession` has no marks: every snapshot counts as the world, unless you set
`CouchSessionPolicy.is_world`. Every player in a match needs the same version
of the SDK, as before.

### Pausing when a player drops

By default the host keeps playing when a guest is away, the way the platform
expects. A game that can't go on without every player sets
`pause_on_drop = true` and applies `pause_changed(paused, reason)` itself:

```gdscript
_net.pause_on_drop = true
_net.pause_changed.connect(func(paused: bool, _reason: String) -> void:
    get_tree().paused = paused)
```

- **The host** pauses while a guest with an input slot is `away`, which
  happens after the platform's 10 quiet seconds, or while its own connection
  is `reconnecting`. The reason is `player-away` or `reconnecting`.
- **A guest** pauses while its own connection is `reconnecting`, which
  includes the host being away. It doesn't pause for other guests: the host's
  world is paused, so the snapshots stop changing anyway.
- `paused` and `pause_reason` give the current value. `stop()` and the end of
  the connection lift the pause.

Spectators don't count, and a player who is `gone` frees their slot, which
lifts the pause too. Pausing the tree is fine: the driver and its connection
run with `PROCESS_MODE_ALWAYS`, so they see the player come back.

### Trying the driver in the editor

The local relay has no WebRTC, so every guest is routed to the tunnel, which
is the path a blocked player takes. To see `pause_on_drop`, run the mock
commands in [Trying it in the editor](#trying-it-in-the-editor) and wait
10 seconds after marking the guest `"disconnected"`. Every case is played
headless by `netcode/fixtures/run_lobby_driver.gd`.

`PREFER_AUTO` hasn't changed: a game wired by hand keeps its wire until it
moves to the driver.

## CouchConnection: one state for the whole connection

`CouchConnection` reads your session and the lobby and tells you, in one place,
what is happening to the connection and to each player. It never sends anything,
so it works over the lobby tunnel, WebRTC and Steam alike. `CouchLobbySession`
makes one for you (`connection`). With a `CouchSession` you wired yourself,
add one next to it and bind it:

```gdscript
var _connection := CouchConnection.new()


func _start_session() -> void:
    # ... create _session (a CouchSession) as usual ...
    add_child(_connection)
    _connection.bind(_session, CouchGames.lobby)
    _connection.state_changed.connect(_on_connection_state)
    _connection.player_state_changed.connect(_on_player_state)


func _on_connection_state(state: String, reason: String) -> void:
    match state:
        CouchConnection.STATE_SYNCING:
            _world.discard_prediction()     # a snapshot is on its way
        CouchConnection.STATE_LIVE:
            _hud.show_playing()
        CouchConnection.STATE_RECONNECTING:
            pass                            # keep the world; see the reason below
        CouchConnection.STATE_ENDED:
            _end_match(CouchConnection.describe_end(_connection.end_reason, _host_name))


func _on_player_state(user_id: String, state: String) -> void:
    _hud.set_player_marker(user_id, state)  # connected, away or gone
```

A `CouchSession` started without a `CouchConnection` logs one warning per run,
pointing here. `CouchLobbySession` doesn't warn, because it's already a
standard driver.

### Connection states

| State | Meaning |
|---|---|
| `connecting` | Bound, no session yet |
| `syncing` | Guest: the session started and is waiting for the host's snapshot |
| `live` | Playing. A host is live from its session start and stays live while guests come and go, because its world runs on |
| `reconnecting` | The link or the session is being rebuilt. `reason` says why: a session stop reason (`link-reset`, `host-restarted`, `steam-link-gap`, `role-changed`), `host-away`, or `own-connection` |
| `ended` | Over. `end_reason` is one of `host-left`, `connection-lost`, `reconnect-timed-out`, `left`, `player-left` |

`host-left` ends every member's match when the host left, and also when the
host role moved to another player, the new host included (see
[The host role moves](#the-host-role-moves)).

`player-left` only ends a rollback match (see
[Rollback games](#rollback-games-couchrollbackadapter)): another member of the
match left, so it can't go on. A host-authoritative game never ends this way,
because a guest who leaves frees their input slot and the world runs on.

`reconnecting` lasts at most `hold_ms`, then ends with `reconnect-timed-out`.
The default follows the platform: 65 s on the web (the 60 s away limit, plus time
for the platform's own end to arrive), 120 s on Steam (its recovery window),
60 s elsewhere. Set `hold_ms` before `bind()` to change it.

### Player states

For every other player: `connected`, `away` or `gone`. Like the platform,
`away` only shows after 10 quiet seconds (`AWAY_QUIET_MS`), so a short drop
reports nothing. A player is `gone` when their row leaves the roster, or when
they left the game and stayed in the room (their row read `"playing"`, then
`"lobby"` or `"browsing"` for 3 seconds, or up to 60 seconds right after coming
back from a drop, since that's a reload); reading `"playing"` again makes them
`connected`. The local player is never reported. Read them at any time
with `get_player_state(user_id)` or `get_players_state()`. In a rollback match,
a member who is `gone` ends the match with `player-left` (see
[Rollback games](#rollback-games-couchrollbackadapter)).

### The host away on the web

While the host is away, the platform leaves it out of the roster, and a guest's
session stops with `"host-left"`. On the web a host who really left is
replaced in the same roster update (the next section), so a host who is only
missing from the roster, with no one else named host, is away.
`CouchConnection` reports that as `reconnecting` with
reason `host-away`, and the host's player state as `away` after the quiet
stretch. Keep the world. When the host is back, the session starts again:
`syncing`, then `live`. Off the web, `"host-left"` ends with `host-left`.

If the host stays away for the platform's 60 seconds, the platform passes the
host role on (see the next section), and the match ends `host-left` then,
not `reconnect-timed-out` after the hold.

### The host role moves

When the host leaves the room, or is away for 60 seconds, the platform passes
the host role to the player who has been in the room longest (platform
decision 0096): one roster update drops the old host and names the new one,
who takes input slot 0.

The world was the old host's, and nothing carries it over, so the match is
over for everyone still in the room. Only the match ends: nobody leaves the
room, which keeps its code and its players, and the new host can start a new
match. Every player's `CouchConnection`, the new host's included, ends
`host-left`, named for the old host ("Hana left the game"), as soon as its
roster names another host. This is the same on the web and off it, wherever
the roster shows the move (for Steam, see below). With `CouchLobbySession` the
connection reads each roster before the session does, so the new host is
never `reconnecting` (`role-changed`) for it.

`CouchLobbySession` then stops its session and transport (see above), so the
new host never starts a host session on a world that isn't the match. A game
that drives `CouchSession` itself should do the same when its connection ends.
If its session reads the roster before its connection does, the new host's
connection goes `reconnecting` (`role-changed`), then `live` (its own host
session starts at once), then ends `host-left` when the connection reads the
same roster.

The old host is no longer a member: under decision 0096 a member who is gone
and comes back gets a new room, so "everyone" means the players still in the
room. If the old host's own game is still running (a web host away for 60
seconds whose game kept going), its connection doesn't read a move, because it
knows no other host: today it goes `reconnecting` (`role-changed`) and ends
`reconnect-timed-out` after the hold.

The connection only reads a move once a guest's session has started and
learned its host, so the first roster never counts, and a host who is only
away (left out of the roster, no one named host) is still `host-away`. It
reads the host with the lobby's `get_host()`, so rows without a `role` work
too. Moving the world to the new host instead, from its latest snapshot, may
come later as an opt-in for games that can rebuild from one.

On Steam the match ends with the lobby. Steam moves lobby ownership when the
owner leaves, but the SDK's Steam backend doesn't wait for a roster naming the
new owner: once the lobby's original owner is gone it leaves the lobby, going
through the lobby state `host-left` (not `leaving`, which is your own leave)
on its way to `failed`. The connection ends `host-left` on that state, named
for the old host, whether or not Steam had named a new owner yet. A guest
whose own Steam connection dropped and whose recovery finds the original owner
gone ends the same way.

### The overlay

Off the web, `CouchConnection` shows a small notice at the top of the screen.
It shows "Reconnecting…" once a resync has lasted a second, "<name>'s away"
for an away player, and the end text when the connection ends. It runs while
the game is paused. On the web it draws nothing, because the platform draws
these notices itself.

To draw your own, set `overlay_enabled = false` before adding the connection
to the tree, and use the same pieces the built-in overlay uses:
`overlay_lines()` (the lines to show now), `describe_end(reason, name)` and
the two signals. `name` is the player who left: the host for `host-left`, and
the member who left for `player-left`.

### Logging

Each state change prints one line, such as
`CouchConnection: live -> reconnecting (link-reset)`, and so does each player
state change. Set `log_enabled = false` to silence it.

## Routing: WebRTC where it works, the tunnel where it doesn't

Some players can't use WebRTC at all: it's switched off in their browser, or
their school or office network blocks it even through TURN. With
`PREFER_STAR` they are refused. With `PREFER_ROUTED` they play over the lobby
tunnel, and everyone else keeps WebRTC:

```gdscript
var picked: Dictionary = await CouchSessionTransport.pick(
    CouchGames.lobby, CouchGames.webrtc, CouchSessionTransport.PREFER_ROUTED)
_transport = picked.transport          # a CouchRoutedTransport; never refused for WebRTC
_session = CouchSession.new(CouchGames.lobby, _transport)
```

Every player in a lobby must use the same preference, so ship it in the build.

How it works:

- Each guest tells the host whether WebRTC works on its machine. The host
  assigns that guest a route: `star` (WebRTC) once its link is up, or `lobby`
  (the tunnel) when the guest or the host can't use WebRTC, or when the link
  hasn't come up 12 seconds after the guest's report.
- The route is fixed. A guest's frames travel only on its route, and a frame
  that arrives on the other wire is dropped and reported as a
  `transport_gap(peer, "wrong-wire")`.
- Until a guest has its route its session waits, then starts as usual.
  `is_ready()` is true once every guest in the roster has acknowledged its
  route. If you want a clean start, wait for it before your first `evaluate()`.
- A guest that restarts, or a host that restarts, routes again on its own.

**`require_datagram`.** Pass `true` as `pick()`'s fifth argument for a game that
can't live with the tunnel's latency. That's typically a fast action game, and
always a rollback one. A player who can't use WebRTC is then refused at
`pick()`, or by the host, which emits `route_refused(reason)` on that guest's
transport. Nobody is put on the tunnel.

**A WebRTC link that dies for good.** When a star guest's link is gone for
good, the transport doesn't move it in place, because changing a wire under a
running session is what breaks it. Three star gaps mean that: the host gave up
rebuilding the link (`transport_gap(peer, "rebuild-exhausted")`), a rebuild
never connected (`"connect-failed"`), or its peer connection couldn't be made
(`"pc-init-failed"`). On any of them the transport emits
`reroute_pending(peer)` instead, and the move happens between sessions:

```gdscript
_transport.reroute_pending.connect(func(_peer: String) -> void:
    _session.stop("reroute")               # ends this epoch
    _transport.apply_pending_reroutes()    # the guest moves to the tunnel
    _session.evaluate(Time.get_ticks_msec()))   # a new epoch on the new routes
```

Every guest then resyncs once (`syncing`, then `live` in `CouchConnection`).
The moved guest's acknowledgement of its new route reaches the host after the
new epoch's hellos went out, so those never reached it. The transport reports
that acknowledgement as `transport_gap(peer, "link-rebuild")`, and the host's
session asks the guest to hello again and sends it the world, as for a rebuilt
link. Under `require_datagram` the guest is refused instead.
`CouchLobbySession` uses the routed transport and does this for you, at its
next poll. If the guest has left the roster by then, nothing is left to move
and the epoch runs on.

One rebuild that never connects is enough to move a guest. So a star guest who
loses its network for a while (away, still in the roster) makes the host start
a new epoch: every guest resyncs once (`syncing`, then `live`), and the away
guest plays the rest of the match on the tunnel when it comes back. That's the
trade-off against leaving it on a dead link it can never use again.

### TCP paths

`require_datagram` keeps a player off the tunnel, but WebRTC itself doesn't
promise UDP. When a network blocks UDP, WebRTC can still connect through a TURN
relay over TCP or TLS. That link works, but it has the tunnel's problem: one
lost packet holds up everything behind it. The preflight probe can't see this,
because it runs before any link exists.

So with `require_datagram` on, `CouchConnection` checks each link's path once a
session is up (every 2 s, on web exports). For each link path that runs over
TCP it prints one warning and emits `stream_path_detected(path)` once (a
rebuilt link is a new path):

```
WARNING: CouchConnection: a WebRTC link runs over a TURN relay over TCP, not UDP. ...
```

The game keeps running; what to do is yours. A rollback game might raise its
input delay, and any game can tell the player their network is blocking UDP.
`on_stream_path` stays true for the rest of the binding, and
`CouchConnection.describe_path(path)` puts a path in words. `CouchLobbySession`
passes its `require_datagram` on, `CouchRollbackAdapter` always turns it on,
and a hand-wired connection sets `connection.require_datagram = true` before
`bind()`. In the editor and native builds there are no paths to read, so
nothing is reported.

### What the tunnel costs

Every frame to or from a tunnel guest goes through the platform's room, a
Cloudflare Durable Object. There's no per-message limit there today, so the
cost is volume. Each frame is one incoming WebSocket message to the room:
per tunnel guest, that's your snapshot rate (the host sends that guest its own
copy) plus the guest's input or intent rate. A 20 Hz snapshot with 20 Hz input
is about 40 messages a second per tunnel guest. WebRTC guests cost the room
nothing per frame. Check current Durable Objects pricing for what that volume
bills at.

`stats()` on the host's transport counts it for real:
`{star: {sent, received}, lobby: {sent, received, bytes_sent}, dropped}`.
Log it at the end of a match to see what your game actually sends. If tunnel
volume matters, send tunnel guests fewer snapshots: `route_for(peer)` tells you
which wire each guest is on.

Latency is the other cost. A tunnel guest's frames travel through the room
in order, so one slow frame holds up the ones behind it. That's fine for
turn-based and slower games, and noticeable in fast ones.

### Trying routing in the editor

The local relay has no WebRTC, so in the editor every guest is routed to the
tunnel. That's the path to test, and it's the one a blocked player gets. A web
export on the platform exercises WebRTC routes. To see a mixed lobby there,
join one guest from a browser with WebRTC switched off (Firefox:
`media.peerconnection.enabled` set to `false` in `about:config`).

## Rollback games: CouchRollbackAdapter

A rollback game (two peers simulating the same world over WebRTC, like
BiProduct) doesn't run a `CouchSession`, so the driver above doesn't apply.
`CouchRollbackAdapter` gives it the same `CouchConnection` instead. It reads
the rollback addon's `RollbackSessionController` and the
`CouchWebRTCConnection` it runs on, and needs nothing else:

```gdscript
_controller.begin(_connection)              # your existing rollback setup

_adapter = CouchRollbackAdapter.new()
add_child(_adapter)
_adapter.bind(_controller, _connection, CouchGames.lobby)
_adapter.connection.state_changed.connect(_on_connection_state)
```

What players see, through `connection`:

| The rollback stack | CouchConnection |
|---|---|
| The first segment starts | `live`, on both peers. There is no snapshot to wait for |
| A later segment (a level transition) | Nothing changes |
| The link drops and the addon rebuilds it (`peer_recovery_started`) | `reconnecting`, reason `link-rebuild`. The overlay shows "Reconnecting…" after a second |
| The link is back (`peer_recovered`) | `live` |
| A member of the match is `gone`: they left the room (for the host, only off the web: on the web a host out of the room is away), or they left the game and stayed in the room for 3 seconds | `ended`: `player-left`, or `host-left` when that member was the host. This happens at once, without waiting for the rollback stack to fail |
| The host role moves to the other player (see [The host role moves](#the-host-role-moves)) | `ended`: `host-left`, at once, on the web too. The stack failing afterwards changes nothing |
| The controller's `segment_failed`, or the link's `transport_failed` | `ended`: `host-left` if the other player was the host and has left the lobby. On the web, a host who left the lobby reads as away, as for every game. If a member's leave is still in its 3 second settle, the adapter waits for it: once the member is `gone`, the match ends `player-left` (or `host-left`); if their row reads `"playing"` or `"disconnected"` again first, it ends `connection-lost`. If they leave the room during the wait, it ends `player-left` at once, or for the host the rule above applies (`host-left`, or away on the web). Anything else, such as a reload or a drop, ends `connection-lost` |

The members of the match are the other players in the lobby when the first
segment starts. A player who joins the room later, such as a spectator, can
leave without ending the match.

`failure_reason` keeps the rollback stack's own words for the failure (for
example `session_failed: peer lost: <id>`), for your logs. When the adapter
ended the match because a member was gone, it reads `player-gone: <id>`
instead. `left_player_name` is the name of the member who left, for
`CouchConnection.describe_end(end_reason, left_player_name)`, which reads
"<name> left the game", or "A player left the game" without a name. Player states
(`connected`, `away`, `gone`) come from the lobby as for any game. Set
`platform`, `hold_ms`, `overlay_enabled` or `log_enabled` on the adapter
before `bind()`; they're passed to its connection. Call `close()` when the
local player leaves: the connection ends `left`. The adapter keeps running
while the tree is paused.

The connection only reports. Rollback itself still stalls, rebuilds the link
(its own 15 s `recovery_timeout_sec`) and fails, exactly as before.

The adapter's connection always runs with `require_datagram`, so a link that
lands on a TCP relay is reported, as in [TCP paths](#tcp-paths). Rollback keeps
working there, with in-order stalls.

Not covered yet: **a player who reloads mid-match** comes back to a session
that has already failed. A reload is not a leave, so the match ends
`connection-lost` when the rollback stack gives up. Putting them back in the
match is the rejoin hook, a later step.

To try it, run your game's two-instance setup and watch the output: each
peer prints `CouchConnection: connecting -> live` at the first segment.
Every case is played headless by `netcode/fixtures/run_rollback_adapter.gd`.

## What your game must do

1. **Use `CouchLobbySession`, `CouchRollbackAdapter`, or bind a
   `CouchConnection`** to your own session, as above, and drive your match
   from its states instead of from session stop reasons.

2. **Answer every `hello_received` with a complete snapshot.** This is what a
   reconnecting or restarted guest waits for. A partial or delta snapshot leaves
   that guest stuck or wrong. `CouchLobbySession` does this for you from its
   `snapshot_provider`.

   ```gdscript
   _session.hello_received.connect(func(_guest_id: String) -> void:
       _session.broadcast_snapshot(_world.to_snapshot()))
   ```

3. **Keep the world through `reconnecting` and `syncing`.** Both are followed
   by `live` or `ended`. Drop any predicted state and apply the snapshot when
   it comes. Only tear the match down on `ended`.

4. **Treat `transport_gap` as information, not as a command.** The session
   already acts on the reasons that matter. Log gaps if you want to compare
   connections, but don't stop or restart anything on one.

5. **Apply a guest's intents against the world as it is now.** A held intent
   arrives after the resync snapshot, up to `intent_hold_ms` late. One sent over
   the lobby tunnel can arrive up to the platform's 60 seconds late, because the
   room holds tunnel messages itself.
   Check it against the current world the way you check any intent ("is that
   tile still free?"), and drop it when it no longer makes sense.

6. **Send keyed moves with `send_state`, not `send_intent`.** A tile, a cell
   or a letter in a square is kept until the host confirms it, however long
   the drop. See [State moves](#state-moves-kept-until-the-host-has-them).

7. **Don't draw your own reconnecting or away notices on the web.** The built-in
   overlay already stands back there. If you draw your own, check
   `connection.platform_ui` and do the same.

### Intents sent during a drop

Some messages are lost while a guest's link is down. The room holds the lobby
tunnel's messages, but a WebRTC link that died loses everything sent over it.
The host also ignores a reset guest's intents until that guest's resync hello.
So a guest's `CouchSession` holds the intents it can't send, for a short blip
only. An action from a long outage would land in a world that has moved on and
surprise everyone, so it is dropped instead.

- **What is held:** an intent from a guest with an input slot, when the
  transport refuses it (the link is down) or when the session is waiting for
  the snapshot after a link reset. `send_intent` returns `true`: the intent is
  accepted and will be sent.
- **When it's sent:** right after the next snapshot the guest accepts, oldest
  first, before anything sent later. A guest with something held queues new
  intents behind it, so nothing is reordered. The replay costs no sequence
  numbers, so the host sees no gap.
- **How long:** `CouchSessionPolicy.intent_hold_ms`, 3000 by default. An intent
  held longer is dropped as `expired` and never sent. Set it to `0` to turn
  holding off completely.
- **How many:** `CouchSessionPolicy.intent_hold_limit`, 256 by default. When
  the hold is full, `send_intent` returns `false` and that intent is lost.
- **When it's dropped:** `held_intents_dropped(count, reason)` fires and those
  intents are never sent. The reason is `expired` when they were held too long,
  the session's stop reason when the session stops,
  `host-restarted` when the host comes back with a new epoch (those intents
  were for a world the host no longer has), or `slot-lost` when the guest comes
  back without an input slot. Show the player that their last actions didn't go
  through if that matters in your game.
- **Inputs are not held.** `send_input` still returns `false` on a dead link.
  Input is state, and the next input replaces it, so send what the player is
  doing now, not what they did during the drop.
- **Not covered:** an intent the transport accepted just before it noticed the
  link was dead, and one sent in the moment between the host noticing a reset
  and the guest hearing about it. Both are lost, as before. Make an intent that
  must not be lost idempotent and re-send it until the world shows it applied.

```gdscript
var policy := CouchSessionPolicy.new()
policy.intent_hold_ms = 1000               # a fast game: only replay a 1 s blip
# policy.intent_hold_ms = 0                # or turn holding off
_session = CouchSession.new(CouchGames.lobby, _transport, policy)
_session.held_intents_dropped.connect(func(count: int, reason: String) -> void:
    _hud.toast("%d action(s) didn't reach the host (%s)" % [count, reason]))
```

`session.held_intent_count` tells you how many are waiting, for a HUD hint
while the player is reconnecting.

To try it: there's little to see in the editor. Every guest there is on the
tunnel, which doesn't refuse sends, and the resync window after a reconnect
lasts about one round trip. To see a dead WebRTC link,
play a web export on the platform and cut the guest's network for a few
seconds while it keeps sending. Every case is played headless by
`netcode/fixtures/run_intent_hold.gd`.

### State moves: kept until the host has them

Many moves set something that has a key: a cell, a tile, a letter in a square.
The latest value wins, so sending one twice is harmless. Send those with
`send_state(key, value)` and the SDK keeps each one on the guest until the
host confirms it. There is no time limit: a move survives a drop of any
length, a host that restarts with a new epoch, and a host that is away.

Use `send_intent` for something that happens once (fire, buy, use). Sending
that twice is not harmless, which is why intents are only held for a blip.

On the guest:

```gdscript
func _on_cell_painted(cell: int, colour: int) -> void:
    _board.set_cell(cell, colour)                       # show it at once
    _driver.send_state("cell:%d" % cell, colour)        # kept until confirmed

func _ready() -> void:
    # A new world from the host has just replaced your board. These moves of
    # yours aren't confirmed yet, and the SDK is sending them again: put them
    # back on the board.
    _driver.state_replayed.connect(func(key: String, value: Variant) -> void:
        _board.set_cell(int(key.trim_prefix("cell:")), value))
    _driver.state_moves_dropped.connect(func(count: int, reason: String) -> void:
        _hud.toast("%d move(s) didn't reach the host (%s)" % [count, reason]))
```

On the host:

```gdscript
_driver.state_received.connect(func(key: String, value: Variant, sender_id: String) -> void:
    _board.set_cell(int(key.trim_prefix("cell:")), value)
    _driver.send_snapshot(_board.to_dict()))            # or however you replicate
```

The host does nothing to confirm a move: the SDK confirms each state message
to its sender once your `state_received` handlers have run.

- **Who can send:** a guest with an input slot, once it has joined a session.
  `send_state` returns `false` for the host (a host applies its own moves), a
  spectator, a guest that hasn't joined yet, a full set, and a move larger
  than 32 KiB.
- **One entry per key.** A new value replaces the kept one and moves the key
  to the end of the order. The value is copied when you send it.
- **When it's sent:** at once while the session is live. Otherwise it waits
  for the next world.
- **After a resync, every unconfirmed move is sent again**, oldest first,
  right after the world that follows a session start, a link reset, a host
  restart or a host coming back. `state_replayed(key, value)` fires for each
  one first. Up to 64 moves, or 64 KiB of them, travel in one message.
- **The host must answer a hello with the world.** State moves wait for that
  world after every (re)start, the first one included. `CouchLobbySession`
  sends it for you from `snapshot_provider`. A hand-wired host must call
  `broadcast_snapshot` when `hello_received` fires, even with nothing in it.
  If the world after a session start is late (WebRTC sends snapshots without
  retrying them), the moves go anyway after 2 seconds. After a link
  reset the session sends nothing until a world arrives, and state moves wait
  with it.
- **Another player set the same key:** call `cancel_state(key)` when you apply
  someone else's move to a key, so your older value isn't sent over theirs
  after the next resync. Call `cancel_all_state()` when the board is reset or
  replaced. Neither reports a drop.
- **How many:** `CouchSessionPolicy.state_hold_limit`, 4096 unconfirmed keys by
  default. A full set refuses a new key and still takes a new value for a key
  it holds. `0` turns state moves off.
- **When they're dropped:** `state_moves_dropped(count, reason)` fires and
  those moves are never sent. See the [reference](#state-moves-dropped-state_moves_droppedcount-reason).
- **Reading them:** `unconfirmed_state()` returns a copy, key to value, for a
  game that redraws its own moves over every world it receives.
  `session.unconfirmed_state_count` is the number.

Not covered:

- **A reload.** The kept moves live in the game's memory, so a guest whose
  page reloads loses the ones the host hadn't confirmed.
- **An older move landing on a newer one.** A move made just before a drop is
  sent after the resync. If another player set the same key during the drop,
  the returning player's older move lands on top of it.
- **Order against intents.** State moves and intents travel separately, so
  across a drop one can overtake the other.
- **A move the host never confirms while the link stays up.** Nothing is sent
  again on a timer. State moves travel on the reliable lane, so this takes a
  host that refused the message; the move then waits for the next resync.

To try it: as with held intents, there's little to see in the editor, because
the tunnel there doesn't refuse sends. Play a web export on the platform, cut
the guest's network, make some moves, and restore it. Every case is played
headless by `netcode/fixtures/run_state_moves.gd`.

### Drop-in, drop-out

If both settings are on:

- **Use more than one input slot** (`max_input_players > 1`, see
  [Multiple input players](../README.md#multiple-input-players)). An arrival
  then takes a free slot without restarting the session (`player_joined`), and
  a departure frees it (`player_left`).
- **Set `drop_in = true` on `CouchLobbySession`** (or
  `CouchSessionPolicy.drop_in` on a session you wired yourself). A host whose
  last guest leaves then keeps its session, epoch and world: the leaver's slot
  is freed (`player_left`), the host stays `live` and waits, and the next
  arrival takes a free slot (`player_joined`) and gets the full snapshot on
  its hello. Without it, the session stops with `"roster-too-small"` and the
  next arrival starts a new epoch, though `CouchConnection` still keeps the
  host `live`. `drop_in` needs more than one input slot. With one, a pinned
  guest leaving still stops the session (`"authorized-peer-left"`).
- **The host's first session still needs a guest.** A host alone at start
  waits for the first arrival before its session starts.

- Handshakes is the one game with both settings on today.

## Trying it in the editor

The mock backend and the local relay can play out the away flow. Run these on
the host instance:

```gdscript
var guest_id := CouchGames.mock.add_guest("Tester")

# The guest drops: its row reads "disconnected" and keeps its slot.
CouchGames.mock.set_player_status(guest_id, "disconnected")

# The guest is back: either of these raises one resync.
CouchGames.mock.set_player_status(guest_id, "playing")
CouchGames.mock.simulate_event("couchgames:peer-reconnected",
    {"userId": guest_id, "role": "guest", "downtimeMs": 4000}, "")

# The guest was away too long, or left: the slot is freed.
CouchGames.mock.remove_player(guest_id)
```

Off the web the built-in overlay shows the result: about 10 seconds after
`set_player_status(guest_id, "disconnected")` the host's screen reads
"Tester's away", and it clears when the guest is back.

To test a restarted guest for real, run two instances (Debug > Run Multiple
Instances), then close and reopen the guest instance while the host keeps running.

## Reference

These tables are for games that read the session directly. With a
`CouchConnection`, the mapping below is already applied.

### Session stop reasons and the connection state they lead to

| Session stop | CouchConnection |
|---|---|
| `link-reset`, `host-restarted`, `steam-link-gap`, `role-changed` (guest) | `reconnecting` with that reason. When the roster shows the host role moved, the connection ends `host-left` instead, whichever it hears first |
| `link-rebuild` (`CouchRollbackAdapter`, both peers) | `reconnecting` with that reason |
| `player-left` (`CouchRollbackAdapter`, both peers) | `ended` (`host-left` when the member who left is the host, on the web too; otherwise `player-left`) |
| `host-left` (guest) | `reconnecting` (`host-away`) while the host's row is in the roster and no one is named host, on any platform; `ended` (`host-left`) once that row leaves. Otherwise: web `reconnecting` (`host-away`), unless the roster names a new host: then `ended` (`host-left`). Elsewhere: `ended` (`host-left`) |
| `roster-too-small` (guest) | Web: `reconnecting`. Elsewhere: `ended` (`connection-lost`) |
| `roster-too-small`, `authorized-peer-left`, `reroute` (host) | Stays `live` |
| `stopped` (the driver's own stop) | `ended` (`left`) |
| `lobby-unavailable`, anything else | `ended` (`connection-lost`). `lobby-unavailable` while the lobby is reconnecting (Steam) stays `reconnecting` (`own-connection`): the session starts again once it is back |

The lobby's own states (Steam) count too: `reconnecting` is `reconnecting`
(`own-connection`), `failed` ends `connection-lost`, `leaving` ends `left`, and
`host-left` (the lobby's original owner is gone) ends `host-left`.

### Why a session stopped (`session_stopped(reason)`)

| Reason | Meaning | What to do |
|---|---|---|
| `link-reset` | Guest only: the host asked for a resync after a reconnect or restart | Keep the world; a snapshot follows |
| `host-restarted` | Guest only: the host came back with a new epoch | Keep the scene; the new session's snapshot replaces the world |
| `steam-link-gap` | Guest only, Steam: the Steam link broke | As `link-reset` |
| `host-left` | Guest: the host is no longer in the roster, or another player is host now. Also `CouchLobbySession`'s own stop after its connection ended so | On the web while still running and no one else is host, the host is away (see above); otherwise end the match |
| `authorized-peer-left` | Host, one input slot: the guest who held it left, or the roster no longer calls it a guest | A new session starts if another guest can take it |
| `roster-too-small` | Fewer than two players are left | Drop-in: keep the world and wait; otherwise end the match |
| `role-changed` | This client's host/guest role changed | When this player became host because the host role moved, the match is over: its connection ends `host-left` (see [The host role moves](#the-host-role-moves)). Otherwise rebuild from the new session, which `CouchLobbySession` starts for you |
| `connection-lost`, `reconnect-timed-out`, `left`, `player-left` | `CouchLobbySession`: its connection ended with that reason, and the session ends with it | End the match |
| `lobby-unavailable` | The lobby went away | On Steam while the connection is `reconnecting` (`own-connection`), keep the world: a new session follows. Otherwise end the match |

### Held intents dropped (`held_intents_dropped(count, reason)`)

| Reason | Meaning |
|---|---|
| `expired` | Held longer than `intent_hold_ms` |
| A stop reason (`left`, `host-left`, `role-changed`, ...) | The guest's session stopped |
| `host-restarted` | The host came back with a new epoch |
| `slot-lost` | The guest came back without an input slot |

### State moves dropped (`state_moves_dropped(count, reason)`)

| Reason | Meaning |
|---|---|
| `left` or another stop reason | The guest's session stopped for good. `host-left`, `roster-too-small` and `lobby-unavailable` keep the moves: the host may only be away |
| `role-changed` | This player is the host now |
| `slot-lost` | The guest came back without an input slot |
| `host-changed` | The next session's host is a different player |
| An end reason (`host-left`, `connection-lost`, `reconnect-timed-out`, `left`, `player-left`) | The `CouchConnection` ended |

### Link gaps (`transport_gap(peer_id, reason)`)

| Reason | Raised by | Meaning |
|---|---|---|
| `peer-reconnected` | Lobby and WebRTC transports | The link to that peer was down and is back. On Couch, from the away flow's events or roster |
| `peer-rejoined` | Lobby and WebRTC transports | That peer left the roster and came back |
| `link-rebuild` | WebRTC and routed transports | The host rebuilt the peer's WebRTC link, or (routed transport, host) that guest acknowledged the route it was moved to |
| `steam:*` | Steam backend | A Steam link fact |
| `rebuild-exhausted` | WebRTC transport | The host gave up rebuilding that peer's link. On the routed transport it also queues a re-route (`reroute_pending`) |
| `connect-failed`, `pc-init-failed` | WebRTC transport | A link, or a rebuild of it, never connected; or its peer connection couldn't be made. On the routed transport a star guest's link is then gone for good, and it queues a re-route too |
| `wrong-wire`, `unrouted` | Routed transport | A frame arrived on a wire that isn't that peer's route, or from a peer with no route. Dropped, reported once per peer |

The session resyncs that guest on `peer-reconnected`, `peer-rejoined`,
`link-rebuild` and `steam:*`. Every other reason, including the last three
rows, is information only.
