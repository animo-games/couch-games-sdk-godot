## Headless test for avatars: avatar_url on roster entries and leaderboard
## members, get_player(), and load_avatar().
##
##   godot --headless --path Project -s res://addons/couch-games-sdk/tests/avatars_test.gd
##
## AVATAR_TEST_URL, when set, names a PNG to download (any small PNG served
## over HTTP); without it the successful download is skipped.
##
## Real under test: the mock backend, CouchGamesSDKResponse.from_dict and
## CouchLobbyPlayer on the platform's shapes, and the SDK autoload's
## load_avatar().
extends SceneTree

const MockBackend := preload("res://addons/couch-games-sdk/backends/mock_backend.gd")
const Backend := preload("res://addons/couch-games-sdk/backends/backend.gd")
const Response := preload("res://addons/couch-games-sdk/core/response.gd")
const LobbyPlayer := preload("res://addons/couch-games-sdk/lobby/couch_lobby_player.gd")
const Sdk := preload("res://addons/couch-games-sdk/core/couch_games_sdk.gd")

const AVATAR := "https://images.couchgames.com/cdn-cgi/image/width=128,height=128,fit=cover,format=png/avatars/fox-1a2b3c4d.png"

var _failed := false


func _init() -> void:
	_run.call_deferred()


func _check(ok: bool, what: String) -> void:
	print(("PASS " if ok else "FAIL ") + what)
	if not ok:
		_failed = true


func _run() -> void:
	# The platform's shapes.
	var player := Response.from_dict({"success": true, "name": "Sam", "avatarUrl": AVATAR, "profileUsername": "sam"})
	_check(player.success and player.name == "Sam" and player.avatar_url == AVATAR and player.profile_username == "sam", "get_player fields parse")
	var anonymous := Response.from_dict({"success": true, "name": null, "avatarUrl": null, "profileUsername": null})
	_check(anonymous.success and anonymous.name == null and anonymous.avatar_url == null and anonymous.profile_username == null, "a player without an account reads as nulls")
	var junk := Response.from_dict({"success": true, "name": 3, "avatarUrl": "", "profileUsername": {}})
	_check(junk.name == null and junk.avatar_url == null and junk.profile_username == null, "values the platform never promised read as null")
	var other := Response.from_dict({"success": true, "payload": {}})
	_check(other.name == null and other.avatar_url == null, "other calls leave the player fields null")

	var board := Response.from_dict({"success": true, "entries": [{"rank": 1, "score": 10, "isPlayer": true, "members": [
		{"name": "Sam", "guest": false, "isPlayer": true, "avatarUrl": AVATAR},
		{"name": "Kai", "guest": false, "isPlayer": false, "avatarUrl": null},
		{"name": null, "guest": true, "isPlayer": false},
	]}], "player": {"score": 10, "rank": 1, "ranked": true, "members": [{"name": "Sam", "guest": false, "isPlayer": true, "avatarUrl": AVATAR}]}})
	var members: Array = board.entries[0].members
	_check(members[0].avatar_url == AVATAR and members[1].avatar_url == null and members[2].avatar_url == null, "leaderboard members carry avatar_url, null when absent")
	_check(board.player.members[0].avatar_url == AVATAR, "the player's line carries it too")

	var entry := LobbyPlayer.from_dict({"userId": "m_1", "username": "Sam", "role": "host", "status": "lobby", "avatarUrl": AVATAR})
	_check(entry.avatar_url == AVATAR and entry.to_dict().avatarUrl == AVATAR, "a roster entry carries avatar_url")
	var bare := LobbyPlayer.from_dict({"userId": "m_2", "username": "Kai", "image": "/avatars/x.svg", "avatarUrl": null})
	_check(bare.avatar_url == "" and bare.to_dict().avatarUrl == null, "no avatar reads as empty, and image is ignored")
	var changed := LobbyPlayer.from_dict({"userId": "m_1", "username": "Sam", "role": "host", "status": "lobby"})
	_check(not entry.roster_equals(changed), "a new avatar is a roster change")

	# The bare backend.
	var none: Node = Backend.new()
	var unavailable := Response.from_dict(await none.get_player())
	_check(not unavailable.success and unavailable.error == "Not available" and unavailable.name == null, "a backend without get_player answers Not available")
	none.free()

	# The mock.
	var mock: Node = MockBackend.new()
	root.add_child(mock)
	mock.reset_persistence()
	mock.local_avatar_url = AVATAR
	mock.initialize()
	var me := Response.from_dict(await mock.get_player())
	_check(me.success and me.name == "Player 1" and me.avatar_url == AVATAR and me.profile_username == "player1", "the mock describes its local player")
	_check(mock.lobby_get_players()[0].avatarUrl == AVATAR, "the mock's roster carries the local avatar")
	var guest_id: String = mock.add_guest("Sam", AVATAR)
	var guest_entry: Variant = null
	for p in mock.lobby_get_players():
		if p.userId == guest_id:
			guest_entry = p
	_check(guest_entry != null and guest_entry.avatarUrl == AVATAR, "add_guest takes an avatar")
	mock.remove_player(guest_id)
	mock.leaderboards = {"coins": {"name": "Coins", "scores": [{"name": "kai", "score": 5}]}}
	await mock.submit_score("coins", 9)
	var read := Response.from_dict(await mock.get_leaderboard("coins", {}))
	_check(read.entries[0].members[0].avatar_url == AVATAR and read.entries[1].members[0].avatar_url == null, "the mock's lines carry the local avatar, seeded ones none")
	mock.signed_in = false
	var signed_out := Response.from_dict(await mock.get_player())
	_check(signed_out.success and signed_out.name == null and signed_out.avatar_url == null and signed_out.profile_username == null, "an anonymous mock player reads as nulls")
	var as_guest := Response.from_dict(await mock.get_leaderboard("coins", {}))
	_check(as_guest.player.members[0].avatar_url == null, "and shows no avatar on a board")
	mock.signed_in = true

	# load_avatar() on the autoload, over the mock.
	var sdk: Node = Sdk.new()
	sdk.backend_override = mock
	mock.get_parent().remove_child(mock)
	root.add_child(sdk)
	_check(await sdk.load_avatar("") == null and await sdk.load_avatar(null) == null, "load_avatar answers null for no address")
	_check(await sdk.load_avatar("http://127.0.0.1:9/none.png") == null, "load_avatar answers null when the download fails")
	var url := OS.get_environment("AVATAR_TEST_URL")
	if url.is_empty():
		print("SKIP load_avatar download (no AVATAR_TEST_URL)")
	else:
		var texture: Texture2D = await sdk.load_avatar(url)
		_check(texture != null and texture.get_width() > 0, "load_avatar decodes a PNG")
		_check(await sdk.load_avatar(url) == texture, "and keeps it by address")
		var not_png := url.get_base_dir() + "/not-a-png.txt"
		_check(await sdk.load_avatar(not_png) == null, "load_avatar answers null for a body that isn't a PNG")

	print("FAILED" if _failed else "ALL PASSED")
	quit(1 if _failed else 0)
