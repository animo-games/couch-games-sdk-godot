# One entry in the lobby roster, converted from the platform's LobbyPlayer
# shape ({userId, username, role, status, experienceId?, controllerSlot?,
# ping?, avatarUrl?}) into Godot-idiomatic fields.
class_name CouchLobbyPlayer
extends RefCounted

var user_id: String = ""
var username: String = ""
## "host" | "guest", or "" when the platform names none: a solo launch nobody
## has joined is known (get_me()) but is neither host nor guest.
var role: String = ""
var status: String = "lobby"  # "lobby" | "playing" | "browsing" | "disconnected"
var experience_id: String = ""  # "" when unset
var controller_slot: int = -1  # -1 when unassigned
var ping: int = -1  # -1 when unknown
## The player's avatar, a square 128 px PNG address, or "" when they wear none
## or play without an account: draw their initial then. Turn it into a texture
## with CouchGames.load_avatar().
var avatar_url: String = ""

var is_host: bool:
	get:
		return role == "host"


static func from_dict(d: Dictionary) -> CouchLobbyPlayer:
	var player := CouchLobbyPlayer.new()
	player.user_id = _as_string(d.get("userId"), "")
	player.username = _as_string(d.get("username"), "")
	var named_role := _as_string(d.get("role"), "")
	player.role = named_role if named_role in ["host", "guest"] else ""
	player.status = _as_string(d.get("status"), "lobby")
	player.experience_id = _as_string(d.get("experienceId"), "")
	player.controller_slot = _as_int(d.get("controllerSlot"), -1)
	player.ping = _as_int(d.get("ping"), -1)
	player.avatar_url = _as_string(d.get("avatarUrl"), "")
	return player


func to_dict() -> Dictionary:
	return {
		"userId": user_id,
		"username": username,
		"role": role if not role.is_empty() else null,
		"status": status,
		"experienceId": experience_id if not experience_id.is_empty() else null,
		"controllerSlot": controller_slot if controller_slot >= 0 else null,
		"ping": ping if ping >= 0 else null,
		"avatarUrl": avatar_url if not avatar_url.is_empty() else null,
	}


## Equality for roster-diff purposes. Ping is deliberately excluded so
## heartbeat churn doesn't fire players_changed every update.
func roster_equals(other: CouchLobbyPlayer) -> bool:
	return user_id == other.user_id \
		and username == other.username \
		and role == other.role \
		and status == other.status \
		and experience_id == other.experience_id \
		and controller_slot == other.controller_slot \
		and avatar_url == other.avatar_url


# JSON payloads carry nulls and float-typed numbers, so coerce defensively.
static func _as_string(value: Variant, fallback: String) -> String:
	if value is String or value is StringName:
		return str(value)
	return fallback


static func _as_int(value: Variant, fallback: int) -> int:
	if value is int or value is float:
		return int(value)
	return fallback
