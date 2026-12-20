## Headless test for the calls that mirror window.CouchGames verbs added after
## the first release: flush_saves, complete_campaign, delete_game_metadata,
## clear_game_metadata, track / flush_telemetry, request_fullscreen /
## exit_fullscreen / is_fullscreen / can_toggle_fullscreen, game settings,
## submit_score / get_leaderboard / request_sign_in, and the response fields
## they answer with (already_completed, already_unlocked, flushed, fullscreen,
## entry, improved, ranked, board, entries with their members, player, total).
##
##   godot --headless --path Project -s res://addons/couch-games-sdk/tests/platform_calls_test.gd
##
## Real under test: the mock backend (what every editor run talks to) and
## CouchGamesSDKResponse.from_dict on both the mock's and the platform's shapes.
extends SceneTree

const MockBackend := preload("res://addons/couch-games-sdk/backends/mock_backend.gd")
const Response := preload("res://addons/couch-games-sdk/core/response.gd")
const Backend := preload("res://addons/couch-games-sdk/backends/backend.gd")
const GameFiles := preload("res://addons/couch-games-sdk/game/couch_game_files.gd")
const Experience := preload("res://addons/couch-games-sdk/experience/couch_experience.gd")

var _failed := false


func _init() -> void:
	_run.call_deferred()


func _check(ok: bool, what: String) -> void:
	print(("PASS " if ok else "FAIL ") + what)
	if not ok:
		_failed = true


func _run() -> void:
	var mock: Node = MockBackend.new()
	root.add_child(mock)
	mock.reset_persistence()
	mock.initialize()

	var flushed := Response.from_dict(await mock.flush_saves())
	_check(flushed.success and flushed.persisted and flushed.flushed == 0, "flush_saves answers persisted with nothing waiting")

	var first := Response.from_dict(await mock.complete_campaign())
	_check(first.success and not first.already_completed, "complete_campaign records the first time")
	var again := Response.from_dict(await mock.complete_campaign())
	_check(again.success and again.already_completed, "complete_campaign is write-once")

	await mock.set_game_metadata("settings", "volume", "7")
	await mock.set_game_metadata("settings", "subtitles", "on")
	var set_answer := Response.from_dict(await mock.set_game_metadata("audio", "music", "off"))
	_check(set_answer.payload.get("audio", {}).get("music") == "off", "set_game_metadata answers the metadata after the write")
	var deleted := Response.from_dict(await mock.delete_game_metadata("settings", "volume"))
	_check(not deleted.payload["settings"].has("volume") and not deleted.payload.has("volume"), "delete_game_metadata removes the key and its root mirror")
	_check(deleted.payload["settings"].get("subtitles") == "on", "delete_game_metadata keeps the other keys")
	var emptied := Response.from_dict(await mock.delete_game_metadata("audio", "music"))
	_check(not emptied.payload.has("audio"), "a category left with no keys disappears")
	var cleared := Response.from_dict(await mock.clear_game_metadata())
	var after_clear := Response.from_dict(await mock.get_game_metadata())
	_check(cleared.success and after_clear.payload.is_empty(), "clear_game_metadata deletes everything")

	# Shared metadata (decision 0092): isolated from per-game metadata and clear_game_metadata().
	var shared_empty := Response.from_dict(await mock.get_shared_metadata())
	_check(shared_empty.success and shared_empty.payload.is_empty(), "get_shared_metadata starts empty")
	var shared_write := Response.from_dict(await mock.set_shared_metadata("tapestry", "tutorial", {"version": 1}))
	_check(shared_write.success and int(shared_write.payload.get("tapestry", {}).get("tutorial", {}).get("version", 0)) == 1, "set_shared_metadata stores nested values")
	await mock.set_shared_metadata("studio", "subtitles", "on")
	await mock.set_game_metadata("settings", "volume", "5")
	await mock.clear_game_metadata()
	var game_after_clear := Response.from_dict(await mock.get_game_metadata())
	var shared_after_clear := Response.from_dict(await mock.get_shared_metadata())
	_check(game_after_clear.payload.is_empty(), "clear_game_metadata clears only game metadata")
	_check(shared_after_clear.payload.get("studio", {}).get("subtitles") == "on" and int(shared_after_clear.payload.get("tapestry", {}).get("tutorial", {}).get("version", 0)) == 1, "clear_game_metadata never touches shared metadata")
	var shared_deleted := Response.from_dict(await mock.delete_shared_metadata("tapestry", "tutorial"))
	_check(not shared_deleted.payload.has("tapestry") and not shared_deleted.payload.has("tutorial"), "delete_shared_metadata removes the key, root mirror, and empty category")
	_check(shared_deleted.payload.get("studio", {}).get("subtitles") == "on", "delete_shared_metadata preserves other categories")
	var shared_emptied := Response.from_dict(await mock.delete_shared_metadata("studio", "subtitles"))
	_check(shared_emptied.success and shared_emptied.payload.is_empty(), "deleting the last shared key leaves payload empty")
	var bare_shared: Node = Backend.new()
	_check(not Response.from_dict(bare_shared.get_shared_metadata()).success and not Response.from_dict(bare_shared.set_shared_metadata("a", "b", "c")).success and not Response.from_dict(bare_shared.delete_shared_metadata("a", "b")).success, "bare backend reports shared metadata unavailable")
	bare_shared.free()

	var empty_category := Response.from_dict(await mock.set_game_metadata("", "k", "v"))
	var empty_key := Response.from_dict(await mock.set_shared_metadata("cat", "", "v"))
	_check(empty_category.success and empty_key.success, "metadata accepts an empty category or key, as the platform does")
	await mock.clear_game_metadata()
	await mock.delete_shared_metadata("cat", "")

	mock.track("level_start", {"level": 3})
	mock.track("level_complete", {})
	await mock.flush_telemetry()
	_check(mock.tracked_events.size() == 2 and mock.tracked_events[0].name == "level_start", "track queues events in order")
	_check(int(mock.tracked_events[0].properties.level) == 3, "track keeps the properties")

	var unlocked := Response.from_dict(await mock.unlock_achievement("first_win"))
	var repeat := Response.from_dict(await mock.unlock_achievement("first_win"))
	_check(unlocked.success and not unlocked.already_unlocked and repeat.already_unlocked, "unlock_achievement reports a repeat")
	var achievements := Response.from_dict(await mock.get_achievements())
	_check(achievements.payload_array.size() == 1 and achievements.payload_array[0].key == "first_win" and achievements.payload_array[0].earned == true, "get_achievements answers an array, as the platform does")

	# Fullscreen (decision 0083): the mock flips its flag and reports every change.
	var changes: Array = []
	mock.fullscreen_changed.connect(func(fullscreen: bool) -> void: changes.append(fullscreen))
	_check(mock.can_toggle_fullscreen() and not mock.is_fullscreen(), "the mock starts toggleable, not fullscreen")
	var entered := Response.from_dict(await mock.request_fullscreen())
	_check(entered.success and entered.fullscreen and mock.is_fullscreen(), "request_fullscreen goes fullscreen")
	var still := Response.from_dict(await mock.request_fullscreen())
	_check(still.success and still.fullscreen, "asking for the state it is in succeeds")
	mock.fullscreen = false
	_check(changes == [true, false], "fullscreen_changed reports the game's change and the player's, once each")
	mock.fullscreen_toggleable = false
	mock.fullscreen = true
	var phone_exit := Response.from_dict(await mock.exit_fullscreen())
	_check(not phone_exit.success and phone_exit.fullscreen and phone_exit.error == "A phone always plays fullscreen", "a phone refuses exit_fullscreen")
	var phone_request := Response.from_dict(await mock.request_fullscreen())
	_check(phone_request.success and not mock.can_toggle_fullscreen(), "a phone answers a request with its state")
	mock.fullscreen_toggleable = true
	mock.fullscreen = false

	# Settings: the mute toggle, and CouchGames.game relaying it.
	var files: Node = GameFiles.new()
	files.setup(mock)
	var seen: Array = []
	files.settings_changed.connect(func(settings: Dictionary) -> void: seen.append(settings))
	_check(files.settings == {"muteAudio": false}, "muteAudio starts false")
	mock.mute_audio = true
	mock.mute_audio = true
	_check(seen == [{"muteAudio": true}] and files.settings == {"muteAudio": true}, "settings_changed reports each change once, through CouchGames.game")
	var copy: Dictionary = files.settings
	copy["muteAudio"] = false
	_check(files.settings.muteAudio == true, "settings is a fresh copy on each read")
	mock.mute_audio = false
	files.free()

	# A platform build without the calls.
	var bare: Node = Backend.new()
	var unavailable := Response.from_dict(bare.request_fullscreen())
	_check(not unavailable.success and unavailable.error == "Not available" and not unavailable.fullscreen, "a backend without the calls answers Not available")
	_check(not bare.is_fullscreen() and not bare.can_toggle_fullscreen() and bare.get_settings() == {"muteAudio": false}, "and reads false")
	bare.free()
	_check(Backend._settings_from({"muteAudio": "yes"}) == {"muteAudio": false}, "a muteAudio that isn't a bool reads false")

	# Leaderboards (decision 0090): the mock answers from boards kept in memory.
	mock.leaderboards = {
		"best-time": {"name": "Best time", "number": "time", "wins": "lower", "highest": 600000, "scores": [{"name": "sam", "score": 7012}, {"name": "kai", "score": 9100}, {"name": "ana", "score": 9100}]},
		"coins": {"name": "Coins", "repeat": "total", "standings": "weekly"},
	}
	var unknown := Response.from_dict(await mock.submit_score("typo", 5))
	_check(not unknown.success and unknown.entry == null and unknown.error == "There's no board with the key typo in this game.", "an undeclared board refuses the score")
	var implausible := Response.from_dict(await mock.submit_score("best-time", 700000))
	_check(not implausible.success and implausible.entry == null and not implausible.ranked, "a score outside the believable range is refused")
	var first_time := Response.from_dict(await mock.submit_score("best-time", 9100))
	_check(first_time.success and first_time.improved and first_time.ranked and first_time.entry == {"score": 9100, "rank": 4}, "a first score is kept and ranks after the ties before it")
	var slower := Response.from_dict(await mock.submit_score("best-time", 9500))
	_check(slower.success and not slower.improved and slower.entry.score == 9100, "a best board keeps the better score")
	var faster := Response.from_dict(await mock.submit_score("best-time", 8000))
	_check(faster.improved and faster.entry == {"score": 8000, "rank": 2}, "a lower time wins on a lower board")
	var read := Response.from_dict(await mock.get_leaderboard("best-time", {"top": 1, "around": 1}))
	_check(read.success and read.board == {"key": "best-time", "name": "Best time", "number": "time", "wins": "lower", "standings": "all-time"}, "the read carries the board's settings")
	var sam := {"name": "sam", "guest": false, "is_player": false, "avatar_url": null}
	var me := {"name": str(mock.get_mock_players()[0].username), "guest": false, "is_player": true, "avatar_url": null}
	_check(read.entries.size() == 3 and read.entries[0].members == [sam] and not read.entries[0].is_player and read.entries[1].is_player and read.entries[2].rank == 3 and read.entries[2].members[0].name == "kai", "the top, then the lines around this one, in rank order")
	_check(read.entries[1].members == [me] and not read.entries[1].has("name"), "a run alone is a line of one, with its member")
	_check(read.player == {"score": 8000, "rank": 2, "ranked": true, "members": [me]} and read.total == 4, "player and total")
	var defaults := Response.from_dict(await mock.get_leaderboard("best-time", {}))
	_check(defaults.entries.size() == 4, "the read's defaults show the top 10")
	var no_previous := Response.from_dict(await mock.get_leaderboard("best-time", {"standings": "previous"}))
	_check(not no_previous.success and no_previous.board.is_empty() and no_previous.player == null, "an all-time board has no previous standings")
	await mock.submit_score("coins", 3)
	var summed := Response.from_dict(await mock.submit_score("coins", 4))
	_check(summed.entry.score == 7 and summed.improved, "a total board adds up")
	var last_week := Response.from_dict(await mock.get_leaderboard("coins", {"standings": "previous"}))
	_check(last_week.success and last_week.entries.is_empty() and last_week.player == null, "a weekly board's previous standings read empty in the mock")
	mock.signed_in = false
	var anonymous := Response.from_dict(await mock.get_leaderboard("best-time", {}))
	_check(anonymous.entries.size() == 3 and anonymous.player.ranked == false and anonymous.player.rank == 2 and anonymous.total == 3, "an anonymous player's score is kept, not ranked")
	var sign_in := Response.from_dict(await mock.request_sign_in())
	_check(sign_in.success, "request_sign_in opens for an anonymous player")
	mock.signed_in = true
	var signed := Response.from_dict(await mock.request_sign_in())
	_check(not signed.success and signed.error == "Already signed in", "request_sign_in refuses a signed-in player")
	# A line is the group that played: the roster when the score is sent.
	var zoe_id: String = mock.add_guest("Zoe")
	var bo_id: String = mock.add_guest("Bo")
	var together := Response.from_dict(await mock.submit_score("best-time", 8500))
	_check(together.improved and together.ranked and together.entry == {"score": 8500, "rank": 3}, "a game with others is a line of its own")
	var bo := {"name": "Bo", "guest": false, "is_player": false, "avatar_url": null}
	var zoe := {"name": "Zoe", "guest": false, "is_player": false, "avatar_url": null}
	var grouped := Response.from_dict(await mock.get_leaderboard("best-time", {}))
	_check(grouped.total == 5 and grouped.entries[2].members == [me, bo, zoe] and grouped.entries[2].is_player and grouped.player.score == 8000, "members list the reader, then the others by name; player is the best line")
	mock.signed_in = false
	var anonymous_group := Response.from_dict(await mock.get_leaderboard("best-time", {}))
	_check(anonymous_group.total == 4 and anonymous_group.player.ranked == false and anonymous_group.entries[1].members == [{"name": null, "guest": true, "is_player": true, "avatar_url": null}, bo, zoe], "a line with an account is ranked; an anonymous reader shows as a guest")
	mock.signed_in = true
	mock.leaderboards["first-run"] = {"name": "First run", "repeat": "first"}
	var counted := Response.from_dict(await mock.submit_score("first-run", 40))
	_check(counted.success and counted.entry == {"score": 40, "rank": 1}, "a first board keeps a group's first game")
	var replayed := Response.from_dict(await mock.submit_score("first-run", 10))
	_check(replayed.success and replayed.error == "" and replayed.entry == {"score": 40, "rank": 1} and not replayed.improved, "the same group playing again gets its first line back unchanged")
	mock.remove_player(bo_id)
	var not_first := Response.from_dict(await mock.submit_score("first-run", 90))
	_check(not_first.success and not_first.entry == null and not not_first.improved and not not_first.ranked and not_first.error == "This board keeps a group's first game only, and someone in this game has played it before, so the score wasn't kept", "a first board doesn't count a game anyone in it has played")
	mock.remove_player(zoe_id)
	var newcomer_id: String = mock.add_guest("Ned")
	_check((await mock.submit_score("first-run", 70)).entry == null, "nor a new group with one player who has")
	mock.remove_player(newcomer_id)
	_check(Response.from_dict(await mock.get_leaderboard("first-run", {})).total == 1, "only the counted game made a line")
	mock.leaderboards["duo"] = {"name": "Duo", "scores": [{"members": [null], "score": 90}, {"members": [null, "zed"], "score": 50}]}
	var duo := Response.from_dict(await mock.get_leaderboard("duo", {}))
	_check(duo.total == 1 and duo.entries[0].members == [{"name": "zed", "guest": false, "is_player": false, "avatar_url": null}, {"name": null, "guest": true, "is_player": false, "avatar_url": null}], "seeded guests are unnamed, and a line of guests only isn't ranked")
	var bare_board: Node = Backend.new()
	var no_score := Response.from_dict(bare_board.submit_score("best-time", 1))
	_check(not no_score.success and no_score.error == "Not available" and no_score.entry == null, "a backend without leaderboards answers Not available")
	_check(Response.from_dict(bare_board.get_leaderboard("best-time", {})).error == "Not available" and Response.from_dict(bare_board.request_sign_in()).error == "Not available", "for every leaderboard call")
	bare_board.free()

	# The platform's own shapes, as they cross the JS bridge (numbers as floats).
	var platform_members: Array = [{"name": "Teal Otter", "guest": false, "isPlayer": true}, {"name": null, "guest": true, "isPlayer": false}]
	var platform_board := Response.from_dict({"success": true, "message": "", "board": {"key": "best-time", "name": "Best time", "number": "time", "wins": "lower", "standings": "weekly"}, "entries": [{"rank": 1.0, "score": 7012.0, "isPlayer": false, "members": [{"name": "sam", "guest": false, "isPlayer": false}]}, {"rank": 2.0, "score": 8423.0, "isPlayer": true, "members": platform_members}], "player": {"score": 8423.0, "rank": 2.0, "ranked": true, "members": platform_members}, "total": 2.0})
	var read_members := [{"name": "Teal Otter", "guest": false, "is_player": true, "avatar_url": null}, {"name": null, "guest": true, "is_player": false, "avatar_url": null}]
	_check(platform_board.entries[1] == {"rank": 2, "score": 8423, "is_player": true, "members": read_members} and platform_board.player.rank == 2 and platform_board.total == 2, "a platform read arrives with whole numbers, is_player and members")
	_check(platform_board.player.members == read_members, "the player's line carries its members")
	_check(Response.from_dict({"success": true, "entries": [{"rank": 1.0, "score": 3.0, "isPlayer": false, "members": [{"name": 7, "guest": "no"}, "x"]}]}).entries[0].members == [{"name": null, "guest": false, "is_player": false, "avatar_url": null}], "odd members degrade instead of failing")
	var second_seat := Response.from_dict({"success": true, "message": "Scores from a second player's seat aren't saved", "entry": null, "improved": false, "ranked": false})
	_check(second_seat.success and second_seat.entry == null, "a second seat's answer has no entry")
	var platform_not_first := Response.from_dict({"success": true, "message": "This board keeps a group's first game only, and someone in this game has played it before, so the score wasn't kept", "entry": null, "improved": false, "ranked": false})
	_check(platform_not_first.success and platform_not_first.entry == null and platform_not_first.error.begins_with("This board keeps"), "a game a first board didn't count succeeds with no entry and its message")
	var room_unread := Response.from_dict({"success": false, "message": "The room couldn't be read, so the score wasn't saved; send it again", "entry": null, "improved": false, "ranked": false})
	_check(not room_unread.success and room_unread.entry == null and room_unread.error == "The room couldn't be read, so the score wasn't saved; send it again", "an unread room fails with the runtime's message")
	# Through JSON, as the bridge parses it: GDScript's own float literal rounds this one.
	var largest: Dictionary = JSON.parse_string('{"success": true, "entry": {"score": 9007199254740991, "rank": 1}, "improved": true, "ranked": true}')
	_check(Response.from_dict(largest).entry.score == 9007199254740991, "the largest score survives the bridge")
	var refused := Response.from_dict({"success": false, "message": "Fullscreen needs the player's tap or click", "fullscreen": false})
	_check(not refused.success and refused.error == "Fullscreen needs the player's tap or click", "a refused request carries the platform's message")
	_check(Response.from_dict({"success": true, "message": "", "fullscreen": true}).fullscreen, "fullscreen reads the platform's fullscreen")
	var platform := Response.from_dict({"success": true, "message": "", "alreadyCompleted": true})
	_check(platform.already_completed, "already_completed reads the platform's alreadyCompleted")
	var platform_flush := Response.from_dict({"success": true, "persisted": true, "flushed": 2.0, "message": ""})
	_check(platform_flush.flushed == 2, "flushed arrives as an int")
	var odd := Response.from_dict({"success": true, "alreadyCompleted": "yes", "flushed": "two"})
	_check(not odd.already_completed and odd.flushed == 0, "unexpected types degrade instead of failing")

	var exp_uninit: Node = Experience.new()
	_check(exp_uninit.get_file_url("sprite.png") == "", "experience.get_file_url returns empty string before setup")
	exp_uninit.free()

	var test_exp_dir := "user://test_experience_files"
	DirAccess.make_dir_recursive_absolute(test_exp_dir)
	var exp_file_path := test_exp_dir.path_join("sprite.png")
	var exp_fh := FileAccess.open(exp_file_path, FileAccess.WRITE)
	exp_fh.store_string("png-bytes")
	exp_fh.close()
	var exp_import_path := test_exp_dir.path_join("sprite.png.import")
	var exp_imp_fh := FileAccess.open(exp_import_path, FileAccess.WRITE)
	exp_imp_fh.store_string("[remap]")
	exp_imp_fh.close()
	var prev_exp_dir: Variant = ProjectSettings.get_setting("couch_games/mock/experience_files_dir", null)
	ProjectSettings.set_setting("couch_games/mock/experience_files_dir", test_exp_dir)
	var experience: Node = Experience.new()
	experience.setup(mock)
	_check(experience.get_file_url("sprite.png") == exp_file_path, "experience.get_file_url returns local path for an existing basename")
	_check(experience.get_file_url("sprite.png.import") == "", "experience.get_file_url ignores .import sidecars")
	_check(experience.get_file_url("missing.png") == "", "experience.get_file_url returns empty string when file is absent")
	_check(experience.get_file_url("../sprite.png") == "", "experience.get_file_url rejects non-basename paths")
	_check(experience.get_file_url("") == "", "experience.get_file_url rejects empty file names")
	experience.free()
	var bare_exp_backend: Node = Backend.new()
	var bare_exp: Node = Experience.new()
	bare_exp.setup(bare_exp_backend)
	_check(bare_exp.get_file_url("sprite.png") == "", "bare backend experience.get_file_url returns empty string")
	bare_exp.free()
	bare_exp_backend.free()
	ProjectSettings.set_setting("couch_games/mock/experience_files_dir", prev_exp_dir)
	DirAccess.remove_absolute(exp_import_path)
	DirAccess.remove_absolute(exp_file_path)
	DirAccess.remove_absolute(test_exp_dir)

	var test_shared_dir := "user://test_shared_files"
	DirAccess.make_dir_recursive_absolute(test_shared_dir)
	var shared_file_path := test_shared_dir.path_join("pack.bin")
	var shared_fh := FileAccess.open(shared_file_path, FileAccess.WRITE)
	shared_fh.store_string("shared-bytes")
	shared_fh.close()
	var prev_shared_dir: Variant = ProjectSettings.get_setting("couch_games/mock/shared_files_dir", null)
	ProjectSettings.set_setting("couch_games/mock/shared_files_dir", test_shared_dir)
	var game_uninit: Node = GameFiles.new()
	var uninit_info: Dictionary = await game_uninit.get_shared_file_info("pack.bin")
	_check(not uninit_info.success and not uninit_info.error.is_empty() and uninit_info.url == "" and uninit_info.sha256 == "" and uninit_info.size == -1 and uninit_info.local_path == "", "game.get_shared_file_info returns consistent failure shape before setup")
	game_uninit.free()
	var game_files: Node = GameFiles.new()
	game_files.setup(mock)
	var shared_info: Dictionary = await game_files.get_shared_file_info("pack.bin")
	_check(shared_info.success and shared_info.error == "" and shared_info.url == shared_file_path and shared_info.local_path == shared_file_path and shared_info.size == 12 and shared_info.sha256.length() == 64 and not shared_info.has("root_identity") and not shared_info.has("file_identity"), "game.get_shared_file_info returns stable public metadata shape without internal staging keys")
	shared_info["url"] = "mutated"
	_check(str(game_files._shared_resolutions["pack.bin"].get("local_path", "")) == shared_file_path, "mutating returned get_shared_file_info dict does not corrupt cached resolution")
	var missing_shared: Dictionary = await game_files.get_shared_file_info("missing.bin")
	_check(not missing_shared.success and not missing_shared.error.is_empty() and missing_shared.url == "" and missing_shared.sha256 == "" and missing_shared.size == -1 and missing_shared.local_path == "", "game.get_shared_file_info fails cleanly for absent files")
	var invalid_shared: Dictionary = await game_files.get_shared_file_info("../pack.bin")
	_check(not invalid_shared.success and not invalid_shared.error.is_empty() and invalid_shared.size == -1, "game.get_shared_file_info rejects invalid paths")
	game_files.free()
	var bare_shared_backend: Node = Backend.new()
	var bare_game_files: Node = GameFiles.new()
	bare_game_files.setup(bare_shared_backend)
	var bare_shared_info: Dictionary = await bare_game_files.get_shared_file_info("pack.bin")
	_check(not bare_shared_info.success and not bare_shared_info.error.is_empty() and bare_shared_info.url == "", "bare backend game.get_shared_file_info fails cleanly")
	bare_game_files.free()
	bare_shared_backend.free()
	ProjectSettings.set_setting("couch_games/mock/shared_files_dir", prev_shared_dir)
	DirAccess.remove_absolute(shared_file_path)
	DirAccess.remove_absolute(test_shared_dir)

	mock.reset_persistence()
	mock.queue_free()
	print("platform_calls_test: " + ("FAILED" if _failed else "OK"))
	quit(1 if _failed else 0)
