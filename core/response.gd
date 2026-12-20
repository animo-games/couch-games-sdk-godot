extends RefCounted
class_name CouchGamesSDKResponse

var success: bool = false
var error: String = ""
var payload: Dictionary = {}
## Array payloads, including list_experiences(). Keeps payload's existing
## Dictionary type intact for games that infer their own types from it.
var payload_array: Array = []
var metadata: Dictionary = {}

## Save writes only. True only when the platform confirmed the blob was stored.
##
## This is the field to branch on after save_game(), NOT `success`. The platform
## reports a refused write as `success: true, persisted: false` by default, so a
## game that trusts `success` alone will believe a save landed when it did not.
## A response that omits the field (an older platform build, or a call the
## platform accepted as a no-op) leaves this false — "did not land" is the
## fail-safe reading.
##
## Meaningless on any verb other than save_game(); it is false there because
## those responses say nothing about a save.
var persisted: bool = false

## True when a save was refused because this session has never read the stored
## save it would have replaced — a joined guest that has not called
## load_save_result(), or a game that booted on an empty save cache that filled
## moments later.
##
## The way out is the same in both cases: call load_save_result(), merge into
## what it returns, and write that back.
var conflict: bool = false

## The stored save's revision as an int, or null when the platform did not
## report one.
##
## Present on a successful save (the revision the write produced, ready to pass
## as `expected_revision` on the next one) and on a refusal the SERVER made. A
## refusal the platform made client-side cannot know a revision, so this stays
## null there — never require it to recover from a conflict.
var current_revision: Variant = null

## list_experiences() and gameplay_completed() only. The player's current streak
## in this game as an int, or null when the platform did not send one (an
## older platform build). 0 for a guest and for a refused completion, and also
## when the streak could not be read just then: 0 is not proof it broke.
var streak: Variant = null

## complete_campaign() only: true when this player had already finished the
## campaign, so this call recorded nothing new.
var already_completed: bool = false

## unlock_achievement() only: true when the player already had it.
var already_unlocked: bool = false

## flush_saves() only: how many saves it sent (0 when none were waiting).
var flushed: int = 0

## request_fullscreen() and exit_fullscreen() only: whether the game is
## fullscreen after the call.
var fullscreen: bool = false

## submit_score() only: the line of the group that played, after the call, as
## {"score": int, "rank": int}, or null when nothing was stored (every refusal,
## a game a `first` board didn't count, and a second player's seat on a shared
## screen).
var entry: Variant = null

## submit_score() only: true when the call changed the line's kept score.
var improved: bool = false

## submit_score() only: false for a line of guests only, whose score is kept
## but not ranked (`entry.rank` is then the place it would take), and for a
## preview score.
var ranked: bool = false

## get_leaderboard() only: {"key", "name", "number", "wins", "standings"}, all
## Strings. Empty on a failed read.
var board: Dictionary = {}

## get_leaderboard() only: the top lines, then the lines around this player's
## best, in rank order, each {"rank": int, "score": int, "is_player": bool,
## "members": Array}. A line is the group that played; `is_player` is true when
## this player is in it. Each member is {"name": String or null for a guest,
## "guest": bool, "is_player": bool, "avatar_url": String or null}: this player
## first, then named members by name, then guests. `avatar_url` is null for a
## guest and for a member who wears no avatar.
var entries: Array = []

## get_leaderboard() only: this player's best line, {"score": int, "rank": int,
## "ranked": bool, "members": Array}, or null when they have none in these
## standings.
var player: Variant = null

## get_leaderboard() only: how many lines are ranked.
var total: int = 0

## get_player() only: the name the player plays under, or null for a player
## without an account.
var name: Variant = null

## get_player() only: the player's avatar, a square 128 px PNG address, or null
## when they wear none or have no account. Load it with CouchGames.load_avatar().
var avatar_url: Variant = null

## get_player() only: the name in their public profile's address
## (https://couchgames.com/u/<profile_username>), or null when they have none.
var profile_username: Variant = null

static func from_dict(response: Dictionary) -> CouchGamesSDKResponse:
	var res = new()
	res.success = response.get("success", false)
	# The platform reports failures in `message`; the mock backend and this
	# SDK's own local failures use `error`. Accept either, or a refusal's
	# explanation would reach games as "Unknown error".
	var error_text: Variant = response.get("error", response.get("message", "Unknown error"))
	res.error = str(error_text) if error_text != null else "Unknown error"

	# Every branch below has to survive a value the platform never promised.
	# This function is the SDK's safety layer, and a runtime error inside a
	# static function aborts it and hands the game a null response object --
	# which is worse than any degraded value it could have returned.
	var payload: Variant = response.get('payload', {})
	if payload is Dictionary:
		res.payload = payload
	elif payload is Array:
		res.payload_array = payload
	elif payload is String and (payload as String).length() > 0:
		# A save blob that is valid JSON but not an object (an array, a bare
		# scalar, "null") parses to something unassignable. Degrade rather than
		# throw.
		var parsed: Variant = JSON.parse_string(payload)
		res.payload = parsed if parsed is Dictionary else {}

	var metadata: Variant = response.get('metadata', {})
	if metadata is Dictionary:
		res.metadata = metadata
	elif metadata is String and (metadata as String).length() > 0:
		var parsed_metadata: Variant = JSON.parse_string(metadata)
		res.metadata = parsed_metadata if parsed_metadata is Dictionary else {}

	# A missing `persisted` means the platform did not confirm a write, so it
	# must read as false rather than inheriting `success`.
	# Type-test before use, the way the revision fields below do. Neither
	# bool(x) nor `x == true` is safe on an arbitrary Variant: the constructor
	# rejects what it does not recognise and cross-type `==` raises "Invalid
	# operands", and either would abort this function and hand the game a null
	# response. A non-boolean here can only mean a response shape the SDK does
	# not understand, and the fail-safe reading of that is "did not land".
	var persisted: Variant = response.get("persisted", false)
	res.persisted = persisted if persisted is bool else false
	var conflict: Variant = response.get("conflict", false)
	res.conflict = conflict if conflict is bool else false
	var revision: Variant = response.get("currentRevision", null)
	# Numbers cross the JS bridge through JSON, so an int arrives as a float.
	res.current_revision = int(revision) if (revision is int or revision is float) else null
	var streak: Variant = response.get("streak", null)
	res.streak = int(streak) if (streak is int or streak is float) else null
	var already_completed: Variant = response.get("alreadyCompleted", false)
	res.already_completed = already_completed if already_completed is bool else false
	var already_unlocked: Variant = response.get("alreadyUnlocked", false)
	res.already_unlocked = already_unlocked if already_unlocked is bool else false
	var flushed: Variant = response.get("flushed", 0)
	res.flushed = int(flushed) if (flushed is int or flushed is float) else 0
	var fullscreen: Variant = response.get("fullscreen", false)
	res.fullscreen = fullscreen if fullscreen is bool else false
	var improved: Variant = response.get("improved", false)
	res.improved = improved if improved is bool else false
	var ranked: Variant = response.get("ranked", false)
	res.ranked = ranked if ranked is bool else false
	var entry: Variant = response.get("entry", null)
	if entry is Dictionary:
		res.entry = {"score": _whole(entry.get("score")), "rank": _whole(entry.get("rank"))}
	var board: Variant = response.get("board", null)
	if board is Dictionary:
		for field in ["key", "name", "number", "wins", "standings"]:
			res.board[field] = str(board.get(field, ""))
	var entries: Variant = response.get("entries", null)
	if entries is Array:
		for row in entries:
			if row is Dictionary:
				var is_player: Variant = row.get("isPlayer", false)
				res.entries.append({
					"rank": _whole(row.get("rank")),
					"score": _whole(row.get("score")),
					"is_player": is_player if is_player is bool else false,
					"members": _members(row.get("members")),
				})
	var player: Variant = response.get("player", null)
	if player is Dictionary:
		var player_ranked: Variant = player.get("ranked", false)
		res.player = {
			"score": _whole(player.get("score")),
			"rank": _whole(player.get("rank")),
			"ranked": player_ranked if player_ranked is bool else false,
			"members": _members(player.get("members")),
		}
	res.total = _whole(response.get("total"))
	res.name = _text(response.get("name"))
	res.avatar_url = _text(response.get("avatarUrl"))
	res.profile_username = _text(response.get("profileUsername"))

	return res


## A line's members as {"name": String or null, "guest": bool, "is_player":
## bool, "avatar_url": String or null}; anything that isn't an Array reads as
## none.
static func _members(value: Variant) -> Array:
	var members: Array = []
	if value is Array:
		for member in value:
			if member is Dictionary:
				var member_name: Variant = member.get("name")
				var guest: Variant = member.get("guest", false)
				var is_player: Variant = member.get("isPlayer", false)
				members.append({
					"name": member_name if member_name is String else null,
					"guest": guest if guest is bool else false,
					"is_player": is_player if is_player is bool else false,
					"avatar_url": _text(member.get("avatarUrl")),
				})
	return members


## Numbers cross the JS bridge as floats; anything else reads as 0.
static func _whole(value: Variant) -> int:
	return int(value) if (value is int or value is float) else 0


## A non-empty String, or null for anything else.
static func _text(value: Variant) -> Variant:
	return value if value is String and not (value as String).is_empty() else null
