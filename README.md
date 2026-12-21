# Couch Games SDK for Godot

Godot 4 addon for games running on the Couch Games platform: saves, achievements,
leaderboards, metadata, session stats, a multiplayer lobby and WebRTC signaling.

**What each call does, and the rules around it, are in the
[developer guide](https://developer.couchgames.com/docs).** This README covers the Godot names, what only Godot
has (sessions, packs, the build and upload tools), and the local mock.

Install it at `addons/couch-games-sdk/` in your project, then enable
"Couch Games SDK" under Project > Project Settings > Plugins. The plugin
registers a `CouchGames` autoload, and everything goes through it:

```gdscript
await CouchGames.init()
await CouchGames.save_game({"level": 3}, 25)
CouchGames.lobby.send_event("ready", {"slot": 1})
var res := await CouchGames.webrtc.connect_signaling()
```

In editor and other native debug runs the same API is served by a local relay,
so game code needs no changes to stay testable. F10 opens its debug overlay for
faking lobby players and events. Run several instances at once (Debug > Run
Multiple Instances) and they form a real lobby over a loopback socket instead of
a faked one. `CouchGames.is_mock` is true when the local relay or the mock is
answering.

The SDK never falls back to the mock on its own. A build that detects no
platform (a release export without the `steam` feature, or a Web build outside
Couch) reports `backend_name == "none"` with a failed initialization. Use the
mock only by asking for it: `couch_games/backend = "mock"`,
`couch_games/mock/force_mock`, or `--couch-mock`.

## Layout

```
core/       the CouchGames autoload and the response wrapper
backends/   the abstract backend plus the web, mock and local-relay ones
lobby/      CouchGames.lobby and its player type
webrtc/     signaling, candidate-path probing, the preflight WebRTC probe
            (webrtc_probe.gd), the rollback adapter, and the provider-neutral
            mesh
netcode/    CouchSession and the transports it rides on (the lobby tunnel and
            the WebRTC star), plus their headless gates
experience/ CouchGames.experience, the uploaded files for the current drop
game/       CouchGames.game, the files that shipped inside your build
debug/      the mock debug overlay
editor/     EditorPlugin and the Web export present-path patch
tools/      build_and_upload and its per-platform launchers
export/     HTML shell for the Web export preset
```

## Saves

```gdscript
var res := await CouchGames.load_save_result()
if res.is_safe_to_start_fresh():
    _state = _new_game()          # confirmed: this player has no save
elif res.is_found():
    _state = _from_save(res.payload)
else:
    _state = _new_game()          # show them something, but do NOT save it
    _saving_enabled = false

var write := await CouchGames.save_game(_state, 25)
if not write.persisted:
    push_warning("Save did not land: %s" % write.error)
```

`progress` is a whole percent, 0 to 100 (the platform rounds it), so `25` is a quarter of the way.

Two rules: **`load_save_result()` decides whether a player is new**, and
**`save_game()` is judged by `persisted`, not `success`**. The guide explains why:
[`loadSaveResult()`](https://developer.couchgames.com/docs/saves#load-save-result),
[`loadLatestSave()`](https://developer.couchgames.com/docs/saves#load-latest-save) and
[refused saves](https://developer.couchgames.com/docs/saving-progress#refused-saves).

| `load_save_result()` | Meaning | Safe to start fresh? |
| --- | --- | --- |
| `is_new_player()` (also `is_safe_to_start_fresh()`) | No save exists | **Yes**, the only one |
| `is_found()` | `payload` holds the save | No: merge into it |
| `is_unavailable()` | It couldn't be read; one may exist | No, and keep saving off |

It also returns `revision`, `metadata` and `host_authoritative` (true for a
player who joined someone else's session: merge into `payload` rather than
showing it). `load_latest_save()` reads the save handed to the session at
startup; use it only to re-read state you already have, since an empty payload
doesn't mean the player is new.

### `persisted`, not `success`

A refused save arrives as `{ success = true, persisted = false, conflict = true }`.
Branch on `persisted`; the SDK treats a missing `persisted` as "did not land".
If your retries are capped, ask for an honest failure:

```gdscript
var res := await CouchGames.save_game(state, 25, null, "error")
# a refusal now arrives as success = false, persisted = false, conflict = true
```

The SDK never sets this for you.

### Recovering from a refusal

Always the same:

```gdscript
if write.conflict:
    var res := await CouchGames.load_save_result()
    if res.is_found():
        await CouchGames.save_game(_merge_into(res.payload), progress, res.revision)
```

Don't require `current_revision`: it's absent when the refusal happened in the
browser.

### Trying it without the platform

The mock backend simulates the same guard, so every path above is reachable in
the editor:

```gdscript
CouchGames.mock.simulate_unread_save()        # next blind save is refused
CouchGames.mock.simulate_load_unavailable = true   # load_save_result reports "unavailable"
CouchGames.mock.simulate_host_authoritative = true # pretend this player joined
```

After `simulate_unread_save()`, calling `load_save_result()` lets the next save
through again, as on the platform.

## Experience archive API

`await CouchGames.list_experiences()` returns a `CouchGamesSDKResponse` with
openable challenges in `payload_array`, oldest first. The existing `payload`
field remains a Dictionary for compatibility. Call when the archive screen
opens, not every frame: each platform call is a server round trip. Listing
works before a session starts; the campaign-first lock returns an empty list.
The campaign itself is excluded.

```gdscript
var result := await CouchGames.list_experiences()
if result.success:
    if result.streak != null:
        show_streak(result.streak)
    for exp in result.payload_array:
        var day: String = exp.activatedAt.substr(0, 10) if exp.activatedAt != null else ""
        var nobody_done: bool = not exp.players.values().has("completed")
        print(exp.id, exp.number, exp.title, day, exp.live, exp.state, nobody_done)
else:
    push_warning(result.error)
```

The rows' fields, and what `players` and `streak` mean, are in the guide's
[`listExperiences()`](https://developer.couchgames.com/docs/experiences#list-experiences). Bridge numbers arrive as floats, so
check for null before converting to int. `result.streak` is null when the
answer carries none (a failed call).

`await CouchGames.gameplay_completed()` returns a `CouchGamesSDKResponse` too,
with the [streak](https://developer.couchgames.com/docs/gameplay#gameplay-complete) counting this completion. Games that
ignore the result keep working. `get_experience_data()`'s payload carries
`number` (null when unnumbered): show it to the player, not `experienceIndex`.

`await CouchGames.open_experience(id)` switches to an id from the list. It
returns a `CouchGamesSDKResponse`; a refusal has `success: false` and the
platform's message in `error` ([the list](https://developer.couchgames.com/docs/experiences#open-experience)), with no event
afterward. On success the event has already been delivered. **Until the event
arrives or the call fails, make no other SDK calls.** Subscribe before calling,
and clear your board and load the new puzzle from the event handler:

```gdscript
func _ready() -> void:
    await CouchGames.init()
    CouchGames.lobby.event_received.connect(_on_lobby_event)

func _open_puzzle(experience_id: String) -> void:
    var result := await CouchGames.open_experience(experience_id)
    if not result.success:
        push_warning(result.error)

func _on_lobby_event(event: String, data: Variant, _sender_user_id: String) -> void:
    if event == CouchGames.EXPERIENCE_CHANGED_EVENT:
        # Clear the board and load this puzzle; SDK calls now use the new experience.
        print(data.experienceId, data.number, data.initiatedByMe)
```

`CouchGames.EXPERIENCE_CHANGED_EVENT` is `"couchgames:experience-changed"`.
It arrives through `lobby.event_received` even in solo games, with an empty
`sender_user_id`, and in a lobby it can arrive because another member switched
([the event](https://developer.couchgames.com/docs/experiences#reserved-event-couchgamesexperience-changed)).
`lobby.get_current_game()` is lobby-only, so read the new experience from the
event or `get_experience_data()`.

The autoload's `experience_data` property is a startup snapshot; use the
awaitable getter for fresh data. Existing pack mounts remain idempotent by
filename: `load_pack()`/`load_all_packs()` do not remount an already mounted
name after a switch. Use fresh file reads or distinct pack filenames when
loading the next puzzle.

Offline, `CouchGames.mock.experiences` is a configurable `Array[Dictionary]`
in the row format above, with two default challenges. Keep it oldest first;
an empty array simulates an empty archive. A row without `players` is answered
with one built from the mock roster: you read the row's `state`, every faked or
relay player `"none"`. `CouchGames.mock.streak` (int, default 0) is the streak
both `list_experiences()` and `gameplay_completed()` report; the mock doesn't
count completions, so set it yourself. Opening a listed id updates mock
experience data/date and emits the reserved event through the usual lobby
channel before returning success. Fake guests and local relay peers prevent
switching. The local backend inherits this behavior. This is a lightweight
archive simulation: files still come from the configured mock directory and
saves/metadata keep their existing shared mock storage; it does not simulate
the platform's full handover or campaign/session eligibility checks.

## Campaign, saves, metadata and telemetry

```gdscript
var done := await CouchGames.complete_campaign()     # done.already_completed on a repeat
var sent := await CouchGames.flush_saves()           # sent.persisted, sent.flushed
await CouchGames.delete_game_metadata("settings", "volume")
await CouchGames.clear_game_metadata()
CouchGames.track("level_complete", {"level": 3, "success": true})
await CouchGames.flush_telemetry()
```

What each one does is in the guide:
[`completeCampaign()`](https://developer.couchgames.com/docs/gameplay#complete-campaign),
[`flushSaves()`](https://developer.couchgames.com/docs/saves#flush-saves),
[game metadata](https://developer.couchgames.com/docs/game-metadata) and
[telemetry](https://developer.couchgames.com/docs/telemetry). The mock records
`complete_campaign()` once (it doesn't know which experience is the campaign),
answers `flush_saves()` with nothing waiting, and keeps every `track()` call in
`CouchGames.mock.tracked_events` instead of sending it.

`get_shared_metadata()`, `set_shared_metadata(category, key, value)`, and
`delete_shared_metadata(category, key)` read and write metadata shared across all
of your games for that player (there is intentionally no clear-all;
`clear_game_metadata()` clears only the current game's metadata). Every shared
call fails on older platform builds without shared metadata support. For a game
without a developer, `get_shared_metadata()` succeeds with an empty payload, and
`set_shared_metadata()` and `delete_shared_metadata()` fail with "This game has
no shared metadata". Values sit under their category, so read
`payload[category][key]`:

```gdscript
var shared := await CouchGames.get_shared_metadata()
var tutorial = shared.payload.get("tapestry", {}).get("tutorial")
```

## Fullscreen and mute

A fullscreen button in your own UI asks for the platform's fullscreen, the play
bar's own view (the game with the bar under it), not the engine's window mode:

```gdscript
func _ready() -> void:
    fullscreen_button.visible = CouchGames.can_toggle_fullscreen()
    show_fullscreen_icon(CouchGames.is_fullscreen())
    CouchGames.fullscreen_changed.connect(show_fullscreen_icon)
    fullscreen_button.pressed.connect(_on_fullscreen_pressed)

func _on_fullscreen_pressed() -> void:
    if CouchGames.is_fullscreen():
        await CouchGames.exit_fullscreen()
    else:
        var result := await CouchGames.request_fullscreen()
        if not result.success:
            print(result.error)  # result.fullscreen is the state now
```

Call it from the player's input, as a button's `pressed` signal is: the browser
allows fullscreen only for a few seconds after a tap, click or key press.
`fullscreen_changed` reports every change, the player's too (the bar, Esc), but
not on connect.

`CouchGames.game.settings` is `{"muteAudio": bool}`, and
`CouchGames.game.settings_changed` reports each change. While `muteAudio` is
true, play no sound whatever your own sound setting says:

```gdscript
func _ready() -> void:
    _apply_mute(CouchGames.game.settings)
    CouchGames.game.settings_changed.connect(_apply_mute)

func _apply_mute(settings: Dictionary) -> void:
    var bus := AudioServer.get_bus_index("Master")
    # sound_on is your own sound setting; the platform's mute wins over it.
    AudioServer.set_bus_mute(bus, settings.muteAudio or not sound_on)
```

The rules are in the guide:
[fullscreen and mute](https://developer.couchgames.com/docs/fullscreen-and-mute).
The mock starts toggleable, not fullscreen and not muted. Set
`CouchGames.mock.fullscreen` to rehearse the player leaving fullscreen,
`CouchGames.mock.fullscreen_toggleable = false` to rehearse a phone, and
`CouchGames.mock.mute_audio` to rehearse the platform's mute; each change emits
its signal. On a platform build without these calls, both requests answer
`success: false`, "Not available", and every read is false.

## Leaderboards

Declare your boards on your game's Leaderboards tab in the developer portal,
then name one by its key:

```gdscript
func _on_run_over(time_ms: int) -> void:
    var result := await CouchGames.submit_score("best-time", time_ms)
    if result.success and result.improved:
        show_new_best(result.entry.rank)
    var read := await CouchGames.get_leaderboard("best-time", {"top": 10, "around": 2})
    if read.success:
        render_board(read.board, read.entries, read.player)
    if not result.ranked and result.entry != null:
        sign_up_button.visible = true  # a line of guests only isn't ranked

func _on_sign_up_pressed() -> void:
    await CouchGames.request_sign_in()  # signing in reloads the page
```

A board holds one line per group: the players who played the game together.
You alone, Sam alone and you with Sam are three lines, and a game makes one
line whoever in it sends the score. Each line lists its `members`, this player
first, then the others by name, then guests:

```gdscript
## "You", "You and Sam", "Sam and a guest": who played a line.
func who_played(line: Dictionary) -> String:
    var names: Array[String] = []
    for member in line.members:
        if member.is_player:
            names.append("You")
        elif member.guest:
            names.append("a guest")  # a guest's name is null
        else:
            names.append(member.name)
    if names.size() == 1:
        return names[0]
    return ", ".join(names.slice(0, -1)) + " and " + names[-1]
```

| Call | Fields on the answer |
| --- | --- |
| `submit_score(board: String, score: int)` | `entry` (`{"score", "rank"}` or null), `improved`, `ranked` |
| `get_leaderboard(board: String, options := {})` | `board` (`{"key", "name", "number", "wins", "standings"}`), `entries` (`[{"rank", "score", "is_player", "members"}]`), `player` (`{"score", "rank", "ranked", "members"}` or null), `total` |
| `request_sign_in()` | none beyond `success` and `error` |

Each of `members` is `{"name", "guest", "is_player", "avatar_url"}`, with
`name` null for a guest and `avatar_url` null for a guest or a member who
wears no avatar ([avatars](#avatars)). A line's `is_player` says this player is in it; `player` is their best
line, and `total` counts ranked lines. `options` takes `"top"`, `"around"` and
`"standings"` (`"current"` or `"previous"`). Scores and ranks are ints; a
`time` board's scores are milliseconds. `entry` is the group's line, null
whenever nothing was stored. On a board whose Repeat is First, the same group
playing again gets its first line back unchanged (`improved` false); a new
group with someone who has played it before answers `success: true` with a
null `entry`. What each call does, its defaults and every message are in the guide:
[leaderboards](https://developer.couchgames.com/docs/leaderboards).

The mock answers from boards kept in memory, by key, as the tab declares them:

```gdscript
CouchGames.mock.leaderboards = {
    "best-time": {"name": "Best time", "number": "time", "wins": "lower",
        "scores": [{"name": "sam", "score": 7012},
            {"members": ["kai", null], "score": 8100}]},
}
```

Only `"name"` is needed; `"number"`, `"wins"`, `"repeat"` (`"first"`
included), `"standings"`, `"lowest"` and `"highest"` take the platform's
defaults, and `"scores"` seeds other groups' lines: `"members"` names them,
null for a guest, and `"name"` is a line of one. The group that played is
everyone on the mock's roster when the score is sent, so a run alone is a line
of one and `CouchGames.mock.add_guest("Sam")` puts Sam in the next line; every
roster player has an account. A key
that isn't there is refused as an undeclared board is. The mock has no
calendar, so `"previous"` standings read empty. Set
`CouchGames.mock.signed_in = false` to rehearse an anonymous player: they show
as a guest, a line of theirs alone is kept but not ranked, and
`request_sign_in()` succeeds without signing anyone in. On a platform build
without these calls, each answers `success: false`, "Not available".

## Avatars

Players pick an avatar on the site. Games get it as `avatar_url`, a square
128 px PNG address, in three places: each roster entry, each leaderboard
member, and `get_player()`, which describes the player at this device.
`load_avatar(url)` downloads one and answers a `Texture2D`, or null when the
address is empty or not http(s), or the download fails, so a missing avatar and a failed one
are drawn the same way:

```gdscript
func _ready() -> void:
    var me := await CouchGames.get_player()
    name_label.text = me.name if me.name != null else "You"
    var texture := await CouchGames.load_avatar(me.avatar_url)
    if texture != null:
        avatar_rect.texture = texture
    else:
        initial_label.text = name_label.text.left(1)  # no avatar: draw the initial
```

| Call | Fields on the answer |
| --- | --- |
| `get_player()` | `name`, `avatar_url` and `profile_username`, each a String or null |
| `load_avatar(url)` | a `Texture2D`, or null |

`get_player()` gives null for all three to a player without an account, and on
a failure. Their public profile is `https://couchgames.com/u/<profile_username>`.
It has no id: the player's roster entry is `lobby.get_me()`. A second player on
the same device gets the same answer. `load_avatar()` keeps each texture by
address, so asking again costs nothing, and calls for an address already
downloading wait for that download. It keeps going while the game is paused
and gives up after `AVATAR_TIMEOUT_S` seconds. A failure isn't kept, so call
it when the roster or board changes, not on every redraw. `CouchGames.get_player()`
is the signed-in person; `CouchGames.lobby.get_player(user_id)` is a roster
entry. The guide has the rest: [the player](https://developer.couchgames.com/docs).

The mock's local player wears `CouchGames.mock.local_avatar_url` (or the
`couch_games/mock/local_avatar_url` setting), "" for none, while
`CouchGames.mock.signed_in` is true; changing either updates the roster. On a
local-relay guest, set them before joining: the host doesn't hear a change
made after.
`CouchGames.mock.set_guest_avatar(user_id, url)` gives a fake guest one. A
platform build without `get_player()`, and the Steam backend, answer
`success: false`, "Not available".

## Lobby events

`CouchGames.lobby` is the session: the roster of everyone in it, and a tunnel
for sending named events between them. It is push-driven — the platform pushes
roster changes and events, the SDK turns them into signals — so there is nothing
to poll, no socket to open and no room to join. Connect and you are in.

```gdscript
func _ready() -> void:
    await CouchGames.init()
    CouchGames.lobby.event_received.connect(_on_lobby_event)
    CouchGames.lobby.players_changed.connect(_on_players_changed)
    CouchGames.lobby.refresh_players()
```

`refresh_players()` is the one piece of bookkeeping. Signals only fire on
*change*, so a scene that connects after the roster already arrived would sit
empty until somebody next joined; calling it once after `init()` replays the
current roster through the same handler. `lobby.is_available` tells you whether
there is a session at all — false in a single-player context, always true under
the mock.

### Sending

```gdscript
CouchGames.lobby.send_event("player-ready", {"slot": 1})                    # everyone else
CouchGames.lobby.send_event("match-start", {"seed": 42}, {"role": "guest"}) # guests only
CouchGames.lobby.send_event("deal", hand, {"user_id": player.user_id})      # one player
```

Without a target the event reaches **every other client** in the session.
`{"user_id": ...}` and `{"role": "host"|"guest"}` narrow it, and the two AND
together when you pass both.

**You never receive your own event back,** so apply the local effect when you
send (the example below does this in `_mark_ready()`). Delivery rules are in
the [lobby guide](https://developer.couchgames.com/docs/multiplayer#talk-through-the-lobby),
and what to do after a dropped connection in
[Recover from dropped connections](https://developer.couchgames.com/docs/multiplayer#recover-from-dropped-connections).

`data` must be JSON-serializable — dictionaries, arrays, strings, numbers,
bools, null. `Vector2` and friends are not; pack them yourself. Payloads go
through a JSON round trip on the way, which means **numbers arrive as floats**:
write `int(data["slot"])`, never `data["slot"] as int` on a value you are about
to use as an index.

### Receiving

```gdscript
func _on_lobby_event(event: String, data: Variant, sender_user_id: String) -> void:
    match event:
        "player-ready":
            _mark_ready(sender_user_id)
        "match-start":
            _start_match(int(data.get("seed", 0)))
```

Event names are yours to choose, except platform-reserved `couchgames:*` events
(including `couchgames:experience-changed`) and `couch-net`, which belongs to
`CouchSession`, which frames its own netcode over the same tunnel. If you are
sending state at frame rate, use that instead of hand-rolling it on top of
`send_event` — see [Sessions](#sessions). The tunnel is a relay through the
platform, fine for lobby traffic and turn-based moves, not a rollback transport.

### The roster

`players_changed(players)` carries the full new roster after any membership,
status or slot change — ping churn deliberately doesn't fire it, so you can
connect a UI rebuild to it without throttling. `player_joined(player)` and
`player_left(player)` fire first, so a `players_changed` handler always sees the
final roster.

```gdscript
var everyone := CouchGames.lobby.get_players()   # Array[CouchLobbyPlayer]
var host     := CouchGames.lobby.get_host()
var guests   := CouchGames.lobby.get_guests()
var sam      := CouchGames.lobby.get_player(user_id)  # null when they aren't here
var me       := CouchGames.lobby.get_me()        # null when no lobby is active
if CouchGames.lobby.is_host():
    ...
```

Each `CouchLobbyPlayer` has `user_id`, `username`, `role` (`"host"`/`"guest"`, or
`""` while the platform names none, as for a solo player nobody has joined),
`is_host`, `status` (`"lobby"`, `"playing"`, `"browsing"`, `"disconnected"`),
`experience_id`, `controller_slot` (`-1` when unassigned), `ping` (`-1` when
unknown) and `avatar_url` (`""` when they wear no avatar; see
[avatars](#avatars)).

### Example: a ready-up screen

Everyone marks themselves ready; the host notices the roster is unanimous and
broadcasts the start, seed included, so every client generates the same level.

```gdscript
extends Control

const READY_EVENT := "player-ready"
const START_EVENT := "match-start"

var _ready_ids := {}


func _ready() -> void:
    await CouchGames.init()
    %ReadyButton.pressed.connect(_on_ready_pressed)

    var lobby := CouchGames.lobby
    if not lobby.is_available():
        _start_match(randi())  # no session: nobody to wait for
        return
    lobby.event_received.connect(_on_lobby_event)
    lobby.players_changed.connect(_on_players_changed)
    lobby.player_left.connect(_on_player_left)
    lobby.refresh_players()


func _on_ready_pressed() -> void:
    # Our own event never comes back, so mark ourselves here.
    _mark_ready(CouchGames.lobby.get_me().user_id)
    CouchGames.lobby.send_event(READY_EVENT)


func _on_lobby_event(event: String, data: Variant, sender_user_id: String) -> void:
    match event:
        READY_EVENT:
            _mark_ready(sender_user_id)
        START_EVENT:
            _start_match(int(data.get("seed", 0)))


func _mark_ready(user_id: String) -> void:
    _ready_ids[user_id] = true
    _refresh_roster()
    # One authority decides when the match starts, and it is always the host.
    if CouchGames.lobby.is_host() and _everyone_ready():
        var match_seed := randi()
        CouchGames.lobby.send_event(START_EVENT, {"seed": match_seed})
        _start_match(match_seed)


func _everyone_ready() -> bool:
    var players := CouchGames.lobby.get_players()
    if players.is_empty():
        return false
    for player in players:
        if not _ready_ids.has(player.user_id):
            return false
    return true


func _on_player_left(player: CouchLobbyPlayer) -> void:
    # A player who leaves half-readied would otherwise hold the match forever.
    _ready_ids.erase(player.user_id)


func _on_players_changed(_players: Array) -> void:
    _refresh_roster()


func _refresh_roster() -> void:
    %RosterList.clear()
    for player in CouchGames.lobby.get_players():
        var mark := "✓" if _ready_ids.has(player.user_id) else "…"
        %RosterList.add_item("%s %s%s" % [mark, player.username,
            " (host)" if player.is_host else ""])


func _start_match(match_seed: int) -> void:
    seed(match_seed)
    get_tree().change_scene_to_file("res://match.tscn")
```

Two habits are worth copying out of that. The host is the only one who decides
the match starts, because every client running `_everyone_ready()` would
otherwise broadcast its own start the moment the last ready arrived. And the
ready set is keyed by `user_id` and pruned in `player_left`, because the roster
is the source of truth about who is present — the events only say what those
people did.

### Trying it without the platform

In editor debug runs the lobby is served by the local relay (or the mock, when
selected explicitly), so all of the above runs in the
editor. F10 opens the debug overlay: add fake guests, send an event **as** one
of them with the same targeting filters the server applies, and watch the event
log, which shows each event's direction and who it was delivered to. For
automated tests the overlay's buttons are just calls you can make yourself:

```gdscript
var guest_id := CouchGames.mock.add_guest("Tester")
CouchGames.mock.simulate_event("player-ready", {}, guest_id)
CouchGames.mock.set_player_status(guest_id, "playing")
CouchGames.mock.remove_player(guest_id)
```

`CouchGames.mock` is null on the real platform, and
`couch_games/mock/latency_ms` puts a delay on delivery if you want to see what
your UI does while an event is in flight.

Fake guests only go so far, though — they have no game running behind them. Run
several real instances instead (Debug > Run Multiple Instances) and they form an
actual lobby over a loopback socket, events and all, with `--couch-role=host` or
`--couch-role=guest` pinning which is which. Only the host instance can change
the roster or simulate events; the others will warn if you try.

## Sessions

> Most host-authoritative games don't wire a session by hand: `CouchLobbySession`
> picks the transport, runs the session and binds a `CouchConnection` for you.
> See [the standard driver](docs/connections.md#couchlobbysession-the-standard-driver).
> This section is what it does underneath.

`CouchSession` is a host-authoritative session on top of the lobby: the host is
the only machine that advances the game, one guest is pinned as the player that
sends `input` and `intent`, everyone else spectates, and the host broadcasts
`snapshot`s. It owns the epoch, per-kind sequence tracking, the authorized-guest
pin and the hello handshake, and it rides on a `CouchTransport` — either the
**lobby tunnel** (`CouchLobbyTransport`, every envelope relayed through the
platform as a `couch-net` event) or the **WebRTC star** (`CouchStarTransport`,
each guest holding one datagram link to the host). Which one is a decision the
game makes **once, at boot**, and `CouchSessionTransport` is where it is made:

```gdscript
var _transport: Object
var _session: CouchSession
var _connection := CouchConnection.new()


func _ready() -> void:
    await CouchGames.init()
    var picked: Dictionary = await CouchSessionTransport.pick(CouchGames.lobby, CouchGames.webrtc)
    if picked.transport == null:
        push_error("no session transport: " + picked.error)   # refused -- see below
        if picked.error.begins_with(CouchSessionTransport.ERROR_WEBRTC_BLOCKED):
            show_message(CouchWebRTCProbe.describe(picked.probe.reason))
        return
    _transport = picked.transport
    _session = CouchSession.new(CouchGames.lobby, _transport)
    add_child(_connection)
    _connection.bind(_session, CouchGames.lobby)   # drops, away and reconnects; see below
    _session.session_started.connect(_on_session_started)
    _session.session_stopped.connect(_on_session_stopped)
    _session.input_received.connect(_on_input)
    _session.snapshot_received.connect(_on_snapshot)
    CouchGames.lobby.players_changed.connect(func(_p): _session.evaluate(Time.get_ticks_msec()))
    _session.evaluate(Time.get_ticks_msec())


func _process(_delta: float) -> void:
    var now := Time.get_ticks_msec()
    _transport.poll(now)   # always first: this frame's arrivals, then the session's timers
    _session.poll(now)
```

`pick(lobby, webrtc, prefer, probe_timeout_ms, require_datagram)` returns `{transport, kind, error, probe}`. `prefer` is
one of `CouchSessionTransport.PREFER_AUTO` (the default), `PREFER_STAR`,
`PREFER_LOBBY` or `PREFER_ROUTED`; `kind` reports what was built (`"star"`,
`"lobby"`, `"routed"`, or `"none"` on a refusal). `resolve_kind(prefer)` answers the same question without
building anything.

**The choice is a function of the build, never of the moment.** `PREFER_AUTO`
picks the star when the build has a WebRTC implementation
(`CouchStarTransport.is_webrtc_available()` — install `webrtc_native` for
native exports; the browser supplies it on the web) and the tunnel otherwise,
so a project that never installs one gets the tunnel with no configuration.
Nothing that can differ between two players in one lobby — signaling being
reachable, a roster that has not settled, an ICE failure — ever changes the
kind: every player must land on the **same** wire, and two peers on different
ones both stay engaged, each sending frames the other has no link for, with no
error anywhere. Those conditions are **refusals** instead: `transport` is
null, `error` says why, and a `push_error` names it. Retry with the same
preference if you like; never fall back to the other kind. For the same
reason, ship every export of a game with the same addons — a web build and a
`webrtc_native`-less desktop build would resolve differently.

There is no switching mid-session. A different transport means a new session,
constructed the same way.

**`PREFER_ROUTED`** is the exception, and the way to keep a WebRTC-blocked
player in the game. It builds a `CouchRoutedTransport`: the host assigns each
guest its own wire before that guest's traffic flows, WebRTC where it works and
the lobby tunnel where it doesn't, and never changes it in place. So a blocked
probe or a failed signaling join is not a refusal there; that player gets the
tunnel. Pass `require_datagram = true` for a game that can't live with the
tunnel's latency, and those players are refused instead. How it works, how a
dead link moves to the tunnel and what the tunnel costs:
[docs/connections.md](docs/connections.md#routing-webrtc-where-it-works-the-tunnel-where-it-doesnt).

**Preflight probe.** Starting a star only joins signaling, so a player whose
browser or network blocks WebRTC so thoroughly that even TURN fails would get a
star whose links silently time out. After the star starts, `pick()` therefore
runs `CouchWebRTCProbe` against the ICE servers signaling returned: it opens a
throwaway peer connection and checks that this machine can gather a candidate
that reaches a STUN or TURN server. If not, `pick()` refuses with
`webrtc-blocked:<reason>` (`webrtc-unavailable`, `no-candidates` or `no-route`)
and the probe result in `picked.probe` (`ok`, `reason`, `host`, `srflx`,
`relay`, `servers`, `elapsed_ms`; `{}` when no probe ran).
`CouchWebRTCProbe.describe(picked.probe.reason)` is a sentence you can show the
player. Like every other refusal it is per-machine and never a fallback to the
tunnel. A pass means "not obviously blocked", not "will connect": it does not
test the remote peer. `relay` reports whether a TURN allocation succeeded, if
your game wants to be stricter. Pass `probe_timeout_ms <= 0` to skip the probe
(the default is `CouchWebRTCProbe.DEFAULT_TIMEOUT_MS`, 5 seconds, and it ends
early when it has what it needs).

Two things the star does that the tunnel does not, both proven by
`netcode/fixtures/run_star_session.gd`: `_transport.poll()` **must** run every
frame, before `_session.poll()` (the tunnel's `poll()` is a documented no-op so
the loop above is unconditional); and `CouchSession` does not treat a dropped
link as a departure — `evaluate()` on `players_changed` is what stops the
session when the pinned guest leaves, on either transport.

### Multiple input players

By default one guest sends input. To let more do so, pass a policy:

```gdscript
var policy := CouchSessionPolicy.new()
policy.max_input_players = 4   # guests with an input slot; the host is slot 0 and is not counted
_session = CouchSession.new(CouchGames.lobby, _transport, policy)
_session.player_joined.connect(_on_player_joined)   # (peer_id, slot), host side
_session.player_left.connect(_on_player_left)       # (peer_id, slot), host side
```

The first `max_input_players` guests (lowest `controller_slot`, then
`user_id`) get slots `1..N`, and the rest spectate at `-1`. A slotted guest
leaving no longer stops the session. The host emits `player_left`, and the freed
slot goes to the next waiting spectator or newcomer (lowest slot first), which
fires `player_joined`. That guest's own session emits
`local_slot_changed(old, new)`. After `session_started` the host emits
`player_joined` for every starting player, so a game can spawn and despawn
player entities from these two signals alone. Every change of the slot map is
re-broadcast in the host's hello, and `session.slots` returns a copy of it. A
host restart is still a new epoch, which every guest sees as `session_stopped`
then `session_started`. Proven by `netcode/fixtures/run_session_players.gd`.

### Dropped links and restarted players

When a guest's link is rebuilt or replaced on any backend (the transport
reports `peer-reconnected`, `peer-rejoined`, `link-rebuild` or a `steam:` gap),
the host holds that guest's intent and input and asks it to hello again. The
guest's session emits `session_stopped("link-reset")` then `session_started`,
and sends no gameplay until the next snapshot, so your `hello_received` handler
must send a complete one. Intents the guest's game sends in that window, or
while its link is down, are held for up to 3 seconds and sent in order right after that snapshot
(see [Intents sent during a drop](docs/connections.md#intents-sent-during-a-drop)).
A move that sets something with a key, such as a tile or a cell, can go through
`send_state(key, value)` instead: it is kept until the host confirms it, with
no time limit, and sent again after every resync
(see [State moves](docs/connections.md#state-moves-kept-until-the-host-has-them)).
The other players are not affected. This also covers
a guest whose game restarted while the lobby still held its place: its first
messages are accepted even though its counters started again from 1. Other gap
reasons are only diagnostic.

On Couch, the lobby transport reports `peer-reconnected` from the platform's
away flow: the reserved events `couchgames:peer-reconnected` (a player who
dropped or reloaded is back) and `couchgames:reconnected` (your own connection
is back, which counts for every other player), and from a roster row coming
back from `disconnected` on a backend that doesn't send those events. One
reconnect raises one gap, even when both the event and the roster report it.
The slot is held while the platform holds the player (60 s away); after that
the player has left.

What this means for your game, step by step, with the editor commands to try
it: [docs/connections.md](docs/connections.md).

A guest whose host leaves stops with `host-left`, including in a two-player
lobby. `roster-too-small` now means the guest is gone from the roster as well.

### Connection state

`CouchConnection` turns all of the above into one state for the local player
(`connecting`, `syncing`, `live`, `reconnecting`, `ended`) and one for each other
player (`connected`, `away`, `gone`). It also shows a notice off the web, where
the platform doesn't draw its own. Bind one to every session. A `CouchSession`
without one logs a single warning per run. The states, the end reasons and how
to replace the notice are in [docs/connections.md](docs/connections.md#couchconnection-one-state-for-the-whole-connection).

## Experience files

Files uploaded to an experience are addressed by **basename**, never by URL
([guide](https://developer.couchgames.com/docs/level-files#experience-files)).

```gdscript
func _ready() -> void:
    await CouchGames.init()
    await CouchGames.experience.load_all_packs()
    var manifest := load("res://experience/manifest.tres")
```

`load_all_packs()` loads every `.pck`/`.zip` on the experience and returns the
names it loaded, so **you never have to agree a filename with whoever uploads
the experience**. What a pack is called stops mattering; everything structural
lives inside it, at `res://` paths you chose when you built it. Packs load in
upload order, which is the order that decides the winner if two carry the same
path.

`load_pack("level.pck")` does one by name if you'd rather be explicit. Either
way the bytes are written under `user://couch_experience/` and handed to
`ProjectSettings.load_resource_pack()`, so the pack's contents appear at their
own `res://` paths. Both are idempotent — loading the same name twice is a no-op
— and safe to call as late as you like.

For files you want to read rather than mount:

```gdscript
var bytes   := await CouchGames.experience.get_file("layout.bin")
var text    := await CouchGames.experience.get_file_text("notes.txt")
var config  := await CouchGames.experience.get_file_json("rules.json")
var names   := CouchGames.experience.list_files()
var has_it  := CouchGames.experience.has_file("rules.json")
var url     := CouchGames.experience.get_file_url("sprite.png")
```

An `await` resolves whether the download finished before or after you asked.
On failure you get an empty result and a pushed error naming the cause.
`get_file_url()` is synchronous, returns `""` without pushing an error when the
file is absent, and returns a local file path under the mock.

Off-platform, the mock backend serves these from a directory in your project
(`couch_games/mock/experience_files_dir`, default `res://experience_files`), so
an experience can be built and played in the editor before it is ever uploaded.

## Build files

A build file is anything you drop next to your export before uploading. The
deploy step below zips **every** file under `res://build/web`, so a pack you put
at `res://build/web/packs/rooms.pck` ships with the build and is addressed as
`"packs/rooms.pck"` — a path relative to the build, never a URL.

```gdscript
func _ready() -> void:
    await CouchGames.init()
    await CouchGames.game.load_pack("packs/rooms.pck",
        func(got: int, total: int) -> void:
            bar.value = 0.0 if total <= 0 else float(got) / total)
```

This is the **pull** half of the pack story, and the difference from experience
files is the point. Experience files are pushed — the platform starts
downloading them before your game frame even mounts — so by the time you ask,
there is no download left to watch. A build pack is not fetched until you call
`load_pack()`, which is what makes the progress callback possible. You decide
when the download happens.

`on_progress` is optional and called as `f(downloaded_bytes, total_bytes)`.
`total_bytes` is `-1` until the size is known, so check it is positive before
dividing. It is a per-call callback rather than a signal so that two packs
loading at once report to their own listeners with nothing to filter.

Loading is idempotent, and two calls for the same pack while it is still in
flight share the one download. Use `is_pack_loaded("packs/rooms.pck")` to ask.
A download that goes 30 seconds without receiving a byte is abandoned and
`load_pack()` returns `false` — an idle timeout, not a total one, so a large
pack on a slow connection is left alone as long as it keeps arriving.
Anything else you shipped, you can fetch yourself: `CouchGames.game.build_root()`
gives you the directory to join a path onto.

There is deliberately no `load_all_packs()` here. `CouchGames.experience` has
one because somebody *else* uploads an experience and you cannot know the
filenames; a build pack ships with the code that loads it, so you already do.

Off-platform this reads from `couch_games/mock/build_files_dir` (default
`res://build/web`) with `FileAccess` instead of HTTP — the same directory that
gets zipped, so the file you load in the editor is the file that ships.

**Build the pack with the same Godot version you export the game with.** The
engine refuses a pack written in a newer pack format than it understands, and
all `load_pack()` can tell you is `'packs/rooms.pck' is not a loadable resource
pack`. The real cause is the engine error just above it in the log:
`Pack version unsupported: <n>`. Exporting the game with an older editor than
the one that produced the pack is the easy way to do this to yourself.

## Shared game assets

Shared assets are files published separately from a game build: audio, optional
packs, or large resources that can change without a new export. Address them by
a logical relative path, never by constructing a URL. At launch, the platform
selects one immutable manifest snapshot; each name resolves to a content-hashed
object in that snapshot. Existing launches therefore keep their mapping when a
new upload replaces or removes the logical name.

```gdscript
func _ready() -> void:
    await CouchGames.init()

    # This is a manifest-resolved immutable URL, not root + filename.
    var url := await CouchGames.game.get_shared_file_url("audio/theme.ogg")
    var info := await CouchGames.game.get_shared_file_info("audio/theme.ogg") # {"success", "error", "url", "sha256", "size", "local_path"}
    var bytes := await CouchGames.game.get_shared_file("audio/theme.ogg")

    if await CouchGames.game.load_shared_pack("packs/common.pck"):
        var room := load("res://shared/rooms/lobby.tscn")
```

`shared_root()` returns the explicit platform root for the current launch, or
an empty string when shared assets are unavailable. It is useful for display or
diagnostics, but a root plus a filename is not a download URL: use
`get_shared_file_url()` so the parent SDK applies its manifest mapping. Both
byte and URL calls are asynchronous. `get_shared_file()` accepts an optional
`on_progress(downloaded_bytes, total_bytes)` callback with the same 30-second
no-byte timeout as build-file downloads. Concurrent reads of the same immutable
file share one transfer; only the caller that starts it receives progress.

Paths follow the guide's [rules](https://developer.couchgames.com/docs/level-files#shared-game-assets); the SDK encodes
them. Empty shared files are valid for raw reads; `load_shared_pack()` rejects
empty and invalid pack bytes.

Shared packs stage below `user://couch_shared/` with the root identity, content
hash, and logical path. A mounted pack is process-global and idempotent;
`is_shared_pack_loaded(path)` is false until that path has been resolved in the
current launch. Staging paths prevent equal pack filenames from different games
or revisions aliasing each other. They do not isolate the `res://` paths inside
packs: choose distinct resource paths and load order deliberately when packs can
overlap.

A standalone Web export without a Couch Games page around it keeps the mock for
other calls, but has no shared assets, since it has no launch manifest.

For editor, native, and local-relay runs, the mock reads ordinary files from
`couch_games/mock/shared_files_dir` (default `res://shared_files`) and hashes
their bytes for the same immutable identity rules. No local manifest or hashed
copy is required. If those assets are intended to be remote-only, exclude the
directory from each export preset (for example, add `shared_files/**` to its
`exclude_filter`) so they do not ship inside the game build.

### Publishing shared assets

```
./addons/couch-games-sdk/tools/upload_shared_assets.sh  <game-slug> [dir] [--overwrite]    macOS/Linux
.\addons\couch-games-sdk\tools\upload_shared_assets.ps1 <game-slug> [dir] [--overwrite]    Windows
```

Or use Project > Tools > "Couch Games: Upload Shared Assets…", which runs the
same pipeline on a background thread. `dir` defaults to
`couch_games/mock/shared_files_dir` -- the same directory the mock reads in the
editor, so what you tested locally is what gets published -- and needs
`COUCHGAMES_API_KEY` in the environment or a `.env` at the project root, same
as the build upload.

`.import` sidecars and dot-prefixed files/directories (`.gdignore`,
`.DS_Store`, …) are skipped automatically. A logical path that already exists
on the platform is left untouched unless `--overwrite` is passed, in which
case its contents are replaced; either way, remote files that are absent
locally are never removed.

## Deploying a build

```
./addons/couch-games-sdk/tools/build_and_upload.sh  <game-slug>    macOS/Linux
.\addons\couch-games-sdk\tools\build_and_upload.ps1 <game-slug>    Windows
```

Or use Project > Tools > "Couch Games: Build & Upload Web…", which runs the same
pipeline on a background thread. Either way you need a "Web" export preset and
`COUCHGAMES_API_KEY` in the environment or in a `.env` at the project root;
`DEV_PORTAL_URL` overrides the portal it uploads to.

If the build you ship is a differently-named preset -- an engine/experience
split, a platform-only preset carrying the Couch HTML shell -- point
`couch_games/deploy/preset` at it. Nothing else selects the preset, so a project
that leaves this on the default deploys "Web" no matter which preset it exports
by hand, and the mismatch surfaces as a build that boots into nothing on the
platform.

## Project settings

The plugin registers these under Project Settings (Advanced), all optional:

| Setting | Default | Purpose |
| --- | --- | --- |
| `couch_games/mock/force_mock` | `false` | Use the mock even in a platform web export |
| `couch_games/mock/enable_debug_overlay` | `true` | Show the overlay when the mock is active |
| `couch_games/mock/overlay_toggle_key` | `F10` | Key that toggles the overlay |
| `couch_games/mock/shared_files_dir` | `res://shared_files` | Directory used for mock shared assets |
| `couch_games/mock/latency_ms` | `0` | Artificial delay on every awaited verb |
| `couch_games/mock/local_username` | `Player 1` | Name of the local player in the mock |
| `couch_games/mock/local_avatar_url` | `""` | Avatar address of the local player in the mock |
| `couch_games/mock/experience_name` | project name | Title reported by the mock |
| `couch_games/mock/experience_url` | `https://couch.games/mock` | URL reported by the mock |
| `couch_games/mock/experience_files_dir` | `res://experience_files` | Where the mock reads experience files from |
| `couch_games/mock/build_files_dir` | `res://build/web` | Where the mock reads build files from |
| `couch_games/local/enabled` | `true` | Allow the loopback lobby in debug builds |
| `couch_games/local/port` | `8974` | Port the loopback lobby binds |
| `couch_games/deploy/slug` | `""` | Slug remembered by the Build & Upload dialog |
| `couch_games/deploy/preset` | `"Web"` | Export preset that Build & Upload exports |

`--couch-mock` as a user arg forces the mock for a single run; `--couch-role=host`
or `--couch-role=guest` pins an instance's role in the loopback lobby.

## WebRTC connections

Beside the calls in the guide, `CouchGames.webrtc` has helpers of its own:

| Member | What it's for |
| --- | --- |
| `room_id_for_code(code)` | The signaling room id for a share code, so host and guest land in the same room; it normalizes with `normalize_room_code(code)` (upper case, no spaces) |
| `local_peer_id`, `room_id`, `is_signaling_connected()` | Your peer id (the lobby `userId`) and signaling room id after a connect, and whether the socket is open |
| `get_present_peers()` | The peers in the room right now, never including you |
| `is_path_probe_available()`, `get_connection_paths()`, `get_connection_state_events()` | Diagnostics: which network path each WebRTC connection took (UDP or TCP, relayed or not) and how its state changed. Web exports only; read them at diagnostics rate, never per frame |

`CouchGames.webrtc` remains the low-level signaling API. Games that want an
engine `MultiplayerPeer` can use the additive high-level façade:

```gdscript
var connection := CouchWebRTCConnection.new(CouchGames.webrtc)
connection.name = "Transport" # identical RPC path on every peer
connection.udp_first = true    # optional; defaults false
add_child(connection)
connection.connection_ready.connect(func(): print("mesh ready"))
connection.start()
```

`WebRTCMultiplayerConnection` is the provider-neutral core. Its signaling
source is duck typed (`connect_room`, `send`, `close` plus peer/signal events),
so non-Couch providers can use it without inheriting an SDK class. It owns peer
discovery, deterministic net ids, SDP/ICE generation and acknowledgement,
strict identify validation, timeouts, and targeted recovery. Application
policy—such as when an input stall warrants recovery—stays outside it.

Only one `CouchWebRTCConnection` may own a `CouchWebRTC` instance at a time,
because the backend exposes one physical signaling socket. Low-level
`CouchGames.webrtc` users are otherwise unaffected.

`CouchWebRTCSignalingSource` replaces the consumer-specific adapter name.
`CouchRollbackSignalingAdapter` remains as a compatibility subclass for one
migration release. It is about signaling only. For a rollback game's
connection states (reconnecting, away players, the end of a match), bind a
`CouchRollbackAdapter` (netcode/); see
[Rollback games](docs/connections.md#rollback-games-couchrollbackadapter).

### Verbose logging

The WebRTC layer's console lines (connection lifecycle, `NETPATH STATE`
transitions) are off by default so a release build never writes to the
player's browser console. Call `CouchGames.set_verbose_logging(true)` from
the game's own diagnostics flag to turn them on; diagnostic/recording APIs
like `state_events()` keep working either way.

## WebRTC signaling lifecycle

`CouchGames.webrtc` owns signaling for the SDK. Calls to
`connect_signaling()` are serialized because each backend exposes one physical
signaling socket. A newer connect supersedes an older pending request, while
`disconnect_signaling()` cancels the desired lifecycle; if a canceled backend
promise later succeeds, the SDK closes that stale socket before allowing a
replacement to start. Backends implementing the SDK contract must make
`webrtc_disconnect()` invalidate pending post-await work and emit
`webrtc_signaling_closed` when either a pending or live physical connection is
gone.

Unexpected socket closure reconnects automatically by default without touching
established WebRTC peer connections. `signaling_reconnecting` and
`signaling_reconnected` expose that lifecycle; an explicit disconnect stops the
loop. `request_ice_servers()` and successful automatic reconnects update
`CouchGames.webrtc.ice_servers` and emit `ice_servers_updated`. The bundled
`CouchWebRTCSignalingSource` forwards those values through the optional,
SDK-neutral `get_connection_config()` / `connection_config_updated` transport
capability so future peer rebuilds use current TURN credentials.

## Optional Steam and shared achievements

The same SDK now supports an optional runtime-selected Steam adapter and
`CouchGames.achievements`. See [Steam setup, dependency pin, API contracts,
tests, and open live acceptance gates](docs/steam.md). Existing Couch, mock,
local relay, and Web APIs remain available.

### Backend initialization and retry

| Member | What it's for |
| --- | --- |
| `initialization_state`, `initialization_state_changed(state)` | Current lifecycle state (`"initializing"`, `"ready"`, `"degraded"`, `"failed"`) and signal emitted on transitions |
| `initialization_error`, `initialization_error_code` | Raw provider failure text and stable error code (`"steam-not-running"`, `"timeout"`, `"no-platform"`, etc.) |
| `initialization_timeout_ms` | Default `init()` timeout in ms (`10000`, overridable via `couch_games/initialization_timeout_ms`) |
| `can_retry_init()`, `retry_init()` | Returns whether the failure is retryable (e.g. Steam not running yet) and re-runs `init()` when it is |
| `get_user_error_message()` | Player-facing message for `initialization_error_code` (empty when not failed) |
| `supports(capability)`, `capabilities_changed` | Checks current provider capability availability (while `"ready"` or `"degraded"`) and signals capability updates |
| `select_backend(...)` | Static pure backend-selection policy returning `"couch"`, `"steam"`, `"local"`, `"mock"`, or `"none"` |

See [docs/steam.md](docs/steam.md#initialization-and-failure-codes) for error codes and retry semantics.

### Lobby lifecycle and send status

`CouchGames.lobby` exposes backend-agnostic lobby membership, invite, and link-status members (see [docs/steam.md](docs/steam.md#lobbies-events-sessions-and-ui) and [docs/connections.md](docs/connections.md#link-gaps-transport_gappeer_id-reason)):

| Member | What it's for |
| --- | --- |
| `lobby_id`, `get_backend_name()` | Active backend lobby id (empty when idle) and active lobby backend name (`"steam"` or `""`) |
| `leave()`, `open_invite_overlay()` | Leaves the active backend lobby, or opens the provider's invite overlay (`CouchGamesSDKResponse`) |
| `consume_join_request()`, `join_requested(lobby_id)` | Consumes a pending launch/invite join request id, or receives live join requests |
| `try_send_event(event, data, target)` | Like `send_event()`, returns provider acceptance (`bool`) after validating JSON payload and target |
| `state_changed(state)`, `operation_failed(code, message)` | Signals emitted on lobby state transitions and failed membership operations |
| `event_send_failed(code, message, peer_id)`, `transport_gap(peer_id, reason)` | Signals emitted when a send fails validation/delivery or the underlying link reports a gap |

## Platform calls quick reference

Full parameter and response semantics live in the [developer guide](https://developer.couchgames.com/docs). The Godot names not shown in the examples above:

| Area | Godot members |
| --- | --- |
| Gameplay & stats | `gameplay_start()`, `gameplay_end()`, `get_session_stats()` |
| Experience & metadata | `get_experience_date()`, `get_game_metadata()`, `set_game_metadata(category, key, value)`, `get_shared_metadata()`, `set_shared_metadata(category, key, value)`, `delete_shared_metadata(category, key)` |
| Achievements | `unlock_achievement(key)`, `get_achievements()` |
| Play modes | `get_play_mode()`, `get_share_code()`, `is_joining()`, `play_mode_selected(mode, code)` |
| WebRTC signaling | `webrtc.send_signal(peer_id, data)`, `webrtc.request_peers()`, signals `webrtc.signal_received`, `webrtc.peer_joined`, `webrtc.peer_left`, `webrtc.peer_exists`, `webrtc.signaling_closed`, `webrtc.peers_updated` |
