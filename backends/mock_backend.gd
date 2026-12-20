# Mock backend: a local stand-in for the CouchGames platform, so games stay
# testable in the editor (and in any non-platform build) without changes.
#
# - Classic verbs persist to user://couch_games_mock/*.json.
# - The lobby starts with the local player as host; fake guests come from
#   add_guest() or the debug overlay.
# - Tunnel routing mirrors the real server (signaling-object): an event is
#   NEVER delivered back to its sender, and a target's userId/role conditions
#   AND together.
# - Every payload crosses a JSON round-trip so type fidelity matches the web
#   bridge (ints become floats, callers get copies).
class_name CouchGamesMockBackend
extends CouchGamesBackend

const SAVE_DIR := "user://couch_games_mock/"
const LOCAL_USER_ID := "mock-local-host"

const _LATENCY_SETTING := "couch_games/mock/latency_ms"
const _USERNAME_SETTING := "couch_games/mock/local_username"
const _AVATAR_SETTING := "couch_games/mock/local_avatar_url"
const _EXPERIENCE_NAME_SETTING := "couch_games/mock/experience_name"
const _EXPERIENCE_URL_SETTING := "couch_games/mock/experience_url"
const _EXPERIENCE_FILES_DIR_SETTING := "couch_games/mock/experience_files_dir"
const _BUILD_FILES_DIR_SETTING := "couch_games/mock/build_files_dir"
const _SHARED_FILES_DIR_SETTING := "couch_games/mock/shared_files_dir"

## Where the mock backend reads experience files from, so packs can be built and
## played without uploading them.
const DEFAULT_EXPERIENCE_FILES_DIR := "res://experience_files"

## Where the mock backend reads build files from. res://build/web is the
## directory tools/build_and_upload zips and uploads, so the file the game
## loads in the editor is the same file that ships.
const DEFAULT_BUILD_FILES_DIR := "res://build/web"

## Shared assets are ordinary files locally.  The production platform resolves
## a logical name through a launch manifest to an immutable hashed object; the
## mock deliberately does not make a developer maintain that manifest just to
## iterate in the editor.
const DEFAULT_SHARED_FILES_DIR := "res://shared_files"

## Every tunnel delivery attempt (both directions), for the debug overlay log.
## entry = {direction: "in"|"out", event, data, sender_user_id, target,
##          delivered_to: Array[String], time}
signal mock_event_logged(entry: Dictionary)

## Artificial delay applied to every awaited verb, to shake out timing
## assumptions. 0 still suspends one frame for web await-parity.
var latency_ms: int = 0

## Configurable archive rows in platform shape, oldest first. An empty array
## simulates an empty archive. Configure before opening the archive screen.
## A row without "players" is answered with one built from the roster: the
## local player reads the row's state, every other member "none".
var experiences: Array[Dictionary] = [{
	"id": "mock-experience",
	"experienceIndex": 0,
	"number": 1,
	"title": null,
	"activatedAt": "2026-01-01T00:00:00Z",
	"live": false,
	"state": "none",
}, {
	"id": "mock-experience-2",
	"experienceIndex": 1,
	"number": 2,
	"title": "Mock challenge 2",
	"activatedAt": "2026-01-02T00:00:00Z",
	"live": true,
	"state": "none",
}]

## The streak list_experiences() and gameplay_completed() report. The mock does
## not count completions; set it to rehearse a streak display.
var streak: int = 0

var _current_experience_id := "mock-experience"
var _opening_experience := false

## The local player's identity. The local-relay backend overrides these on
## guest instances; all routing below goes through them, never the const.
var local_user_id: String = LOCAL_USER_ID
var local_role: String = "host"

var _players: Array = []  # raw dicts, platform key style
var _next_guest_index: int = 1
var _gameplay_started_at_ms: int = -1
var _save: Dictionary = {}
## The stored revision this simulated session has seen. Set to the stored
## revision at startup, the way the platform hands a session its save, so the
## editor's normal save-without-loading flow keeps working unchanged.
var _session_known_revision: int = 0
## A save.json that exists but does not parse. The platform reports that as
## "unavailable" (a save exists and cannot be read); without this the mock would
## fall through to "not_found" and tell a game it is safe to start fresh.
var _save_corrupt := false

# The knobs below, plus simulate_unread_save(), let a game rehearse in the
# editor the save paths it could otherwise only reach on the live platform.

## Makes load_save_result() report "unavailable" — a save may exist and could
## not be read, so the game must not treat the player as new.
var simulate_load_unavailable := false
## Makes load_save_result() report hostAuthoritative — this player joined
## someone else's session, so the payload is their own save and the host owns
## the shared board.
var simulate_host_authoritative := false
var _session_stats: Dictionary = {"cumulativeGameplayTimeMs": 0.0, "gameplayCompleted": false}
var _metadata: Dictionary = {}
var _shared_metadata: Dictionary = {}
var simulate_achievements_unavailable := false
var simulate_achievement_pending := false
var simulate_achievement_store_failure := false
var _achievements: Dictionary = {}  # key -> {"unlockedAt": iso}
var _campaign_completed := false
## The platform's fullscreen, as the play bar or Esc would leave it. The calls
## flip it; set it yourself to rehearse the player changing it, which emits
## fullscreen_changed as the platform's onFullscreenChange would.
var fullscreen := false:
	set(value):
		if value == fullscreen:
			return
		fullscreen = value
		fullscreen_changed.emit(value)
## False rehearses a phone, which always plays fullscreen: the calls change
## nothing and can_toggle_fullscreen() is false.
var fullscreen_toggleable := true
## The platform's mute setting. Setting it emits settings_changed, as the
## platform's own control would.
var mute_audio := false:
	set(value):
		if value == mute_audio:
			return
		mute_audio = value
		settings_changed.emit(get_settings())
## Boards the mock answers from, kept in memory only, by key, as the
## Leaderboards tab declares them: {"name", "number", "wins", "repeat",
## "standings", "lowest", "highest", "scores"}. Only "name" is needed; the rest
## take the platform's defaults (points, higher, best, all-time, no range).
## "scores" seeds other groups' lines as [{"members", "score"}], "members" an
## Array of names, null for a guest; {"name", "score"} is a line of one. A key
## that isn't here answers as an undeclared board does on the platform.
var leaderboards: Dictionary = {}
## False rehearses an anonymous player: a line of theirs alone is kept but not
## ranked, and request_sign_in() succeeds. The mock never signs anyone in.
var signed_in := true:
	set(value):
		signed_in = value
		_refresh_local_avatar()
## The local player's avatar address, as the platform hands games one, or ""
## for none. The roster, leaderboard lines and get_player() carry it while
## `signed_in` is true. Set it, or `couch_games/mock/local_avatar_url`, to an
## image address to see how the game draws avatars.
var local_avatar_url: String = str(ProjectSettings.get_setting(_AVATAR_SETTING, "")):
	set(value):
		local_avatar_url = value
		_refresh_local_avatar()
var _leaderboard_lines: Dictionary = {}  # "board|standings" -> [{"ids", "members", "score", "set_at"}]
var _leaderboard_played: Dictionary = {}  # "board|standings" -> {user id: true}, on a first board
var _leaderboard_clock := 0  # orders when kept lines set their scores
## Every track() call since the run started, oldest first, as
## {"name": String, "properties": Dictionary}: what the platform would have
## queued. The mock sends nothing anywhere.
var tracked_events: Array = []


func is_available() -> bool:
	return true


func is_mock() -> bool:
	return true


func initialize() -> void:
	latency_ms = int(ProjectSettings.get_setting(_LATENCY_SETTING, 0))
	_load_persisted()
	_seed_local_player()
	# Deferred so a subscriber connected right after CouchGames.init() still
	# receives it, mirroring the platform's fire-on-registration semantics.
	if not multiplayer_get_play_mode().is_empty():
		_emit_play_mode_selected.call_deferred()


## Resets the roster to just the local player. Reused by the local-relay
## backend when its role/identity changes.
func _seed_local_player() -> void:
	var username := str(ProjectSettings.get_setting(_USERNAME_SETTING, "Player 1"))
	_players = [{
		"userId": local_user_id,
		"username": username,
		"role": local_role,
		"status": "lobby",
		"experienceId": null,
		"controllerSlot": 0 if local_role == "host" else null,
		"ping": 12,
		"avatarUrl": _local_avatar(),
	}]
	_emit_players()


## Human-readable transport state, shown in the debug overlay.
func get_network_status() -> String:
	return "offline mock"


# --- Mock-control API (used by tests and the debug overlay) ---

## Adds a fake guest and returns its generated user id ("mock-guest-<n>").
func add_guest(username: String = "") -> String:
	var user_id := "mock-guest-%d" % _next_guest_index
	if username.is_empty():
		username = "Guest %d" % _next_guest_index
	_next_guest_index += 1
	_players.append({
		"userId": user_id,
		"username": username,
		"role": "guest",
		"status": "lobby",
		"experienceId": null,
		"controllerSlot": _lowest_free_slot(),
		"ping": 38,
		"avatarUrl": null,
	})
	_emit_players()
	return user_id


## Gives a roster player an avatar address, "" for none. The local player's
## is `local_avatar_url`.
func set_guest_avatar(user_id: String, avatar_url: String) -> void:
	for p in _players:
		if str(p.get("userId", "")) == user_id and user_id != local_user_id:
			p["avatarUrl"] = avatar_url if not avatar_url.is_empty() else null
			_emit_players()
			return


func remove_player(user_id: String) -> void:
	if user_id == local_user_id:
		push_warning("CouchGames mock: the local player can't be removed")
		return
	for i in _players.size():
		if _players[i].get("userId") == user_id:
			_players.remove_at(i)
			_emit_players()
			return


func set_player_status(user_id: String, status: String) -> void:
	for player in _players:
		if player.get("userId") == user_id:
			player["status"] = status
			_emit_players()
			return


func get_mock_players() -> Array:
	return _players.duplicate(true)


## Delivers an event as if `sender_user_id` (a fake player) sent it over the
## tunnel, with server-faithful routing. If the local player is a recipient,
## lobby_event_received is emitted (after the latency tick).
func simulate_event(event: String, data: Variant, sender_user_id: String, target: Dictionary = {}) -> void:
	var payload: Variant = _round_trip(data)
	var delivered: Array = []
	var to_local := false
	for player in _players:
		var uid := str(player.get("userId", ""))
		if uid == sender_user_id:
			continue  # the server never echoes to the sender
		if not _target_matches(player, target):
			continue
		delivered.append(uid)
		if uid == local_user_id:
			to_local = true
	_log_event("in" if to_local else "out", event, payload, sender_user_id, target, delivered)
	if to_local:
		_deliver_local(event, payload, sender_user_id)


## Deletes all persisted mock data (saves, stats, metadata, achievements).
func reset_persistence() -> void:
	_save = {}
	_session_known_revision = 0
	_save_corrupt = false
	_session_stats = {"cumulativeGameplayTimeMs": 0.0, "gameplayCompleted": false}
	_metadata = {}
	_shared_metadata = {}
	_achievements = {}
	_campaign_completed = false
	tracked_events = []
	_gameplay_started_at_ms = -1
	var dir := DirAccess.open(SAVE_DIR)
	if dir:
		for file_name in dir.get_files():
			dir.remove(file_name)


## Pretend this session never read the stored save, so the next whole-document
## save_game() is refused the way the platform refuses a joined guest's blind
## write. No-op when nothing is stored — the platform always admits a new
## player's first save, and so does the mock.
##
## Recovery works as documented: call load_save_result(), merge into what it
## returns, and the next write is admitted again.
func simulate_unread_save() -> void:
	_session_known_revision = -1


# --- Classic SDK verbs ---

func save_game(
	save_data: Dictionary,
	progress: float,
	expected_revision: Variant = null,
	on_conflict: String = "",
) -> Dictionary:
	await _tick()
	var stored_revision := _stored_revision()
	if not _admits_save_write(stored_revision, expected_revision):
		# The platform's shape for a refusal, both modes. Only `success` differs
		# between them; `persisted` is accurate in both, which is why it is the
		# field a game should branch on.
		return {
			"success": on_conflict != "error",
			"error": "Save skipped: this session has not loaded the stored save it would replace",
			"persisted": false,
			"conflict": true,
			# A refusal implies something is stored: _admits_save_write always
			# admits at revision 0.
			"currentRevision": stored_revision,
		}
	var next_revision := stored_revision + 1
	_save = {
		"saveData": _round_trip(save_data),
		"progress": progress,
		"savedAt": Time.get_datetime_string_from_system(true),
		"revision": next_revision,
	}
	# A session that just wrote knows what is stored: itself. Without this a new
	# player's SECOND save would be refused as a blind overwrite of their own.
	_session_known_revision = next_revision
	_save_corrupt = false
	_write_json("save.json", _save)
	return {"success": true, "persisted": true, "currentRevision": next_revision}


func load_latest_save() -> Dictionary:
	await _tick()
	# Deliberately does NOT mark the save as read. That matches the platform's
	# SERVER guard, which this cache read never syncs. The platform's CLIENT
	# guard is laxer — a non-empty cache read clears its staleness flag — so the
	# mock refuses a few writes the platform would admit. Erring strict is the
	# right direction for a simulation whose job is to surface refusals.
	if _save.is_empty():
		return {"success": true, "payload": {}}
	return {"success": true, "payload": _round_trip(_save.get("saveData", {}))}


func load_save_result() -> Dictionary:
	await _tick()
	if simulate_load_unavailable or _save_corrupt:
		# Note the deliberate asymmetry with the platform: an unavailable read
		# does NOT mark the save as read, so a save that follows one is still
		# refused. That is what makes "unavailable means keep writes off"
		# testable in the editor.
		return {
			"status": CouchGamesSaveLoadResult.STATUS_UNAVAILABLE,
			"message": "Simulated: save could not be loaded" if simulate_load_unavailable \
				else "Corrupted save data",
			"hostAuthoritative": simulate_host_authoritative,
		}
	# Both authoritative answers sync the session, exactly as the platform does:
	# the game has now seen what is stored, or confirmed nothing is, so its next
	# write is intentional rather than blind. This is what makes the documented
	# recovery — load, merge, write — work against the mock.
	_session_known_revision = _stored_revision()
	if _save.is_empty():
		return {
			"status": CouchGamesSaveLoadResult.STATUS_NOT_FOUND,
			"message": "No save found",
			"payload": null,
			"metadata": _round_trip(_metadata),
			"hostAuthoritative": simulate_host_authoritative,
		}
	return {
		"status": CouchGamesSaveLoadResult.STATUS_FOUND,
		"message": "",
		"payload": _round_trip(_save.get("saveData", {})),
		"metadata": _round_trip(_metadata),
		"revision": _stored_revision(),
		"hostAuthoritative": simulate_host_authoritative,
	}


## The stored save's revision, or 0 when nothing is stored. Saves written by an
## older build of this mock have no revision and count as 1.
func _stored_revision() -> int:
	if _save.is_empty():
		return 0
	return int(_save.get("revision", 1))


## Mirrors the platform's no-clobber guard: a write lands unless it would
## replace a stored save this session has never seen.
func _admits_save_write(stored_revision: int, expected_revision: Variant) -> bool:
	if stored_revision == 0:
		return true  # Nothing stored, so nothing to destroy.
	if _session_known_revision == stored_revision:
		return true
	# Numeric only, matching the platform's strict `===`. Coercing a String here
	# would admit in the editor a write the platform refuses, which is the worst
	# way for a game to learn about expected_revision.
	if (expected_revision is int or expected_revision is float) \
			and int(expected_revision) == stored_revision:
		return true  # The caller asserted what it replaces, and is right.
	return false


func gameplay_start() -> Dictionary:
	await _tick()
	_gameplay_started_at_ms = Time.get_ticks_msec()
	return {"success": true}


func gameplay_end() -> Dictionary:
	await _tick()
	_fold_gameplay_time()
	_write_json("session_stats.json", _session_stats)
	return {"success": true}


func gameplay_completed() -> Dictionary:
	await _tick()
	_fold_gameplay_time()
	_session_stats["gameplayCompleted"] = true
	_write_json("session_stats.json", _session_stats)
	return {"success": true, "streak": streak}


## Mock saves are written as save_game() is called, so nothing is ever waiting.
func flush_saves() -> Dictionary:
	await _tick()
	return {"success": true, "persisted": true, "flushed": 0, "message": ""}


## Write-once, like the platform's. The mock doesn't know whether the current
## experience is the campaign, so it always records.
func complete_campaign() -> Dictionary:
	await _tick()
	var already := _campaign_completed
	if not already:
		_campaign_completed = true
		_write_json("campaign.json", {"completed": true})
	return {"success": true, "message": "", "alreadyCompleted": already}


func get_experience_data() -> Dictionary:
	await _tick()
	return {"success": true, "payload": _mock_experience_payload()}


func list_experiences() -> Dictionary:
	await _tick()
	var rows: Array = []
	for entry in experiences:
		var row: Dictionary = entry.duplicate(true)
		if not row.has("players"):
			var players := {}
			for player in _players:
				var uid := str(player.get("userId", ""))
				players[uid] = row.get("state", "none") if uid == local_user_id else "none"
			row["players"] = players
		rows.append(row)
	return {"success": true, "payload": _round_trip(rows), "streak": streak}


## Simulates a switch. On the platform every lobby member's game gets the event;
## the mock only has this player, so it delivers one event with initiatedByMe true.
func open_experience(experience_id: String) -> Dictionary:
	if _opening_experience:
		return {"success": false, "error": "Experience switch in progress"}
	_opening_experience = true
	await _tick()
	var error := ""
	if experience_id.is_empty():
		error = "Experience id required"
	elif experience_id == _current_experience_id:
		error = "Already on this experience"
	else:
		var next: Dictionary = {}
		for entry in experiences:
			if entry.get("id") == experience_id:
				next = entry
				break
		if next.is_empty():
			error = "Unknown experience"
		else:
			var payload: Variant = _round_trip({
				"experienceId": experience_id,
				"experienceIndex": next.get("experienceIndex"),
				"number": next.get("number"),
				"activatedAt": next.get("activatedAt"),
				"initiatedByMe": true,
			})
			var event := "couchgames:experience-changed"
			_log_event("in", event, payload, "", {}, [local_user_id])
			await _deliver_local(event, payload, "")
	if not error.is_empty():
		_opening_experience = false
		return {"success": false, "error": error}
	return {"success": true}


# --- Fullscreen and settings ---

func request_fullscreen() -> Dictionary:
	await _tick()
	if not fullscreen_toggleable:
		return {
			"success": fullscreen,
			"message": "" if fullscreen else "A phone always plays fullscreen",
			"fullscreen": fullscreen,
		}
	fullscreen = true
	return {"success": true, "message": "", "fullscreen": true}


func exit_fullscreen() -> Dictionary:
	await _tick()
	if not fullscreen_toggleable:
		return {"success": false, "message": "A phone always plays fullscreen", "fullscreen": fullscreen}
	fullscreen = false
	return {"success": true, "message": "", "fullscreen": false}


func is_fullscreen() -> bool:
	return fullscreen


func can_toggle_fullscreen() -> bool:
	return fullscreen_toggleable


func get_settings() -> Dictionary:
	return {"muteAudio": mute_audio}


# --- Leaderboards ---
#
# Answers from `leaderboards`, in the platform's shapes. A line belongs to the
# group that played: everyone on the mock's roster when the score is sent, so
# a run alone is a line of one and a run with add_guest() players is another
# line. Daily, weekly and monthly boards
# keep one standings here: the mock has no calendar, so "previous" reads
# empty. A per-experience board keeps one per experience.

const _MAX_SCORE := 9007199254740991
const _NOT_FIRST := "This board keeps a group's first game only, and someone in this game has played it before, so the score wasn't kept"

func submit_score(board: String, score: int) -> Dictionary:
	await _tick()
	var refused := {"success": false, "message": "", "entry": null, "improved": false, "ranked": false}
	if not leaderboards.has(board):
		refused.message = "There's no board with the key %s in this game." % board
		return refused
	if score < 0 or score > _MAX_SCORE:
		refused.message = "The score must be a whole number from 0 to 9007199254740991."
		return refused
	var settings: Dictionary = leaderboards[board]
	if (settings.has("lowest") and score < int(settings.lowest)) or (settings.has("highest") and score > int(settings.highest)):
		refused.message = "The score is outside this board's believable range."
		return refused
	var slot := _leaderboard_slot(board, "current")
	var members: Array = _players.map(func(p: Dictionary) -> Dictionary:
		return {"id": str(p.get("userId", "")), "name": str(p.get("username", "")), "avatar": p.get("avatarUrl")})
	var ids: Array = members.map(func(m: Dictionary) -> String: return m.id)
	ids.sort()
	var lines: Array = _leaderboard_lines.get_or_add(slot, [])
	var line: Variant = null
	for kept_line in lines:
		if kept_line.ids == ids:
			line = kept_line
	var kept: Variant = line.score if line != null else null
	var next := score
	match str(settings.get("repeat", "best")):
		"total":
			next = score + (int(kept) if kept != null else 0)
		"best":
			if kept != null and not _beats(settings, score, int(kept)):
				next = int(kept)
		"first":
			# The same group playing again gets its first line back unchanged.
			# Otherwise it counts only as everyone's first game here, and uses
			# up the first game of each member who hadn't played either way.
			if kept != null:
				next = int(kept)
			else:
				var played: Dictionary = _leaderboard_played.get_or_add(slot, {})
				var someone_played := ids.any(func(id: String) -> bool: return played.has(id))
				for id in ids:
					played[id] = true
				if someone_played:
					return {"success": true, "message": _NOT_FIRST, "entry": null, "improved": false, "ranked": false}
	if line == null:
		line = {"ids": ids, "members": members, "score": next, "set_at": _leaderboard_clock}
		lines.append(line)
		_leaderboard_clock += 1
	elif int(kept) != next:
		line.score = next
		line.set_at = _leaderboard_clock
		_leaderboard_clock += 1
	var rank := 1
	for other in _lines_in_order(board, settings, "current"):
		if is_same(other, line):
			break
		if _line_ranked(other):
			rank += 1
	return {
		"success": true,
		"message": "",
		"entry": {"score": next, "rank": rank},
		"improved": kept == null or int(kept) != next,
		"ranked": _line_ranked(line),
	}


func get_leaderboard(board: String, options: Dictionary) -> Dictionary:
	await _tick()
	if not leaderboards.has(board):
		return {"success": false, "message": "There's no board with the key %s in this game." % board}
	var settings: Dictionary = leaderboards[board]
	var standings := str(options.get("standings", "current"))
	if not standings in ["current", "previous"]:
		return {"success": false, "message": "Invalid leaderboard options"}
	var period := str(settings.get("standings", "all-time"))
	if standings == "previous" and period in ["all-time", "per-experience"]:
		return {"success": false, "message": "Only a daily, weekly or monthly board has previous standings."}
	var top := clampi(int(options.get("top", 10)), 0, 50)
	var around := clampi(int(options.get("around", 0)), 0, 25)
	# The ranked lines in rank order; the reader's best line is the first of theirs.
	var rows: Array = []
	var player: Variant = null
	for line in _lines_in_order(board, settings, standings):
		var ranked := _line_ranked(line)
		var is_player: bool = line.ids.has(local_user_id)
		if is_player and player == null:
			player = {"score": int(line.score), "rank": rows.size() + 1, "ranked": ranked, "members": _members_of(line)}
		if ranked:
			rows.append({"score": int(line.score), "isPlayer": is_player, "members": _members_of(line)})
	var entries: Array = []
	for i in rows.size():
		var near: bool = player != null and player.ranked and absi(i - (int(player.rank) - 1)) <= around
		if i < top or near:
			var row: Dictionary = rows[i]
			row["rank"] = i + 1
			entries.append(row)
	return _round_trip({
		"success": true,
		"message": "",
		"board": {
			"key": board,
			"name": str(settings.get("name", board)),
			"number": str(settings.get("number", "points")),
			"wins": str(settings.get("wins", "higher")),
			"standings": period,
		},
		"entries": entries,
		"player": player,
		"total": rows.size(),
	})


## The local player as get_player() describes them: their mock username and
## `local_avatar_url` while `signed_in`, nulls otherwise. The profile name is
## the username in lower case, without spaces.
func get_player() -> Dictionary:
	await _tick()
	if not signed_in:
		return {"success": true, "message": "", "name": null, "avatarUrl": null, "profileUsername": null}
	var player_name := str(ProjectSettings.get_setting(_USERNAME_SETTING, "Player 1"))
	for p in _players:
		if str(p.get("userId", "")) == local_user_id:
			player_name = str(p.get("username", player_name))
	var profile := player_name.to_lower().replace(" ", "")
	return {
		"success": true,
		"message": "",
		"name": player_name if not player_name.is_empty() else null,
		"avatarUrl": _local_avatar(),
		"profileUsername": profile if not profile.is_empty() else null,
	}


func _local_avatar() -> Variant:
	return local_avatar_url if signed_in and not local_avatar_url.is_empty() else null


## Keeps the local roster entry's avatar in step with `local_avatar_url` and
## `signed_in` when either changes after the roster is seeded.
func _refresh_local_avatar() -> void:
	for p in _players:
		if str(p.get("userId", "")) == local_user_id and p.get("avatarUrl") != _local_avatar():
			p["avatarUrl"] = _local_avatar()
			_emit_players()
			return


## The mock has no sign-in dialog: it answers as the platform does once its
## dialog is open, and leaves `signed_in` as it was.
func request_sign_in() -> Dictionary:
	await _tick()
	if signed_in:
		return {"success": false, "message": "Already signed in"}
	return {"success": true, "message": ""}


func _leaderboard_slot(board: String, standings: String) -> String:
	if str(leaderboards[board].get("standings", "all-time")) == "per-experience":
		return board + "|" + _current_experience_id
	return board + "|" + standings


func _beats(settings: Dictionary, score: int, other: int) -> bool:
	return score < other if str(settings.get("wins", "higher")) == "lower" else score > other


## Every line in these standings, ranked or not, in rank order: the seeded
## lines first, as they all got there first, then the kept ones. Ties rank by
## which line set its score first; seeded ties keep the order they were listed in.
func _lines_in_order(board: String, settings: Dictionary, standings: String) -> Array:
	var lines: Array = []
	if standings == "current":
		var seeded: Array = settings.get("scores", [])
		for i in seeded.size():
			var names: Array = seeded[i].get("members", [seeded[i].get("name", "")])
			lines.append({
				"ids": [],
				"members": names.map(func(member_name: Variant) -> Dictionary:
					return {"id": "", "name": str(member_name) if member_name != null else null}),
				"score": int(seeded[i].get("score", 0)),
				"set_at": i - seeded.size(),
			})
	lines.append_array(_leaderboard_lines.get(_leaderboard_slot(board, standings), []))
	lines.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		return _beats(settings, a.score, b.score) or (a.score == b.score and a.set_at < b.set_at))
	return lines


## A guest has no account: a seeded member named null, or the local player
## while `signed_in` is false. Every add_guest() player has an account.
func _member_guest(member: Dictionary) -> bool:
	return member.name == null or (member.id == local_user_id and not signed_in)


## A line is ranked once one of its members has an account.
func _line_ranked(line: Dictionary) -> bool:
	return line.members.any(func(member: Dictionary) -> bool: return not _member_guest(member))


## The platform's order: the reader first, then named members by name, then guests.
func _members_of(line: Dictionary) -> Array:
	var reader: Array = []
	var named: Array = []
	var guests: Array = []
	for member in line.members:
		var guest := _member_guest(member)
		var avatar: Variant = _local_avatar() if member.id == local_user_id else member.get("avatar")
		var shown := {
			"name": null if guest else member.name,
			"guest": guest,
			"isPlayer": member.id == local_user_id,
			"avatarUrl": avatar if avatar is String and not guest else null,
		}
		if shown.isPlayer:
			reader.append(shown)
		elif guest:
			guests.append(shown)
		else:
			named.append(shown)
	named.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return str(a.name) < str(b.name))
	return reader + named + guests


func get_experience_date() -> Variant:
	# NOTE: the web bridge returns a JS Date object here; a datetime string is
	# the closest local equivalent. No game code consumes the value directly.
	return _mock_experience_payload().get("activatedAt")


# --- Experience files ---
#
# Served from a directory in the project, so an experience can be built and
# played in the editor before it is ever uploaded. Point
# couch_games/mock/experience_files_dir at wherever your packs are built to.

func experience_list_files() -> PackedStringArray:
	var dir := _experience_files_dir()
	if not DirAccess.dir_exists_absolute(dir):
		return PackedStringArray()
	var out := PackedStringArray()
	for file_name in DirAccess.get_files_at(dir):
		# The editor writes .import/.remap siblings next to real files; an
		# exported build sees the .remap name instead. Neither is a payload.
		if file_name.ends_with(".import") or file_name.ends_with(".remap"):
			continue
		out.append(file_name)
	return out


func experience_get_file_url(file_name: String) -> String:
	if file_name.is_empty() or file_name == "." or file_name == ".." \
			or file_name != file_name.get_file() \
			or file_name.ends_with(".import") or file_name.ends_with(".remap"):
		return ""
	var path := _experience_files_dir().path_join(file_name)
	if not FileAccess.file_exists(path):
		return ""
	return path


func experience_get_file(file_name: String) -> Dictionary:
	await _tick()
	if file_name.is_empty() or file_name != file_name.get_file():
		# Basenames only, matching the platform. A path would escape the dir.
		return {"success": false, "error": "Not a basename: '%s'" % file_name}
	var path := _experience_files_dir().path_join(file_name)
	if not FileAccess.file_exists(path):
		return {"success": false, "error": "No file at %s" % path}
	var bytes := FileAccess.get_file_as_bytes(path)
	var open_error := FileAccess.get_open_error()
	if open_error != OK:
		return {"success": false, "error": error_string(open_error)}
	return {"success": true, "bytes": bytes}


func _experience_files_dir() -> String:
	return str(ProjectSettings.get_setting(
		_EXPERIENCE_FILES_DIR_SETTING, DEFAULT_EXPERIENCE_FILES_DIR))


# --- Build files ---
#
# A local directory stands in for the served build. CouchGameFiles reads it with
# FileAccess rather than HTTPRequest because the root has no http(s) scheme, so
# CouchGames.game.load_pack() works in the editor exactly as it does on the
# platform — which is the point, since on web a dev could have written the
# HTTPRequest themselves.

func build_root() -> String:
	return str(ProjectSettings.get_setting(
		_BUILD_FILES_DIR_SETTING, DEFAULT_BUILD_FILES_DIR))


# --- Shared game assets ---

func shared_root() -> String:
	return _shared_files_dir()


func resolve_shared_file(relative_path: String) -> Dictionary:
	# CouchGameFiles has already validated and canonicalized this decoded logical
	# path. Reuse that one validator here too: backend callers cannot turn a
	# direct mock resolution into a local path escape. Keep this side-effect free:
	# a missing file is a normal structured failure, and a zero-byte file is a
	# successful result.
	await _tick()
	if CouchGameFiles.canonical_shared_path(relative_path) != relative_path:
		return _shared_failure("Invalid shared logical path '%s'" % relative_path)
	var root := _shared_files_dir()
	var local_path := root.path_join(relative_path)
	if not FileAccess.file_exists(local_path):
		return _shared_failure("No shared file at %s" % local_path)
	var bytes := FileAccess.get_file_as_bytes(local_path)
	var open_error := FileAccess.get_open_error()
	if open_error != OK:
		return _shared_failure("Cannot read shared file '%s': %s"
			% [local_path, error_string(open_error)])
	var canonical_root := ProjectSettings.globalize_path(root).simplify_path()
	var sha256 := _sha256_hex(bytes)
	return {
		"success": true,
		"error": "",
		"root_identity": _sha256_hex(canonical_root.to_utf8_buffer()),
		"file_identity": "%s\n%s\n%s" % [canonical_root, relative_path, sha256],
		"url": local_path,
		"sha256": sha256,
		"size": bytes.size(),
		"local_path": local_path,
	}


func _shared_files_dir() -> String:
	return str(ProjectSettings.get_setting(
		_SHARED_FILES_DIR_SETTING, DEFAULT_SHARED_FILES_DIR))


static func _shared_failure(message: String) -> Dictionary:
	return {
		"success": false,
		"error": message,
		"root_identity": "",
		"file_identity": "",
		"url": "",
		"sha256": "",
		"size": -1,
		"local_path": "",
	}


static func _sha256_hex(bytes: PackedByteArray) -> String:
	var context := HashingContext.new()
	context.start(HashingContext.HASH_SHA256)
	# HashingContext rejects a zero-length update, but the SHA-256 digest of an
	# empty shared file is still a valid immutable identity.
	if not bytes.is_empty():
		context.update(bytes)
	return context.finish().hex_encode()


func get_game_metadata() -> Dictionary:
	await _tick()
	return {"success": true, "payload": _round_trip(_metadata)}


func set_game_metadata(category: String, key: String, value: Variant) -> Dictionary:
	await _tick()
	return _apply_metadata_set(_metadata, "metadata.json", category, key, value)


func delete_game_metadata(category: String, key: String) -> Dictionary:
	await _tick()
	return _apply_metadata_delete(_metadata, "metadata.json", category, key)


func clear_game_metadata() -> Dictionary:
	await _tick()
	_metadata = {}
	_write_json("metadata.json", _metadata)
	return {"success": true, "message": ""}


func get_shared_metadata() -> Dictionary:
	await _tick()
	return {"success": true, "payload": _round_trip(_shared_metadata)}


func set_shared_metadata(category: String, key: String, value: Variant) -> Dictionary:
	await _tick()
	return _apply_metadata_set(_shared_metadata, "shared_metadata.json", category, key, value)


func delete_shared_metadata(category: String, key: String) -> Dictionary:
	await _tick()
	return _apply_metadata_delete(_shared_metadata, "shared_metadata.json", category, key)


func _apply_metadata_set(store: Dictionary, file_name: String, category: String, key: String, value: Variant) -> Dictionary:
	if category in ["__proto__", "constructor", "prototype"] or key in ["__proto__", "constructor", "prototype"]:
		return {"success": false, "error": "Invalid metadata category or key"}
	var stored: Variant = _round_trip(value)
	if not (store.get(category) is Dictionary):
		store[category] = {}
	store[category][key] = stored
	# Root-level spread mirrors the platform's cache shape (back-compat reads).
	store[key] = stored
	_write_json(file_name, store)
	return {"success": true, "message": "", "payload": _round_trip(store)}


func _apply_metadata_delete(store: Dictionary, file_name: String, category: String, key: String) -> Dictionary:
	if category in ["__proto__", "constructor", "prototype"] or key in ["__proto__", "constructor", "prototype"]:
		return {"success": false, "error": "Invalid metadata category or key"}
	var bucket: Variant = store.get(category)
	if bucket is Dictionary:
		bucket.erase(key)
		# A category left with no keys disappears, as on the platform.
		if bucket.is_empty():
			store.erase(category)
	# The root mirror goes too, unless another category still holds that key.
	var still_held := false
	for other in store.keys():
		if other == key:
			continue
		if store[other] is Dictionary and (store[other] as Dictionary).has(key):
			store[key] = store[other][key]
			still_held = true
			break
	if not still_held:
		store.erase(key)
	_write_json(file_name, store)
	return {"success": true, "message": "", "payload": _round_trip(store)}


func track(event_name: String, properties: Dictionary) -> void:
	tracked_events.append({"name": event_name, "properties": _round_trip(properties)})


func flush_telemetry() -> void:
	await _tick()


func unlock_achievement(key: String) -> Dictionary:
	await _tick()
	if simulate_achievements_unavailable:
		return _unavailable("Mock achievements unavailable")
	if simulate_achievement_pending or simulate_achievement_store_failure:
		return {"success": false, "error": "Mock award pending storage", "metadata": {"error_code": "pending"}}
	var already: bool = _achievements.has(key)
	if not already:
		_achievements[key] = {"unlockedAt": Time.get_datetime_string_from_system(true)}
		_write_json("achievements.json", _achievements)
	return {"success": true, "alreadyUnlocked": already}


## The platform answers an array (in response.payload_array): every visible
## achievement with `earned`. The mock knows only the ones unlocked here, so it
## lists those, earned.
func get_achievements() -> Dictionary:
	await _tick()
	if simulate_achievements_unavailable:
		return _unavailable("Mock achievement read unavailable")
	var unlocked := []
	for key in _achievements.keys():
		var entry: Dictionary = {"key": key, "earned": true}
		var details = _achievements[key]
		if details is Dictionary:
			entry.merge(details)
		unlocked.append(entry)
	return {"success": true, "payload": unlocked}


func get_session_stats() -> Dictionary:
	await _tick()
	var total := float(_session_stats.get("cumulativeGameplayTimeMs", 0.0))
	if _gameplay_started_at_ms >= 0:
		total += Time.get_ticks_msec() - _gameplay_started_at_ms
	return {"success": true, "payload": {
		"cumulativeGameplayTimeMs": total,
		"gameplayCompleted": _session_stats.get("gameplayCompleted", false),
	}}


# --- Lobby ---

func lobby_is_available() -> bool:
	return true


func lobby_get_current_game() -> Dictionary:
	return {"gameId": "mock-game", "experienceId": _current_experience_id}


func lobby_get_players() -> Array:
	var players = _round_trip(_players)
	return players if players is Array else []


func lobby_get_me() -> Dictionary:
	return {"userId": local_user_id, "role": local_role}


func lobby_send_event(event: String, data: Variant, target: Dictionary) -> void:
	var payload: Variant = _round_trip(data)
	var delivered: Array = []
	for player in _players:
		var uid := str(player.get("userId", ""))
		if uid == local_user_id:
			continue  # the server never echoes to the sender
		if not _target_matches(player, target):
			continue
		delivered.append(uid)
	_log_event("out", event, payload, LOCAL_USER_ID, target, delivered)


# --- WebRTC signaling (offline mock: a room with only the local peer) ---

const WEBRTC_MOCK_ROOM := "mock-room"

## True after webrtc_connect_signaling, until webrtc_disconnect.
var webrtc_joined := false
## Invalidates post-_tick connect work when disconnect wins the race.
var _webrtc_lifecycle := 0
var _webrtc_connecting := false


func webrtc_is_available() -> bool:
	return true


func webrtc_connect_signaling(_room_id: String) -> Dictionary:
	_webrtc_lifecycle += 1
	var token := _webrtc_lifecycle
	_webrtc_connecting = true
	await _tick()
	if token != _webrtc_lifecycle:
		return {"success": false, "error": "signaling connect canceled"}
	_webrtc_connecting = false
	webrtc_joined = true
	# Overlay-faked guests are roster-only and can't do WebRTC, so the mock room
	# never reports other peers.
	return {"success": true, "payload": {
		"peerId": local_user_id,
		"roomId": WEBRTC_MOCK_ROOM,
		"iceServers": [],
	}}


func webrtc_send_signal(target_peer_id: String, data: Variant) -> void:
	# No real peers exist offline; log the attempt for the overlay and drop.
	_log_event("out", "[webrtc] signal", _round_trip(data), local_user_id,
		{"userId": target_peer_id}, [])


func webrtc_disconnect() -> void:
	var was_active := _webrtc_connecting or webrtc_joined
	_webrtc_lifecycle += 1
	_webrtc_connecting = false
	webrtc_joined = false
	if was_active:
		webrtc_signaling_closed.emit(WEBRTC_MOCK_ROOM)


# --- Play mode (native dev/testing: emulated via env vars, no platform page) ---

func multiplayer_get_play_mode() -> String:
	return OS.get_environment("COUCH_PLAY_MODE")


func multiplayer_get_share_code() -> String:
	return OS.get_environment("COUCH_SHARE_CODE")


func multiplayer_is_joining() -> bool:
	return OS.get_environment("COUCH_JOINING") == "1"


func _emit_play_mode_selected() -> void:
	play_mode_selected.emit(multiplayer_get_play_mode(), multiplayer_get_share_code())


# --- Internals ---

func _deliver_local(event: String, payload: Variant, sender_user_id: String) -> void:
	await _tick()
	if event == "couchgames:experience-changed":
		# The handler may immediately use the SDK, including starting a switch.
		if payload is Dictionary:
			_current_experience_id = str(payload.get("experienceId", _current_experience_id))
		_opening_experience = false
	lobby_event_received.emit(event, payload, sender_user_id)


func _target_matches(player: Dictionary, target: Dictionary) -> bool:
	# Mirrors the server predicate: provided conditions AND together.
	if target.is_empty():
		return true
	if target.has("userId") and str(player.get("userId", "")) != str(target["userId"]):
		return false
	if target.has("role") and str(player.get("role", "")) != str(target["role"]):
		return false
	return true


func _emit_players() -> void:
	var players = _round_trip(_players)
	if players is Array:
		lobby_players_updated.emit(players)


func _log_event(direction: String, event: String, data: Variant, sender_user_id: String, target: Dictionary, delivered_to: Array) -> void:
	mock_event_logged.emit({
		"direction": direction,
		"event": event,
		"data": data,
		"sender_user_id": sender_user_id,
		"target": target,
		"delivered_to": delivered_to,
		"time": Time.get_time_string_from_system(),
	})


func _lowest_free_slot() -> int:
	var used := {}
	for player in _players:
		var slot = player.get("controllerSlot")
		if slot is int or slot is float:
			used[int(slot)] = true
	var free := 1
	while used.has(free):
		free += 1
	return free


func _fold_gameplay_time() -> void:
	if _gameplay_started_at_ms < 0:
		return
	var elapsed := Time.get_ticks_msec() - _gameplay_started_at_ms
	_gameplay_started_at_ms = -1
	_session_stats["cumulativeGameplayTimeMs"] = \
		float(_session_stats.get("cumulativeGameplayTimeMs", 0.0)) + elapsed


func _mock_experience_payload() -> Dictionary:
	var experience_name := str(ProjectSettings.get_setting(_EXPERIENCE_NAME_SETTING, ""))
	if experience_name.is_empty():
		experience_name = str(ProjectSettings.get_setting("application/config/name", "Mock Game"))
	var experience_url := str(ProjectSettings.get_setting(_EXPERIENCE_URL_SETTING, "https://couch.games/mock"))
	var current: Dictionary = {}
	for entry in experiences:
		if entry.get("id") == _current_experience_id:
			current = entry
			break
	return {
		"activatedAt": current.get("activatedAt"),
		"files": {},
		"type": "game",
		"experienceIndex": current.get("experienceIndex", 0),
		"number": current.get("number"),
		"title": current.get("title") if current.get("title") != null else experience_name,
		"experienceId": _current_experience_id,
		"experienceUrl": experience_url,
		"experienceName": experience_name,
		"gameId": "mock-game",
		"gameTitle": experience_name,
	}


## Suspends like a web-bridge call would: one frame minimum, or the configured
## artificial latency. Keeps await timing the same across backends.
func _tick() -> void:
	if latency_ms > 0:
		await get_tree().create_timer(latency_ms / 1000.0).timeout
	else:
		await get_tree().process_frame


## Replicates the JS bridge's JSON boundary: ints become floats, non-JSON types
## degrade the same way, and callers get copies rather than aliases.
func _round_trip(value: Variant) -> Variant:
	if value == null:
		return null
	return JSON.parse_string(JSON.stringify(value))


func _load_persisted() -> void:
	_save = _read_json("save.json", {})
	_save_corrupt = _save.is_empty() and FileAccess.file_exists(SAVE_DIR + "save.json")
	# The platform hands a starting session the save it is in sync with, so the
	# guard admits its writes. Match that, or every editor run with a save on
	# disk would start out refusing.
	_session_known_revision = _stored_revision()
	_session_stats = _read_json("session_stats.json",
		{"cumulativeGameplayTimeMs": 0.0, "gameplayCompleted": false})
	_metadata = _read_json("metadata.json", {})
	_shared_metadata = _read_json("shared_metadata.json", {})
	_achievements = _read_json("achievements.json", {})
	_campaign_completed = _read_json("campaign.json", {}).get("completed", false) == true


func _read_json(file_name: String, fallback: Dictionary) -> Dictionary:
	var path := SAVE_DIR + file_name
	if not FileAccess.file_exists(path):
		return fallback
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return fallback
	var parsed: Variant = JSON.parse_string(file.get_as_text())
	return parsed if parsed is Dictionary else fallback


func _write_json(file_name: String, data: Dictionary) -> void:
	var err := DirAccess.make_dir_recursive_absolute(SAVE_DIR)
	if err != OK and err != ERR_ALREADY_EXISTS:
		push_error("CouchGames mock: failed to create " + SAVE_DIR)
		return
	var file := FileAccess.open(SAVE_DIR + file_name, FileAccess.WRITE)
	if file == null:
		push_error("CouchGames mock: failed to write " + file_name)
		return
	file.store_string(JSON.stringify(data, "\t"))


func supports(capability: String) -> bool:
	if capability == "achievements": return not simulate_achievements_unavailable
	return super.supports(capability)
