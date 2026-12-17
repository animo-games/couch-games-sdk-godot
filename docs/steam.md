# Optional Steam backend

The SDK remains one addon and one `CouchGames` autoload. Steam is optional.
Game synchronization and achievement eligibility remain game code. No game
integration is included in this change.

## Dependency pin and compatibility evidence

Use **Godot 4.7 stable official, hash `5b4e0cb0f`**, the normal Godot export
templates, **GodotSteam 4.23 GDExtension**, and its **Steamworks 1.65** runtimes.
Supported release targets for this adapter are **Linux x86_64** and **Windows
x86_64**. Do not combine this GDExtension with a GodotSteam module engine.

The exact archive URL and SHA-256 are in
[`steam/dependency-lock.json`](../steam/dependency-lock.json). Install that archive
under `res://addons/godotsteam/`; keep its extension descriptor and bundled
`linux64/libsteam_api.so` / `win64/steam_api64.dll` dependency paths intact.
The addon itself vendors no native binaries. Pin the SDK commit containing this
implementation when consuming it; the prior baseline commit
`f90557e85ea05dee208aab16e70d1e49c2012725` does not contain Steam support.

Verified locally on October 5, 2026: installed Godot reports
`4.7.stable.official.5b4e0cb0f`; the checksum-pinned package loads on Linux x86_64
and exposes the expected methods and callback signatures. The SDK also parses
and passes its deterministic contracts with **no Steam extension installed**.
Linux, Windows and Web package builds/inspections and Linux/Chromium smoke
runs are now verified without an App ID; see the reproducible checks below.
Native Windows execution passed in remote CI. Live Linux initialization and
private lobby create/leave, plus a two-account Linux/Windows public lobby,
bidirectional reliable events and an applied session baseline passed for app
`5310050` on October 8, 2026. Invitations, link recovery, host departure,
achievement storage and packaged live acceptance remain **unverified release gates**.
Fake results must not be recorded as live acceptance.

Primary references used for the spike:

- [Official pinned GDExtension release](https://codeberg.org/godotsteam/godotsteam/releases/tag/v4.23-gde)
- [Pinned source and bundled API documentation](https://codeberg.org/godotsteam/godotsteam/src/tag/v4.23)
- [Steam Networking Messages](https://partner.steamgames.com/doc/api/ISteamNetworkingMessages)
- [Steam networking type limits](https://partner.steamgames.com/doc/api/steamnetworkingtypes)
- [Steam lobby invitations and ownership](https://partner.steamgames.com/doc/api/ISteamMatchmaking)
- [Steam achievements and storage](https://partner.steamgames.com/doc/api/ISteamUserStats)

Signatures verified against both source and the loaded extension:

| Native API | Adapter behavior |
| --- | --- |
| `steamInitEx(app_id: int = 0, embed_callbacks: bool = false) -> Dictionary` | SDK owns initialization; status zero is success |
| `run_callbacks()` | Bridge pumps once per SDK frame, before session polling |
| `createLobby(lobby_type, max_members)` / `lobby_created(result, lobby_id)` | Only one native membership request outstanding |
| `joinLobby(lobby_id)` / `lobby_joined(lobby_id, permissions, locked, response)` | Entry result 1 succeeds, 4 means full |
| `join_requested(lobby_id, friend_id)` | Converted to shared `join_requested` |
| `receiveMessagesOnChannel(channel, max_messages) -> Array` | `identity` authenticates sender; `payload` supplies bytes; native messages are released by extension |
| `sendMessageToUser(steam_id, bytes, flags, channel) -> int` | Reliable flag 8, channel 73, result 1 means accepted |
| `network_messages_session_failed(reason, steam_id, state, debug_message)` | Closes link and emits `transport_gap` |
| `getAchievement(api_name) -> {ret, achieved}` | False `ret` is read/definition error, never locked |
| `setAchievement(api_name) -> bool` | Local state only |
| `storeStats() -> bool` / `user_stats_stored(game_id, result)` | One outstanding batch, result 1 acknowledges only its captured keys |

GodotSteam removed `RequestCurrentStats`; this adapter never calls it. Reads use
the modern cached local state API. A failed read is visible and does not create
an empty successful list. There is no second initialization or achievement pump.

Valve's reliable native message limit is 512 KiB. The SDK default is **384 KiB
for the entire serialized UTF-8 envelope**, including headers; this accommodates
the existing session codec's 256 KiB base64 body. Oversized messages fail visibly.
There is no SDK outbound queue or fragmentation; the bounded native provider
queue reports acceptance/rejection directly. Receive work is 64 messages per
frame by default (configurable 1–256). No transparent replay of stale actions.

## Setup and selection

Set `couch_games/backend` to `auto`, `couch`, `steam`, `local`, or `mock`.
The existing force-mock setting and `--couch-mock` take precedence. Auto selects
Couch's detected parent bridge, then the custom `steam` export feature, then
native debug local relay. Otherwise it selects `none`, a failed backend with a
visible error; auto never falls back to the mock, which is explicit only.
Installing GodotSteam alone never selects Steam in the editor. Explicit Steam
failure remains failed Steam.

Disable both GodotSteam settings:

```ini
[steam]
initialization/processes/initialize_on_startup=false
initialization/processes/embed_callbacks=false
```

Set `couch_games/steam/app_id` to your actual application ID (zero allows Steam's
launch environment to supply it), and a stable `couch_games/steam/game_id`.
Set `protocol_version` and `content_version` whenever incompatible wire/game
content changes. Native Steam export presets need custom feature `steam` and
architecture `x86_64`. Use the matching ordinary Godot templates. The editor
plugin excludes `addons/godotsteam`, SDK `steam/`, and `steam_backend.gd` from
Web. Also set your Web preset's `exclude_filter` to
`addons/godotsteam/*,addons/couch-games-sdk/steam/*,addons/couch-games-sdk/backends/steam_backend.gd`
when exporting without the editor plugin; disable Web GDExtension support.
Explicit Steam selection on Web returns an unsupported-selection error without
loading the excluded adapter. Ship no `steam_appid.txt` in a production depot.

`await CouchGames.init()` resolves within `initialization_timeout_ms` (default
10 seconds), including concurrent callers. Read `backend_name`,
`initialization_state`, `initialization_error`, and
`initialization_state_changed(state)`. `supports(capability)` reports current
service availability. Membership is separate from capability. Steam supplies
lobbies, events, invitations, and local achievements, while WebRTC, experience
files, Couch saves, metadata, and shared assets report unavailable. The existing
WebRTC facade remains present and unavailable; its path probe is never installed
for Steam. Unsupported experience metadata is skipped. Responsive Couch/local metadata
still populates `experience_data` before init returns; a stuck read is limited to
a one-second optional grace period within the total init deadline.

### Player-facing initialization errors

A failed initialization sets `initialization_error_code` and logs the raw
provider text as a warning. Show `get_user_error_message()` to players, or map the
code to your own localized text:

| Code | Cause | Retryable |
| --- | --- | --- |
| `steam-not-running` | Steam client not running (`steamInitEx` status 2) | Yes |
| `steam-no-account` | Steam could not identify the app or account | Yes |
| `steam-version-mismatch` | Steam client too old (status 3) | Yes |
| `steam-init-failed` | Other Steam initialization failure | Yes |
| `steam-not-installed`, `steam-incompatible`, `steam-misconfigured` | Missing or wrong GodotSteam, or auto-init settings left on | No |
| `timeout` | Initialization exceeded `initialization_timeout_ms` | No |
| `no-platform` | `auto` found no platform (see selection above) | No |
| `unsupported-platform`, `unsupported-backend` | Backend cannot run here, or unknown name | No |

When `can_retry_init()` is true, `await retry_init()` runs initialization again,
for example after the player starts Steam, without restarting the game. A launch
invitation (`+connect_lobby`) is captured once initialization succeeds, so it
still applies after a retry. `CouchLobbyPanel` shows the message and a Retry
button automatically.

## Achievements

Define `couch_games/achievements/catalog` as a Dictionary:

```gdscript
{"first_puzzle": "ACH_FIRST_PUZZLE", "level_complete": {"steam": "ACH_LEVEL_COMPLETE"}}
```

Empty strings or omitted `steam` entries default to the stable game key. The
catalog restricts facade calls; legacy Couch/mock top-level calls retain their
existing keys and response semantics.

```gdscript
await CouchGames.init()
var result := await CouchGames.achievements.unlock("first_puzzle")
# stored / already_unlocked are confirmed; pending retains a retryable award.
print(result.status, result.provider_acknowledged)
var state := await CouchGames.achievements.get_state("first_puzzle")
var list := await CouchGames.achievements.get_unlocked()
var flush := await CouchGames.achievements.flush()
print(flush.metadata.get("pending_keys", []))
```

`CouchAchievementResult` separates local state from provider acknowledgment.
Signals: `ready_changed`, `unlocked` (first local transition), `stored` (confirmed
keys), `failed`. Unlock and flush waits default to five seconds. Awards earned
together coalesce on the next backend frame. Retries back off from 1 to 60
seconds. A caller timeout does **not** free an outstanding native request;
Steam callbacks have no SDK batch identifier. No callback means pending until
callback, shutdown, or relaunch—never a speculative second store.

Pending journals hold at most 128 awards (64 KiB); full or unwritable journals
reject new awards visibly. They also record first local transitions so relaunch
retries do not emit another unlock signal. Pending journals live at `user://couch_games_steam/<appid>_<userid>.json`, with
atomic writes and account validation. Awards are recorded before setting or
storing. A pending journal survives a locally unlocked bit, restart, transient
failure, and caller timeout; only storage acknowledgment clears it. A changed
or unknown account cannot acknowledge another account's journal. Malformed
journals fail visibly. Journals do not migrate between providers.

Top-level `unlock_achievement` and `get_achievements` remain available. Steam's
legacy unlock succeeds only after acknowledged storage; pending/error detail is
in metadata. Lists keep `payload.achievements`. `persisted` remains save-only.
Mock controls `simulate_achievement_pending`,
`simulate_achievement_store_failure`, and `simulate_achievements_unavailable`
exercise the shared facade without Steam.

## Lobbies, events, sessions, and UI

`await lobby.host({"visibility": "private", "max_players": 2})`,
`await lobby.join(id)`, `lobby.leave()`, and
`await lobby.open_invite_overlay()` use shared response objects; error codes are
in `metadata.error_code`. States are idle/creating/joining/joined/reconnecting/leaving/host-left/failed.
`leaving` is only your own leave, on its way to `idle`. When another member's
original ownership is gone, the lobby passes through `host-left` on its way to
`failed`, and `operation_failed` reports `host-left`; a `CouchConnection` ends
`host-left` from it. Any other loss of a joined lobby (you were removed, slot
metadata never converged, or you hosted and Steam moved ownership away from
you) goes straight to `failed` (`unavailable`, `metadata-timeout`,
`metadata-failed`), which a `CouchConnection` ends `connection-lost`. Leaving
from a listener during either stands: the lobby ends `idle`, with no failure
after it.
One membership operation is allowed. Timeouts default to 10 seconds, with a
3-second metadata wait. Native uncorrelated requests remain reserved after a
caller timeout; creation retains its reservation until both creation and entry
callbacks arrive, in either order. A late successful abandoned membership is
left before reuse.

Compatibility metadata contains game/wire/protocol/content versions, match
state, pinned original authority, session token, and creator-assigned slots.
The authority remains the creator even if Steam changes its owner. Original
host departure ends the lobby (`host-left`), rather than migrating authority.
Slots stay stable while participants are present; departure frees a slot.
Guests revoke departed peers immediately when slot metadata lags membership;
new peers become eligible only after a valid slot map arrives. A metadata wait
that does not converge ends membership with `metadata-timeout`. IDs
are decimal strings outside the bridge, with persona names and `ping = -1`.

`try_send_event` returns provider acceptance, not delivery; `send_event` remains
a void convenience API. Broadcast excludes self. User/role filters intersect.
JSON-compatible data is normalized across providers; incoming identity is never
read from payload. Outsiders, wrong tokens/lobbies/versions, invalid frames,
and oversized data are discarded. Session requests are accepted only for
validated current members. Link failures surface through `event_send_failed`
and/or `transport_gap` even with an unchanged roster.

`CouchSessionTransport.pick(lobby, webrtc)` selects the existing lobby transport
for Steam even if a WebRTC extension is installed. `CouchLobbyTransport` uses
optional send acceptance and provider gaps, retaining its duck-typed fallback.
Call backend arrivals before transport/session timers: SDK backend priority is
-100; game drivers call `transport.poll(now)` then `session.poll(now)`.
Steam provider gaps discard delayed accepted gameplay before requiring a fresh
existing session hello and snapshot. Guests
block gameplay sends until that baseline; host `hello_received` handlers must
send a complete snapshot. There is no second Steam authority or snapshot system.
The host side of this handshake is not Steam-specific: WebRTC and tunnel link
resets use it too (see the README's "Dropped links and restarted players"). A
Steam guest also restarts on its own provider gap (`steam-link-gap`); other
guests wait for the host's request (`link-reset`).

When an already joined guest loses its Steam connection, the backend enters
`reconnecting`, clears its unusable membership, and remembers the original lobby,
authority and session token for at most two minutes. Once Steam is online it
attempts re-entry through the normal native join and compatibility validation;
transient failures retry every two seconds within that window. A changed
authority/token or expired window ends recovery with a visible operation error.
Explicit Leave, a different invitation handled through Leave, shutdown, or an
account/App ID change cancels recovery. No replacement lobby or authority is
created automatically. Steam still controls private-lobby admission; a live
test must establish whether prior invitation permission allows automatic re-entry.

Games retaining a session object must evaluate it after the lobby's `joined`
state notification: roster updates can arrive before join validation completes.
The acceptance fixture does this automatically once its local session has been
started. After a Steam outage the guest cannot send gameplay until it receives
the fresh authoritative baseline. Repeated gaps during the same inactive guest
recovery do not emit repeated session-stop messages.

Instantiate `ui/couch_lobby_panel.tscn`, set title, connect
`start_game_requested`, and set `match_active` from your game. The panel offers
Host/Join/Invite/Leave according to capabilities, shows roster and status, handles
both invitation entry paths, and asks before abandoning an active match. Couch
and local relay retain their existing entry workflows. The panel owns no game
rules. Listen to session state and leave events to dispose game sessions.

The interactive acceptance fixture has **Test match active (confirm invitations
/ leave)** to exercise this guard deliberately. It preserves the test match
through cancellation or loss of lobby membership, and clears it only when the
tester switches it off or confirms abandonment. Deterministic checks use the
actual fixture checkbox and panel to cover invitation cancel/confirm with both
an intact and a lost old lobby, plus Leave cancel/confirm. The two-account live
procedure in `fixtures/steam/README.md` exercises the retained-local-match case.

### Session helper: `CouchLobbySession`

`CouchLobbySession` is the standard driver for host/guest games
([docs/connections.md](connections.md#couchlobbysession-the-standard-driver)).
It picks the transport, owns `CouchSession` and a `CouchConnection`, polls
them, re-evaluates on lobby and roster changes, and applies the baseline
rules: the host answers each guest hello with the whole world, to that guest
alone, and sends it to everyone when its own session starts. On Steam it always uses the lobby wire (Steam's
own networking), even though its default preference is routed. Games that
need finer control keep using `CouchSession` directly.

```gdscript
var net := CouchLobbySession.new()
add_child(net)
net.snapshot_provider = func(): return {"revision": _revision, "board": _board}
net.snapshot_received.connect(_apply_snapshot)
net.intent_received.connect(_on_intent)   # host only: validate, apply, then broadcast
net.start(CouchGames.lobby)               # or net.start() with the CouchGames autoload
```

Host: call `net.send_snapshot(state)` after each accepted change. Guest: call
`net.send_intent(action)`; the host alone decides shared changes. `is_host()`,
`is_active()`, `session` (the underlying `CouchSession`) and `connection` are
available, and the session's signals are forwarded. `stop()` also runs on exit.

### Steam project settings

Configure Steam in Project Settings (or directly in `project.godot`) rather than
on the command line:

| Setting | Use |
| --- | --- |
| `couch_games/backend` | `steam` forces Steam in the editor; leave `auto` for normal editor work |
| `couch_games/steam/app_id` | Your application ID |
| `couch_games/steam/game_id` | Stable identifier that keeps other games' lobbies out |
| `couch_games/steam/protocol_version` / `content_version` | Bump when incompatible |

Native exports select Steam automatically through the `steam` feature, so the
editor setting is only needed for editor testing. Enabling the editor plugin
registers these settings with their defaults and documentation. A project that
does not enable the plugin can still set them in `project.godot`.

## Checks and live acceptance

Run deterministic contracts (no Steam dependency or account):

```sh
python3 tests/steam/run.py --godot /path/to/Godot_v4.7-stable_linux.x86_64
```

A separate minimal fixture can be staged with
`python3 fixtures/steam/prepare.py --godotsteam-zip /path/to/pinned.zip`.
It validates the archive checksum and prints a temporary project path. Launch
with `-- --app-id=<actual-id> --achievement=<published-api-name>`. Two authorized
accounts on separate machines must host/join, exchange reliable events, start
sessions on both sides, verify snapshots and link recovery, and observe confirmed
local storage callbacks. Repeat with exported Linux and Windows builds and a
clean Web build. A development App ID can only prove transport after metadata
filtering; it cannot accept this game's achievements.

Local fake tests cover selection, unavailable dependency, init concurrency and
late completion, lifecycle cancellation/timeout cleanup, targeting, JSON/sender
parity, message rejection, unchanged-roster link failure, real session
handshake/snapshot/recovery, store batching and delayed callbacks, restart,
offline/retry behavior, read failures, and account isolation. Existing shared
netcode and WebRTC fixtures remain independent regression gates. Live acceptance and native Windows execution remain open until real evidence
is recorded.


## Reproducible CI and packaging (no App ID)

The workflow [Steam SDK without App ID](../.github/workflows/steam-sdk.yml)
requires Linux and Windows jobs. Each runs the Steam-free contracts first,
then the shared corpus, transport/session, native WebRTC, and actual loopback
relay gates. Each builds and inspects both native targets and Web; native
exports execute on the matching host. Linux also executes Web in Chromium.
This local evidence was captured before publication of the workflow; remote CI
results must be checked separately. No existing workflows were available for a
Windows CI run during this review.

[`tests/steam/dependency-lock.json`](../tests/steam/dependency-lock.json) pins
ordinary engine/export archives by the official release SHA-512 sums and
WebRTC native 1.2.2 by SHA-256. Steam continues using its own existing lock.
CI also pins Python 3.12.10 and Node 22.16.0 via commit-pinned setup actions.
Playwright 1.59.1 and its browser revision are pinned through the npm lock.
Local runs used Python 3.14 and Node 26.10 with system Chromium. The pinned
CI interpreter/browser combination passed in the October 8 remote run below.
Acquisition rejects checksum mismatches; the runners reject wrong engine
versions, missing success markers, script errors, nonzero exits, timeouts,
missing corpus cases and unimplemented required cases. Failure logs remain CI
artifacts. Required checks never become optional because a dependency is absent.

The authoritative `couch-netcode-fixtures` repository requires authentication.
For credential-free CI, `tests/steam/corpus.zip` is a small immutable **test-only
snapshot** of the commit pinned in `dependency-lock.json`, with both archive
and extracted content checksums. It is not a second editable fixture corpus.
Refresh it only with `snapshot_fixtures.py` against the exact clean checkout and
explicitly updated lock; never alter its cases in the SDK. Packaging stages
runtime directories, so this archive and test scripts do not ship in artifacts.

Commands (Python 3.11+ and Node 22+; paths printed by acquisition):

```sh
python3 tests/steam/acquire.py --cache /tmp/sdk-dependencies
python3 tests/steam/run.py --godot /path/to/pinned/godot --regressions \
  --fixtures /tmp/sdk-dependencies/fixtures --webrtc-zip /path/to/pinned/webrtc.zip \
  --logs /tmp/sdk-logs
python3 fixtures/steam/package/build.py --godot /path/to/pinned/godot \
  --templates /path/to/pinned/templates.tpz --godotsteam-zip /path/to/pinned/steam.zip \
  --output /tmp/sdk-packages
cd fixtures/steam/package
npm ci --ignore-scripts
npx --no-install playwright install chromium
node web.mjs /tmp/sdk-packages
```

`--output` must be a new directory. The runner uses custom template paths,
checksum-validates dependencies, mounts the exported PCK to enumerate resources,
and compares bundled native library bytes with the pinned archive. It builds
native debug/release variants with and without GodotSteam, plus release variants
with the `steam` feature. Web is built both from Steam-free and installed-extension
source projects. The SDK export plugin supplies Web exclusions; the fixture has
no manual exclusion filter masking a plugin failure. Web packages must contain
zero Steam adapter scripts/descriptors/native libraries. Shared native builds
retain optional adapter scripts and have no native Steam dependency.

Source and exported native checks cover auto selection, mock, and visible
explicit Steam failure; installed-extension checks require the actual singleton
to load. Auto debug creates local relay, auto release creates mock, and an auto
`steam`-feature build stays failed Steam without an App ID/account. Fixture startup
settings disable native auto initialization and embedded callbacks, and auto
runs create no SDK Steam bridge. Explicit Steam on Web reaches the shared failure
path with the excluded adapter absent. Browser Couch checks use a **simulated
JavaScript parent API**, not a live Couch deployment. The independent relay test
uses a real loopback socket and verifies JSON/sender/target/no-self-echo behavior.

Fixture tooling registers extension descriptors before starting Godot. During
this review, editor discovery/hot-loading of a new extension could abort on
shutdown (exit -6); those initial runs failed. Loading the same verified extension
at startup avoids that observed failure. This is fixture staging, not a skipped
check or a change to a consuming game's configuration.

Observed final local checks on October 5, 2026:

| Gate | Evidence |
| --- | --- |
| Steam-free deterministic contracts | **138 checks, 0 failures** |
| Shared netcode corpus | **117 passed**, no awaiting-port cases |
| Transport/session corpus | **44 passed** |
| Session players / transport faults | **83 checks / 0 failed assertions** |
| Session transport, signaling reconnect, connection handler, real WebRTC probe | Passed with pinned native extension |
| Real local relay | Passed |
| Linux x86_64 exports | Debug/release, installed/absent extension, and Steam-feature release built, inspected and smoke-run |
| Windows x86_64 exports | Same variants built and inspected; native Windows execution pending |
| Web exports | Steam-free and installed-extension sources built/inspected; **6 actual Chromium runs** passed (mock, explicit Steam failure, simulated Couch for each) |
| Live Steam | Not run; still requires App ID and authorized accounts |

A supplemental Wine attempt produced no SDK smoke result and was stopped; it
provides no Windows execution acceptance.

Package inventories, library checks and execution labels are written to
`evidence.json`, `pack-paths.json`, `web-evidence.json` and per-check logs. These
App-ID-free checks do not prove live Steam lobby, invitation or storage behavior.


Remote CI verification on October 8, 2026:

[Run 37817619299](https://github.com/animo-games/couch-games-sdk-godot/actions/runs/37817619299)
passed on `windows-2022` and `ubuntu-24.04` at SDK revision `333b187`. Both jobs
passed dependency acquisition, Steam-free contracts and existing regressions,
all package builds/inspections, and native host smoke runs. Linux also passed
six actual pinned Chromium runs. This closes the App-ID-free native Windows
execution gap in the October 5 local table; live Steam acceptance remains open.

The preceding rerun reproduced `WinError 2` when launching `smoke.console.exe`.
The fixture extracted regular Windows templates but omitted their console
companions, so Godot exported no wrapper. The fix extracts both pinned companions
and checks every exported wrapper against the verified template bytes on all
hosts. The successful native Windows job exercises that fix directly.
Job/step conclusions, including intentional Linux-only browser steps, are saved
in [the remote verification report](steam-ci-verification.json). The original
[local report](steam-verification.json) remains a historical snapshot.


## Live single-account Linux verification (October 8, 2026)

Using supplied App ID `5310050`, the actual pinned native bridge connected to the
signed-in Steam account. The SDK reached `steam / ready`, Steam reported the
requested app identity and a logged-on account, and private lobby creation/entry
resolved successfully with one local host. Leaving cleared membership, lobby ID
and roster; SDK teardown released the backend and bridge. The probe reported
zero failures. This is a source fixture run on Linux x86_64 with the pinned
Godot/GodotSteam/Steamworks combination, not packaged or two-account acceptance.

Reproduce with the [SDK acceptance fixture](../fixtures/steam/README.md) and its
`probe.gd -- --app-id=5310050` command. The probe neither sends invitations or
peer messages nor awards achievements. Missing App ID and absent-extension
negative runs fail visibly. Staging loads the extension before editor import and
isolates fixture data in its disposable directory. The App ID is supplied at
runtime; SDK defaults and consumer projects are unchanged.

[Single-account live verification record](steam-live-verification.json) preserves
that run and its scope. The subsequent two-account Linux/Windows result is recorded
below. A published achievement API name is still needed for read/store tests;
invitation, peer/session recovery, host departure and packaged live runs remain open.


For interactive two-computer setup, run
`python fixtures/steam/run.py --app-id 5310050 --visibility public` from the SDK
feature branch on each computer. The launcher downloads just the pinned native
engine and extension, stages/imports an isolated fixture, prints its log path and
opens the lobby controls. It needs Python 3.11+ and Steam signed into distinct
accounts with access to the supplied app. On Linux, use `python3` if needed.

The fixture's public two-slot mode is explicit so a pasted ID can be used for
entry. Its default remains private; private entry requires an invitation under
[Steam's visibility rules](https://partner.steamgames.com/doc/api/ISteamMatchmaking#ELobbyType).
The shared SDK panel and production private default are unchanged. Actual Linux
launcher probe and headless UI host-control create/leave checks passed in both
private/public modes; these remain single-account checks. Rendered window startup
was also exercised on Linux. The Windows launcher itself has not been executed
locally; existing Windows CI verifies its shared dependency-acquisition and
native package prerequisites. Neither claim replaces the two-account live matrix.


## Two-account Linux/Windows live verification (October 8, 2026)

At source revision `4e0401d`, the Windows fixture joined the Linux host's public
lobby for app `5310050` with a distinct Steam account. Both sides showed two
participants with stable host/guest slots. Linux directly received the Windows
fixture event; supplied Windows terminal output confirmed the Linux fixture
events arrived. JSON numeric values appeared as floats, and sender identities
matched the peer accounts. These were actual Steam Networking Messages.

After the Windows session control was pressed, Linux received the guest hello
and printed `BASELINE ACCEPTED true`. The Windows operator confirmed a separate
applied `BASELINE` line. The earlier raw `EVENT couch-net` snapshot line alone
was not counted as session application. Detailed evidence and limits are in
[the two-account report](steam-two-account-verification.json); this is source
fixture acceptance with manual Windows evidence, not packaged live acceptance.

The fixture now displays bounded result output in the window as well as the
terminal. It shows send acceptance separately from received events and applied
baselines, session start/stop/rejections, and visible unavailable-state errors.
Its session button is named **Start local session**, since repeated clicks report
state rather than requesting another baseline. The achievement control is disabled
until the launcher receives `--achievement <published-api-name>`. Starting the
launcher does not award an achievement. Feedback startup/unavailable controls and
rendered window startup were checked on Linux; Windows feedback rendering remains
unexecuted. SDK backend/transport/session implementations are unchanged by this
fixture feedback update. Invitation, host-leave, link recovery, achievements and
packaged live gates remain open.
