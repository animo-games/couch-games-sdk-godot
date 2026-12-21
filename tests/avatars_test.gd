## Headless test for avatars: avatar_url on roster entries and leaderboard
## members, get_player(), and load_avatar().
##
##   godot --headless --path Project -s res://addons/couch-games-sdk/tests/avatars_test.gd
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
var _server: TCPServer
var _png: PackedByteArray
var _served := 0
var _serving := true
var _flaky_seen := false


## Answers each connection with the PNG, with text for a .txt path, and with
## a 404 the first time a flaky path is asked for.
func _serve() -> void:
	while _serving:
		if _server.is_connection_available():
			var peer := _server.take_connection()
			var request := ""
			while not request.contains("\r\n\r\n"):
				peer.poll()
				var available := peer.get_available_bytes()
				if available > 0:
					request += peer.get_utf8_string(available)
				else:
					await process_frame
			var body := "hello".to_utf8_buffer() if request.contains(".txt") else _png
			var status := "200 OK"
			if request.contains("flaky") and not _flaky_seen:
				_flaky_seen = true
				status = "404 Not Found"
				body = "gone".to_utf8_buffer()
			_served += 1
			peer.put_data(("HTTP/1.1 %s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % [status, body.size()]).to_utf8_buffer())
			peer.put_data(body)
			peer.disconnect_from_host()
		await process_frame


func _init() -> void:
	_run.call_deferred()
	# A download that never ends would hang the run: fail it instead.
	create_timer(60.0, true).timeout.connect(func() -> void:
		print("FAIL the test didn't finish within 60 s")
		quit(1))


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
	var guest_id: String = mock.add_guest("Sam")
	mock.set_guest_avatar(guest_id, AVATAR)
	var guest_entry: Variant = null
	for p in mock.lobby_get_players():
		if p.userId == guest_id:
			guest_entry = p
	_check(guest_entry != null and guest_entry.avatarUrl == AVATAR, "set_guest_avatar gives a fake guest one")
	mock.remove_player(guest_id)
	mock.local_avatar_url = ""
	_check(mock.lobby_get_players()[0].avatarUrl == null, "changing local_avatar_url updates the roster")
	mock.local_avatar_url = AVATAR
	mock.leaderboards = {"coins": {"name": "Coins", "scores": [{"name": "kai", "score": 5}]}}
	await mock.submit_score("coins", 9)
	var read := Response.from_dict(await mock.get_leaderboard("coins", {}))
	_check(read.entries[0].members[0].avatar_url == AVATAR and read.entries[1].members[0].avatar_url == null, "the mock's lines carry the local avatar, seeded ones none")
	mock.signed_in = false
	var signed_out := Response.from_dict(await mock.get_player())
	_check(signed_out.success and signed_out.name == null and signed_out.avatar_url == null and signed_out.profile_username == null, "an anonymous mock player reads as nulls")
	var as_guest := Response.from_dict(await mock.get_leaderboard("coins", {}))
	_check(as_guest.player.members[0].avatar_url == null, "and shows no avatar on a board")
	_check(mock.lobby_get_players()[0].avatarUrl == null, "or on the roster")
	mock.signed_in = true

	# load_avatar() on the autoload, over the mock.
	var sdk: Node = Sdk.new()
	sdk.backend_override = mock
	mock.get_parent().remove_child(mock)
	root.add_child(sdk)
	_check(await sdk.load_avatar("") == null and await sdk.load_avatar(null) == null, "load_avatar answers null for no address")
	_check(await sdk.load_avatar("http://127.0.0.1:9/none.png") == null, "load_avatar answers null when the download fails")
	_check(await sdk.load_avatar("res://icon.png") == null, "load_avatar answers null for an address that isn't http(s)")

	# A PNG and a text file, served from this test.
	var image := Image.create(8, 8, false, Image.FORMAT_RGBA8)
	image.fill(Color(1, 0, 0, 0.5))
	_png = image.save_png_to_buffer()
	_server = TCPServer.new()
	_server.listen(0, "127.0.0.1")
	var base := "http://127.0.0.1:%d" % _server.get_local_port()
	_serve()

	var texture: Texture2D = await sdk.load_avatar(base + "/a.png")
	_check(texture != null and texture.get_width() == 8, "load_avatar decodes a PNG")
	_check(await sdk.load_avatar(base + "/a.png") == texture and _served == 1, "and keeps it by address")
	_check(await sdk.load_avatar(base + "/not-a-png.txt") == null, "load_avatar answers null for a body that isn't a PNG")

	var before := _served
	var both: Array = []
	var first := func() -> void: both.append(await sdk.load_avatar(base + "/b.png"))
	first.call()
	first.call()
	while both.size() < 2:
		await process_frame
	_check(both[0] != null and both[0] == both[1] and _served == before + 1, "calls for an address already downloading share one download")

	paused = true
	var while_paused: Texture2D = await sdk.load_avatar(base + "/c.png")
	paused = false
	_check(while_paused != null, "load_avatar keeps going while the game is paused")

	_check(await sdk.load_avatar(base + "/flaky.png") == null, "load_avatar answers null for an error status")
	_check(await sdk.load_avatar(base + "/flaky.png") != null, "and doesn't keep the failure: asking again downloads")
	await process_frame  # queue_free lands at the end of the frame
	var leftover := sdk.get_children().filter(func(n: Node) -> bool: return n is HTTPRequest)
	_check(leftover.is_empty(), "load_avatar leaves no HTTPRequest behind")
	_serving = false

	print("FAILED" if _failed else "ALL PASSED")
	quit(1 if _failed else 0)
