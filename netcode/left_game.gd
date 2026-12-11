## Who left the running game but stayed in the room (platform decision 0078).
##
## A player's roster row reads "playing" while their game runs. One that read
## "playing" and now reads anything else but "disconnected" ("lobby",
## "browsing") left the game. Away ("disconnected") is never leaving, and it
## cancels a settle. A row that never read "playing" is arriving, not leaving,
## and reading "playing" again is an arrival. SDK connection contract,
## section 4 rule 3.
##
## The roster doesn't say who is in the running game, so this is read from the
## status word, and the word flickers (platform-dev issue #910). A reloading
## web guest goes playing -> disconnected -> playing -> "lobby" until its game
## has loaded again, which can take a while on a cold cache. So:
## - a row that goes off the game within RELOAD_WINDOW_MS of coming back from
##   "disconnected" is reloading: it counts as left only after RELOAD_SETTLE_MS
##   (the platform's 60 s away limit);
## - any other row that goes off the game left it on purpose: it counts after
##   SETTLE_MS.
##
## CouchConnection and CouchSession each keep one, fed the same rows, so the
## state a game reports and the slots a host keeps agree.
class_name CouchLeftGame
extends RefCounted

const SETTLE_MS := 3000
const RELOAD_WINDOW_MS := 5000
const RELOAD_SETTLE_MS := 60_000
const STATUS_PLAYING := "playing"
const STATUS_DISCONNECTED := "disconnected"

var _played := {}      # user_id -> true once its row read "playing"
var _away := {}        # user_id -> true while its row reads "disconnected"
var _back_at := {}     # user_id -> ms its row last came back from "disconnected"
var _left_at := {}     # user_id -> ms it counts as left, while settling
var _reloading := {}   # user_id -> whether its latest settle is a reload's
var _left := {}        # user_id -> true once it counts as left


## One roster, as {user_id: status} for every row that can leave (not the
## local player). Returns true when who has left changed.
func observe(statuses: Dictionary, now_ms: int) -> bool:
	var changed := false
	for user_id in _played.keys():
		if not statuses.has(user_id):
			# Out of the room: a later row with this id is a fresh arrival.
			_forget(user_id)
			if _left.erase(user_id):
				changed = true
	for user_id in statuses:
		var status := str(statuses[user_id])
		if status == STATUS_DISCONNECTED:
			# Away is never leaving: it cancels a settle.
			_away[user_id] = true
			_left_at.erase(user_id)
			continue
		if _away.erase(user_id):
			_back_at[user_id] = now_ms
		if status == STATUS_PLAYING:
			_played[user_id] = true
			_left_at.erase(user_id)
			if _left.erase(user_id):
				changed = true
		elif status.is_empty():
			pass   # a backend with no game status: not leaving
		elif _played.has(user_id) and not _left.has(user_id) and not _left_at.has(user_id):
			var reloading := _back_at.has(user_id) and now_ms - int(_back_at[user_id]) <= RELOAD_WINDOW_MS
			_left_at[user_id] = now_ms + (RELOAD_SETTLE_MS if reloading else SETTLE_MS)
			_reloading[user_id] = reloading
	return tick(now_ms) or changed


## Settles that have run their time. Returns true when someone now counts as
## left.
func tick(now_ms: int) -> bool:
	var changed := false
	for user_id in _left_at.keys():
		if now_ms >= int(_left_at[user_id]):
			_left_at.erase(user_id)
			_left[user_id] = true
			changed = true
	return changed


func has_left(user_id: String) -> bool:
	return _left.has(user_id)


## The row is settling a deliberate leave: it went off the game, not in the
## reload window, and counts as left once SETTLE_MS has run. False for a
## reload's longer settle. CouchRollbackAdapter reads this when the rollback
## stack fails mid-settle.
func is_settling(user_id: String) -> bool:
	return _left_at.has(user_id) and not bool(_reloading.get(user_id, false))


func _forget(user_id: String) -> void:
	_played.erase(user_id)
	_away.erase(user_id)
	_back_at.erase(user_id)
	_left_at.erase(user_id)
	_reloading.erase(user_id)
