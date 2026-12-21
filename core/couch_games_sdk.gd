# One SDK autoload with Couch, optional Steam, native local relay, and mock
# providers. Dependency presence does not select a backend. Shared APIs parse
# without Steam installed; only explicit selection loads its runtime adapter.

extends Node

## Play-mode selection made on the parent platform page ("1-device",
## "2-devices"); empty when none has been made (or not on the platform).
signal play_mode_selected(mode: String, code: String)
signal initialization_state_changed(state: String)
signal capabilities_changed
var backend_name := ""
var initialization_state := "initializing"
var initialization_error := ""
## Stable code for a failed initialization, for game UI and localization:
## steam-not-running, steam-no-account, steam-version-mismatch, steam-init-failed,
## steam-not-installed, steam-incompatible, steam-misconfigured, timeout,
## no-platform, unsupported-platform, unsupported-backend or unavailable.
var initialization_error_code := ""
var initialization_timeout_ms := 10000

# Failures the player can fix without restarting the game.
const _RETRYABLE_CODES := ["steam-not-running", "steam-no-account", "steam-version-mismatch", "steam-init-failed"]
const _USER_MESSAGES := {
	"steam-not-running": "Steam isn't running. Start Steam and sign in, then try again.",
	"steam-no-account": "Steam couldn't confirm your account. Make sure you're signed in to Steam and own this game, then try again.",
	"steam-version-mismatch": "Steam needs an update. Restart Steam to update it, then try again.",
	"steam-init-failed": "Couldn't connect to Steam. Make sure Steam is running, then try again.",
	"steam-not-installed": "This copy of the game is missing its Steam support. Reinstall it through Steam.",
	"steam-incompatible": "This copy of the game is missing its Steam support. Reinstall it through Steam.",
	"steam-misconfigured": "This copy of the game is missing its Steam support. Reinstall it through Steam.",
	"timeout": "Couldn't connect in time. Check your connection and restart the game.",
	"no-platform": "Online play isn't available in this build.",
	"unsupported-platform": "Online play isn't available on this platform.",
}
var backend_override: CouchGamesBackend # Test injection before entering the tree.
var achievements: CouchAchievements
const _Achievements := preload("res://addons/couch-games-sdk/achievements/couch_achievements.gd")
var _init_generation := 0
var _init_job: Dictionary = {}

## The platform's fullscreen changed, whoever changed it: the game, the play
## bar or Esc. Not emitted on connect: read is_fullscreen() once, then listen.
signal fullscreen_changed(fullscreen: bool)

## Delivered through lobby.event_received, including in solo games.
const EXPERIENCE_CHANGED_EVENT := "couchgames:experience-changed"

const _FORCE_MOCK_SETTING := "couch_games/mock/force_mock"
const _OVERLAY_ENABLED_SETTING := "couch_games/mock/enable_debug_overlay"
const _LOCAL_ENABLED_SETTING := "couch_games/local/enabled"

const _WebBackend := preload("res://addons/couch-games-sdk/backends/web_backend.gd")
const _MockBackend := preload("res://addons/couch-games-sdk/backends/mock_backend.gd")
const _LocalBackend := preload("res://addons/couch-games-sdk/backends/local_backend.gd")
const _Lobby := preload("res://addons/couch-games-sdk/lobby/couch_lobby.gd")
const _WebRTC := preload("res://addons/couch-games-sdk/webrtc/couch_webrtc.gd")
const _Experience := preload("res://addons/couch-games-sdk/experience/couch_experience.gd")
const _GameFiles := preload("res://addons/couch-games-sdk/game/couch_game_files.gd")
const _Overlay := preload("res://addons/couch-games-sdk/debug/debug_overlay.gd")
const _PathProbe := preload("res://addons/couch-games-sdk/webrtc/path_probe.gd")

var is_available: bool:
	get:
		return _backend != null and _backend.is_available()

## True when running against the local mock instead of the real platform. Use
## this (not is_available, which is true under the mock too) for code that
## must only run on the real platform.
var is_mock: bool:
	get:
		return _backend != null and _backend.is_mock()

var experience_data: Dictionary = {}

## Multiplayer lobby abstraction: players roster + event tunnel.
var lobby: CouchLobby

## WebRTC signaling: handshake relay, peer presence, ICE/TURN configuration.
var webrtc: CouchWebRTC

## The current experience's uploaded files, addressed by basename.
var experience: CouchExperience

## Files that shipped inside this build, addressed by their path relative to it.
var game: CouchGameFiles

## How long load_avatar() waits for an avatar before giving up, in seconds.
const AVATAR_TIMEOUT_S := 10.0
var _avatar_textures: Dictionary = {}  # avatar address -> Texture2D
var _avatar_downloads: Dictionary = {}  # avatar address -> _AvatarDownload in flight
const _PNG_SIGNATURE_HEX := "89504e470d0a1a0a"

## The mock backend, for tests and debug tooling. Null when the real platform
## backend is active.
var mock: CouchGamesMockBackend:
	get:
		return _backend as CouchGamesMockBackend

var _backend: CouchGamesBackend
var _initialized := false
var _initializing := false


# --- Setup ---

func _ready() -> void:
	# The path probe has to go in before anything can create a peer connection.
	# Autoload _ready() runs before the main scene; if a game creates peer
	# connections from an earlier autoload, move CouchGames up that project's
	# autoload list.
	_backend = backend_override if backend_override != null else _create_backend()
	if backend_override != null:
		backend_name = "steam" if backend_override.has_method("achievement_adapter") else "injected"
	if backend_name != "steam":
		_PathProbe.install()
	_backend.name = "Backend"
	add_child(_backend)
	_backend.play_mode_selected.connect(play_mode_selected.emit)
	_backend.capabilities_changed.connect(_on_capabilities_changed)
	achievements = _Achievements.new()
	achievements.name = "Achievements"
	achievements.timeout_ms = int(ProjectSettings.get_setting("couch_games/achievements/timeout_ms", 5000))
	achievements.setup(_backend, ProjectSettings.get_setting("couch_games/achievements/catalog", {}))
	add_child(achievements)
	achievements.ready_changed.connect(func(_value): _on_capabilities_changed())
	_backend.fullscreen_changed.connect(fullscreen_changed.emit)
	lobby = _Lobby.new()
	lobby.name = "Lobby"
	lobby.setup(_backend)
	add_child(lobby)
	webrtc = _WebRTC.new()
	webrtc.name = "WebRTC"
	webrtc.setup(_backend)
	add_child(webrtc)
	experience = _Experience.new()
	experience.name = "Experience"
	experience.setup(_backend)
	add_child(experience)
	game = _GameFiles.new()
	game.name = "GameFiles"
	game.setup(_backend)
	add_child(game)
	if _backend.is_mock():
		print("CouchGames SDK: using %s backend (mock persistence at %s)" % [backend_name, _MockBackend.SAVE_DIR])
		if _overlay_enabled():
			add_child(_Overlay.create(_backend as CouchGamesMockBackend))


func init() -> void:
	if _initialized:
		return
	if _initializing:
		while _initializing:
			await get_tree().process_frame
		return
	_initializing = true
	_init_generation += 1
	_init_job = {"done": false, "generation": _init_generation}
	var job := _init_job
	initialization_error = ""
	initialization_error_code = ""
	_set_initialization_state("initializing")
	_initialize_backend(job)
	var deadline := Time.get_ticks_msec() + maxi(1, int(ProjectSettings.get_setting("couch_games/initialization_timeout_ms", initialization_timeout_ms)))
	while not job.done and Time.get_ticks_msec() < deadline:
		await get_tree().process_frame
	if not job.done:
		_init_generation += 1
		initialization_error = "Backend initialization timed out"
		initialization_error_code = "timeout"
		_backend.shutdown()
		_set_initialization_state("failed")
	elif not _backend.initialization_error.is_empty() or not _backend.is_available():
		initialization_error = _backend.initialization_error if not _backend.initialization_error.is_empty() else "Backend unavailable"
		initialization_error_code = _backend.initialization_error_code if not _backend.initialization_error_code.is_empty() else "unavailable"
		_set_initialization_state("failed")
	else:
		achievements.setup(_backend, ProjectSettings.get_setting("couch_games/achievements/catalog", {}))
		lobby.refresh_players()
		_set_initialization_state("ready")
		_on_capabilities_changed()
		# Preserve populated get_url()/experience_data for responsive Couch/local
		# providers. Unsupported or stuck metadata cannot fail initialization or
		# hold it past either the optional grace period or the overall deadline.
		if _backend.supports("experience_files"):
			var metadata_job := {"done": false}
			_load_experience_data(_init_generation, metadata_job)
			var metadata_deadline := mini(deadline, Time.get_ticks_msec() + maxi(0, int(ProjectSettings.get_setting("couch_games/experience_metadata_timeout_ms", 1000))))
			while not metadata_job.done and Time.get_ticks_msec() < metadata_deadline:
				await get_tree().process_frame
	if initialization_state == "failed":
		# Players see get_user_error_message(); keep the raw provider text in the log.
		push_warning("CouchGames SDK: %s initialization failed (%s): %s" % [backend_name, initialization_error_code, initialization_error])
	_initializing = false
	_initialized = true

## True when initialization failed for a reason the player can fix while the
## game runs, such as starting Steam.
func can_retry_init() -> bool:
	return initialization_state == "failed" and initialization_error_code in _RETRYABLE_CODES


## Runs initialization again after a retryable failure. Resolves like init().
func retry_init() -> void:
	# The failed state is announced before the attempt finishes; let it finish.
	while _initializing:
		await get_tree().process_frame
	if not can_retry_init():
		return
	_initialized = false
	await init()


## Player-facing text for the current failure; empty when not failed. Games that
## localize should map initialization_error_code instead.
func get_user_error_message() -> String:
	if initialization_state != "failed":
		return ""
	return _USER_MESSAGES.get(initialization_error_code, "Online play is unavailable right now.")


func _initialize_backend(job: Dictionary) -> void:
	await _backend.initialize()
	if job.generation != _init_generation:
		_backend.shutdown()
		return
	job.done = true

func _load_experience_data(generation: int, job: Dictionary) -> void:
	var response := await get_experience_data()
	if generation == _init_generation and response.success and response.payload is Dictionary:
		experience_data = response.payload
	job.done = true

func supports(capability: String) -> bool:
	return initialization_state in ["ready", "degraded"] and _backend != null and _backend.supports(capability)

func _set_initialization_state(value: String) -> void:
	if initialization_state == value: return
	initialization_state = value
	initialization_state_changed.emit(value)

func _on_capabilities_changed() -> void:
	capabilities_changed.emit()
	if initialization_state in ["ready", "degraded"]:
		if not _backend.supports("lobby_events") or not _backend.supports("achievements"):
			_set_initialization_state("degraded")
		else:
			_set_initialization_state("ready")

## Pure selection policy: extension presence is deliberately not an input.
## The mock is used only when explicitly requested; auto never falls back to it,
## so an undetected platform fails visibly instead of faking success.
static func select_backend(requested: String, force_mock: bool, couch_detected: bool, web: bool, steam_feature: bool, debug: bool, local_enabled: bool) -> String:
	if force_mock: return "mock"
	if requested != "auto": return requested
	if couch_detected: return "couch"
	if steam_feature: return "steam"
	if not web and debug and local_enabled: return "local"
	return "none"

## Developer-facing console logging for the WebRTC layer (connection
## lifecycle lines, NETPATH state transitions). Off by default so a release
## build never writes to a player's console; games turn it on from their own
## diagnostics flag. Recording/diagnostic APIs are unaffected.
func set_verbose_logging(enabled: bool) -> void:
	WebRTCMultiplayerConnection.verbose_logging = enabled
	_PathProbe.set_console_logging(enabled)


func _create_backend() -> CouchGamesBackend:
	backend_name = select_backend(str(ProjectSettings.get_setting("couch_games/backend", "auto")), ProjectSettings.get_setting(_FORCE_MOCK_SETTING, false) or OS.get_cmdline_user_args().has("--couch-mock"), _WebBackend.detect(), OS.has_feature("web"), OS.has_feature("steam"), OS.is_debug_build(), ProjectSettings.get_setting(_LOCAL_ENABLED_SETTING, true))
	match backend_name:
		"couch": return _WebBackend.new()
		"local":
			if not OS.has_feature("web") and OS.is_debug_build(): return _LocalBackend.new()
		"mock": return _MockBackend.new()
		"steam":
			if not OS.has_feature("web"):
				return load("res://addons/couch-games-sdk/backends/steam_backend.gd").new()
	var unavailable := CouchGamesBackend.new()
	if backend_name == "none":
		unavailable.initialization_error = "No platform detected: run inside Couch, export with the steam feature, or set couch_games/backend (mock is explicit only)"
		unavailable.initialization_error_code = "no-platform"
	else:
		unavailable.initialization_error = "Unsupported backend/platform selection: " + backend_name
		# Known backends fail here only on a platform that cannot host them (e.g. Steam on Web).
		unavailable.initialization_error_code = "unsupported-platform" if backend_name in ["steam", "local"] else "unsupported-backend"
	return unavailable

func _exit_tree() -> void:
	_init_generation += 1
	if _backend != null:
		_backend.shutdown()


func _overlay_enabled() -> bool:
	if DisplayServer.get_name() == "headless":
		return false
	return ProjectSettings.get_setting(_OVERLAY_ENABLED_SETTING, true)


# --- Public API ---

## Writes the player's save.
##
## Branch on `response.persisted`, NOT `response.success`. The platform reports
## a refused write as success: true, persisted: false, conflict: true — so a
## game that trusts `success` believes a save landed when it did not.
##
## `expected_revision` (an int from load_save_result()) asserts the revision
## this write replaces, and is the reliable way to overwrite deliberately.
##
## `on_conflict` is left to the game: "" uses the platform default ("no-op"),
## "error" turns a refusal into success: false. Only pass "error" if your retry
## loop is BOUNDED — an uncapped one would spin for the whole session. The SDK
## never sets it for you, precisely because it cannot know that about your game.
func save_game(
	save_data: Dictionary,
	progress: float = 0.0,
	expected_revision: Variant = null,
	on_conflict: String = "",
) -> CouchGamesSDKResponse:
	if expected_revision != null \
			and not (expected_revision is int or expected_revision is float):
		# The platform compares this with a strict ===, so a stringified
		# revision silently refuses every write. Warn rather than coerce: the
		# refusal is the platform's real answer, and hiding it here would make
		# the editor disagree with production.
		push_warning(
			"CouchGames: expected_revision must be the number from "
			+ "load_save_result().revision. The platform will refuse this write."
		)
	return CouchGamesSDKResponse.from_dict(
		await _backend.save_game(save_data, progress, expected_revision, on_conflict)
	)


## The synchronous save the platform handed this session at startup.
##
## An empty payload is AMBIGUOUS: this player has no save, the session had not
## finished starting, or they joined someone else's session and their save was
## withheld. Do not read it as "new player" — starting fresh and saving on that
## basis is what destroys real progress.
##
## Use it only to re-read state you have already established. To decide whether
## a player is new, use load_save_result().
func load_latest_save() -> CouchGamesSDKResponse:
	return CouchGamesSDKResponse.from_dict(await _backend.load_latest_save())


## The awaitable, honest counterpart to load_latest_save(): says WHY there is no
## save, and serves a joined guest their own save as a merge base.
##
## Only `is_safe_to_start_fresh()` (status "not_found") means "new player".
## "unavailable" means a save may well exist and could not be read — start the
## player somewhere sensible, but keep writes disabled.
func load_save_result() -> CouchGamesSaveLoadResult:
	return CouchGamesSaveLoadResult.from_dict(await _backend.load_save_result())


## Sends saves already made without waiting for the platform's next batch (at
## most one every 5 seconds). Await it before a moment that matters, such as the
## end of a level. It can't send state you never passed to save_game().
## Branch on `persisted`; `flushed` is how many saves it sent.
func flush_saves() -> CouchGamesSDKResponse:
	return CouchGamesSDKResponse.from_dict(await _backend.flush_saves())


func gameplay_start() -> void:
	await _backend.gameplay_start()


func gameplay_end() -> void:
	await _backend.gameplay_end()


## The answer's streak counts this completion. Ignoring the result is fine.
func gameplay_completed() -> CouchGamesSDKResponse:
	return CouchGamesSDKResponse.from_dict(await _backend.gameplay_completed())


## For games with a campaign and challenges: call once, when the player finishes
## the campaign (its last level or its ending), not per level. Recorded once per
## player; a repeat succeeds with `already_completed` true. Only a campaign
## session can record it ("Not a campaign session" otherwise).
func complete_campaign() -> CouchGamesSDKResponse:
	return CouchGamesSDKResponse.from_dict(await _backend.complete_campaign())


func get_experience_date() -> Variant:
	return _backend.get_experience_date()


func get_experience_data() -> CouchGamesSDKResponse:
	return CouchGamesSDKResponse.from_dict(await _backend.get_experience_data())


## Openable challenges, oldest first. Call when opening the archive, not per frame.
## Rows are in response.payload_array; response.payload stays a Dictionary.
## The player's streak is in response.streak.
func list_experiences() -> CouchGamesSDKResponse:
	return CouchGamesSDKResponse.from_dict(await _backend.list_experiences())


## Switches to an id from list_experiences(). In a lobby, every member switches.
## After calling, do nothing with the SDK until EXPERIENCE_CHANGED_EVENT arrives
## or the answer has success: false. Other requests are refused meanwhile with
## "Experience switch in progress". The event precedes a successful answer.
func open_experience(experience_id: String) -> CouchGamesSDKResponse:
	return CouchGamesSDKResponse.from_dict(await _backend.open_experience(experience_id))


func get_game_metadata() -> CouchGamesSDKResponse:
	return CouchGamesSDKResponse.from_dict(await _backend.get_game_metadata())


func set_game_metadata(category: String, key: String, value: Variant) -> CouchGamesSDKResponse:
	return CouchGamesSDKResponse.from_dict(await _backend.set_game_metadata(category, key, value))


## Removes one key. A category left with no keys disappears. `payload` is the
## metadata after the delete.
func delete_game_metadata(category: String, key: String) -> CouchGamesSDKResponse:
	return CouchGamesSDKResponse.from_dict(await _backend.delete_game_metadata(category, key))


## Deletes all of the player's metadata for this game.
func clear_game_metadata() -> CouchGamesSDKResponse:
	return CouchGamesSDKResponse.from_dict(await _backend.clear_game_metadata())


## Reads the player's developer-wide shared metadata across all of this
## developer's games. Fails on platform builds without shared metadata
## support; for a game without a developer it succeeds with an empty `payload`.
func get_shared_metadata() -> CouchGamesSDKResponse:
	return CouchGamesSDKResponse.from_dict(await _backend.get_shared_metadata())


## Writes one key to the player's developer-wide shared metadata. Last write
## wins; use category namespaces (such as `tapestry`/`tutorial`) to avoid
## collisions across games. Fails for games without a developer.
func set_shared_metadata(category: String, key: String, value: Variant) -> CouchGamesSDKResponse:
	return CouchGamesSDKResponse.from_dict(await _backend.set_shared_metadata(category, key, value))


## Removes one key from the player's developer-wide shared metadata. A category
## left with no keys disappears. There is intentionally no clear-all helper.
## Fails for games without a developer.
func delete_shared_metadata(category: String, key: String) -> CouchGamesSDKResponse:
	return CouchGamesSDKResponse.from_dict(await _backend.delete_shared_metadata(category, key))


## Queues an optional gameplay event for your own analysis. Never fails; the
## platform sends the queue every 5 seconds or at 25 events. `properties` is a
## flat Dictionary of Strings, numbers, bools and nulls (at most 32 keys).
## Telemetry doesn't replace gameplay_start() / gameplay_end() /
## gameplay_completed() and doesn't save anything.
func track(event_name: String, properties: Dictionary = {}) -> void:
	_backend.track(event_name, properties)


## Sends queued events now instead of at the next automatic send. Reports
## nothing back: resolving doesn't mean the events were stored.
func flush_telemetry() -> void:
	await _backend.flush_telemetry()


func unlock_achievement(key: String) -> CouchGamesSDKResponse:
	# Couch's existing response semantics are deliberately preserved. Steam's
	# adapter maps pending to success=false and never changes save-only persisted.
	return CouchGamesSDKResponse.from_dict(await _backend.unlock_achievement(key))


func get_achievements() -> CouchGamesSDKResponse:
	return CouchGamesSDKResponse.from_dict(await _backend.get_achievements())


func get_session_stats() -> CouchGamesSDKResponse:
	return CouchGamesSDKResponse.from_dict(await _backend.get_session_stats())


## Asks for the platform's fullscreen: the play bar's own view, the game with
## the bar under it, never the engine's window mode. Call it from the player's
## input (a button's pressed signal, _input): the browser allows fullscreen only
## for a few seconds after a tap, click or key press, so not from a timer or a
## network reply. Show your own fullscreen button only when
## can_toggle_fullscreen() is true.
## `success` means the game is now in the state it asked for; `fullscreen` is
## the state after the call.
func request_fullscreen() -> CouchGamesSDKResponse:
	return CouchGamesSDKResponse.from_dict(await _backend.request_fullscreen())


func exit_fullscreen() -> CouchGamesSDKResponse:
	return CouchGamesSDKResponse.from_dict(await _backend.exit_fullscreen())


## Pick your fullscreen button's icon from this, then follow fullscreen_changed.
func is_fullscreen() -> bool:
	return _backend != null and _backend.is_fullscreen()


## False on a phone, which always plays fullscreen, and wherever the platform
## has no fullscreen view. Holds for the whole run.
func can_toggle_fullscreen() -> bool:
	return _backend != null and _backend.can_toggle_fullscreen()


## Submits the player's score to a board declared on the game's Leaderboards
## tab, by its key. `score` is a whole number, 0 or more; a time is in
## milliseconds. Needs a live session. The score goes to the line of the group
## that played the game together; a game played alone is a line of one. Read
## `entry`, `improved` and `ranked`; `entry` is null whenever nothing was
## stored, as when a `first` board didn't count this game. A preview or
## unreleased run answers success: true, "Preview scores aren't saved", with
## ranked false.
func submit_score(board: String, score: int) -> CouchGamesSDKResponse:
	return CouchGamesSDKResponse.from_dict(await _backend.submit_score(board, score))


## Reads a board: its top lines, then the lines around this player's best, each
## with the `members` who played. `options` takes "top" (0 to 50, default 10),
## "around" (0 to 25 each side, default 0) and "standings" ("current", the
## default, or "previous": the day, week or month before). Read `board`,
## `entries`, `player` and `total`.
func get_leaderboard(board: String, options: Dictionary = {}) -> CouchGamesSDKResponse:
	return CouchGamesSDKResponse.from_dict(await _backend.get_leaderboard(board, options))


## Opens the site's sign-up dialog over the game. `success` means the dialog is
## open; "Already signed in" otherwise, or "Sign-in is not available here".
## Signing in ends the game and reloads the page, so call it when a run is over.
func request_sign_in() -> CouchGamesSDKResponse:
	return CouchGamesSDKResponse.from_dict(await _backend.request_sign_in())


## The player at this device: read `name` (what they play under),
## `avatar_url` and `profile_username` (their public profile is
## https://couchgames.com/u/<profile_username>). All three are null for a
## player without an account, and on a failure. It has no id: find the
## player's own roster entry with lobby.get_me(). Works alone, in a room and
## with no room, and during an experience switch.
func get_player() -> CouchGamesSDKResponse:
	return CouchGamesSDKResponse.from_dict(await _backend.get_player())


## Downloads an avatar address (a roster entry's, a leaderboard member's or
## get_player()'s avatar_url) and answers it as a texture, or null when the
## address is empty or not http(s), or the download or decode fails: draw the
## player's initial then. Textures are kept by address, so asking again is
## free, and calls for an address already downloading share its answer. It
## keeps going while the game is paused.
func load_avatar(url: Variant) -> Texture2D:
	if not (url is String) or not ((url as String).begins_with("https://") or (url as String).begins_with("http://")):
		return null
	if _avatar_textures.has(url):
		return _avatar_textures[url]
	if _avatar_downloads.has(url):
		return await (_avatar_downloads[url] as _AvatarDownload).finished
	var download := _AvatarDownload.new()
	_avatar_downloads[url] = download
	var texture := await _download_avatar(url)
	_avatar_downloads.erase(url)
	if texture != null:
		_avatar_textures[url] = texture
	download.finished.emit(texture)
	return texture


func _download_avatar(url: String) -> Texture2D:
	var http := HTTPRequest.new()
	http.timeout = AVATAR_TIMEOUT_S
	# An avatar is a 128 px PNG; this bounds memory if an address points elsewhere.
	http.body_size_limit = 1024 * 1024
	# A pause menu's leaderboard still fills.
	http.process_mode = Node.PROCESS_MODE_ALWAYS
	add_child(http)
	if http.request(url) != OK:
		http.queue_free()
		return null
	var outcome: Array = await http.request_completed
	http.queue_free()
	var result: int = outcome[0]
	var code: int = outcome[1]
	var body: PackedByteArray = outcome[3]
	if result != HTTPRequest.RESULT_SUCCESS or code < 200 or code >= 300:
		return null
	# Checked first: the decoder logs engine errors on anything but a PNG.
	if body.slice(0, 8).hex_encode() != _PNG_SIGNATURE_HEX:
		return null
	var image := Image.new()
	if image.load_png_from_buffer(body) != OK:
		return null
	return ImageTexture.create_from_image(image)


class _AvatarDownload:
	signal finished(texture: Texture2D)


func get_url(_experience_id: String = "") -> String:
	return str(experience_data.get("experienceUrl", ""))


func get_play_mode() -> String:
	return _backend.multiplayer_get_play_mode() if _backend != null else ""


func get_share_code() -> String:
	return _backend.multiplayer_get_share_code() if _backend != null else ""


func is_joining() -> bool:
	return _backend != null and _backend.multiplayer_is_joining()
