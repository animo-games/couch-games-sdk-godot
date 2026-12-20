# Web backend: bridges to the platform's window.CouchGames global over
# JavaScriptBridge. Only active in web exports running inside the Couch Games
# platform page.
#
# The lobby connection is the PLATFORM's WebSocket, owned by the parent page.
# This backend must never open its own: the server allows one connection per
# userId and would kick the platform's socket (close code 1008).
class_name CouchGamesWebBackend
extends CouchGamesBackend

var _window: JavaScriptObject
var _sdk: JavaScriptObject
var _lobby: JavaScriptObject
var _webrtc: JavaScriptObject

# Persistent JS callbacks MUST be held in member vars: a JavaScriptBridge
# callback is garbage-collected as soon as its Godot-side reference dies.
# (_await_promise's local callbacks are fine, since the coroutine frame polling
# `result.completed` keeps them alive for the promise's lifetime.)
var _on_any_event_cb: JavaScriptObject
var _on_players_changed_cb: JavaScriptObject
var _on_webrtc_signal_cb: JavaScriptObject
var _on_webrtc_peer_joined_cb: JavaScriptObject
var _on_webrtc_peer_left_cb: JavaScriptObject
var _on_webrtc_peer_exists_cb: JavaScriptObject
var _on_webrtc_closed_cb: JavaScriptObject
var _on_webrtc_ice_servers_cb: JavaScriptObject
var _on_webrtc_peers_cb: JavaScriptObject
var _on_play_mode_selected_cb: JavaScriptObject
var _on_fullscreen_change_cb: JavaScriptObject
var _on_settings_change_cb: JavaScriptObject
## Private cancellation generation for the awaited connect promise. The SDK
## coordinator still owns cross-request serialization; this prevents backend
## post-await state from reviving a request canceled by webrtc_disconnect().
var _webrtc_lifecycle := 0
var _webrtc_connecting := false
var _webrtc_joined := false

## Derived once from location.href; see build_root().
var _build_root := ""


## True when this export can reach the platform SDK. False for web exports
## hosted outside the platform (itch.io, a local http server), in which case
## auto selection reports no platform; the mock is explicit only.
static func detect() -> bool:
	if not OS.has_feature("web"):
		return false
	var window := JavaScriptBridge.get_interface("window")
	return window != null and window.CouchGames != null


func is_available() -> bool:
	return _get_sdk() != null


func initialize() -> void:
	_window = JavaScriptBridge.get_interface("window")
	if _window:
		_sdk = _window.CouchGames
	# Before the lobby's checks, which return early: a solo game needs these too.
	_setup_fullscreen_bridge()
	_setup_settings_bridge()
	if _sdk:
		_lobby = _sdk.lobby
	if _lobby == null:
		push_warning("CouchGames SDK: platform lobby bridge not available")
		return
	if _lobby.onAnyEvent == null or _lobby.onPlayersChanged == null:
		push_error(
			"CouchGames SDK: platform lobby bridge is outdated. Deploy a platform "
			+ "build with lobby.onAnyEvent/onPlayersChanged before this game build."
		)
		_lobby = null
		return
	_on_any_event_cb = JavaScriptBridge.create_callback(_on_any_event)
	_on_players_changed_cb = JavaScriptBridge.create_callback(_on_players_changed)
	_lobby.onAnyEvent(_on_any_event_cb)
	# Fires immediately with the current roster on registration.
	_lobby.onPlayersChanged(_on_players_changed_cb)
	_setup_webrtc_bridge()
	_setup_play_mode_bridge()


func _setup_webrtc_bridge() -> void:
	if _sdk:
		_webrtc = _sdk.webrtc
	if _webrtc == null:
		push_warning("CouchGames SDK: platform webrtc bridge not available")
		return
	# onSignalingClosed marks the bridge revision that also made connectSignaling
	# default to the lobby room and use the userId as peerId, which is what the
	# game relies on for peer<->player correlation.
	if _webrtc.onSignalingClosed == null:
		push_error(
			"CouchGames SDK: platform webrtc bridge is outdated. Deploy a platform "
			+ "build with webrtc.onSignalingClosed/userId-peerIds before this game build."
		)
		_webrtc = null
		return
	_on_webrtc_signal_cb = JavaScriptBridge.create_callback(_on_webrtc_signal)
	_on_webrtc_peer_joined_cb = JavaScriptBridge.create_callback(_on_webrtc_peer_joined)
	_on_webrtc_peer_left_cb = JavaScriptBridge.create_callback(_on_webrtc_peer_left)
	_on_webrtc_peer_exists_cb = JavaScriptBridge.create_callback(_on_webrtc_peer_exists)
	_on_webrtc_closed_cb = JavaScriptBridge.create_callback(_on_webrtc_closed)
	_on_webrtc_ice_servers_cb = JavaScriptBridge.create_callback(_on_webrtc_ice_servers)
	_webrtc.onSignal(_on_webrtc_signal_cb)
	_webrtc.onPeerJoined(_on_webrtc_peer_joined_cb)
	_webrtc.onPeerLeft(_on_webrtc_peer_left_cb)
	_webrtc.onPeerExists(_on_webrtc_peer_exists_cb)
	_webrtc.onSignalingClosed(_on_webrtc_closed_cb)
	_webrtc.onIceServers(_on_webrtc_ice_servers_cb)
	# Optional, unlike the probe above: a platform build older than the
	# request-peers snapshot simply never answers, and callers fall back to the
	# presence they accumulated from peer_exists/peer_joined/peer_left.
	if _webrtc.onPeers != null:
		_on_webrtc_peers_cb = JavaScriptBridge.create_callback(_on_webrtc_peers)
		_webrtc.onPeers(_on_webrtc_peers_cb)


func _setup_play_mode_bridge() -> void:
	if _sdk == null or _sdk.onPlayModeSelected == null:
		return
	_on_play_mode_selected_cb = JavaScriptBridge.create_callback(_on_play_mode_selected)
	_sdk.onPlayModeSelected(_on_play_mode_selected_cb)


# Both optional: a platform build without them never calls, and the reads
# answer false.
func _setup_fullscreen_bridge() -> void:
	if _sdk == null or _sdk.onFullscreenChange == null:
		return
	_on_fullscreen_change_cb = JavaScriptBridge.create_callback(_on_fullscreen_change)
	_sdk.onFullscreenChange(_on_fullscreen_change_cb)


func _setup_settings_bridge() -> void:
	if _sdk == null or _sdk.game == null or _sdk.game.addSettingsChangeListener == null:
		return
	_on_settings_change_cb = JavaScriptBridge.create_callback(_on_settings_change)
	_sdk.game.addSettingsChangeListener(_on_settings_change_cb)


# --- Experience files ---

func experience_list_files() -> PackedStringArray:
	var api := _get_experience_api()
	var out := PackedStringArray()
	if not api:
		return out
	var names = api.listFiles()
	if not names:
		return out
	for i in range(int(names.length)):
		out.append(str(names[i]))
	return out


func experience_get_file_url(file_name: String) -> String:
	var api := _get_experience_api()
	if api == null or api.getFileURL == null:
		return ""
	var url = api.getFileURL(file_name)
	return url if url is String else ""


func experience_get_file(file_name: String) -> Dictionary:
	var api := _get_experience_api()
	if not api:
		return {"success": false, "error": "SDK not available"}
	var settled: Dictionary = await _await_promise_settled(api.getFile(file_name))
	if not settled.get("ok", false):
		return {"success": false, "error": _js_error_text(settled.get("value"))}
	# The platform hands back a raw ArrayBuffer here, not the {success, payload}
	# envelope every other verb uses -- and one built by the PARENT realm, so it
	# has to be adopted into this one before the engine will read it.
	var buffer = _adopt_js_buffer(settled.get("value"))
	if buffer == null:
		return {"success": false, "error": "Expected an ArrayBuffer for '%s'" % file_name}
	return {
		"success": true,
		"bytes": JavaScriptBridge.js_buffer_to_packed_byte_array(buffer),
	}


## Re-views a JS buffer through THIS realm's Uint8Array. Null for anything that
## is not buffer-like.
##
## Both `is_js_buffer()` and `js_buffer_to_packed_byte_array()` brand-check with
## `obj instanceof ArrayBuffer`, which is bound to the realm whose constructor
## built the object. The platform hands this frame the PARENT page's SDK by
## reference -- `window.CouchGames` IS the parent's object -- so
## `experience.getFile` resolves with a parent-realm ArrayBuffer. The check
## reports false for it, and the transfer, which repeats the same check, then
## writes no bytes. Symptom: every file fails as "Expected an ArrayBuffer"
## while the network tab shows it downloaded perfectly.
##
## create_object() runs `new window.Uint8Array(value)` in THIS realm, which a
## typed-array constructor accepts from any realm. Going through the
## constructor rather than an eval'd helper keeps this working under a page CSP
## that forbids eval, and leaves nothing behind on window.
func _adopt_js_buffer(value: Variant) -> Variant:
	if not value is JavaScriptObject:
		return null
	# A same-realm buffer already passes; this keeps the whole thing a no-op
	# wherever the realm split does not apply.
	if JavaScriptBridge.is_js_buffer(value):
		return value
	# Duck-typed, because every brand check reachable from here is the same
	# realm-bound one that caused the problem. Without it a non-buffer would
	# construct an empty Uint8Array and be reported as a successful zero-byte
	# read rather than as the error it is.
	if value.byteLength == null:
		return null
	var adopted = JavaScriptBridge.create_object("Uint8Array", value)
	if not JavaScriptBridge.is_js_buffer(adopted):
		return null
	return adopted


func _get_experience_api() -> JavaScriptObject:
	var sdk = _get_sdk()
	if not sdk:
		return null
	# Older platform builds have no experience namespace. Losing files is better
	# reported than crashed on.
	return sdk.experience


func _js_error_text(value: Variant) -> String:
	if value == null:
		return "Unknown error"
	if value is JavaScriptObject:
		var message = value.message
		if message != null:
			return str(message)
	return str(value)


# --- Build files ---

## The directory this build was served from, taken from the running frame's own
## URL. That is the only source: the platform mints each build's path with a
## random suffix (games/<slug>/v73-1a2b3c4d) precisely so it cannot be guessed,
## and the SDK has no other handle on it — get_url() returns the EXPERIENCE url,
## which is a different thing with a rotating id inside it.
func build_root() -> String:
	if not _build_root.is_empty():
		return _build_root
	if _window == null:
		# build_root() is reachable before initialize() (nothing awaits init to
		# call it), so don't depend on that having run.
		_window = JavaScriptBridge.get_interface("window")
	if _window == null:
		return ""

	var href := str(_window.location.href)
	# The play page appends ?cgcap=hook in one capture mode, and a fragment can
	# arrive from anywhere. Neither is part of the path. Fragment first: it sits
	# after the query, and may itself contain a '?'.
	var fragment := href.find("#")
	if fragment != -1:
		href = href.substr(0, fragment)
	var query := href.find("?")
	if query != -1:
		href = href.substr(0, query)

	# Not get_base_dir(): this is a URL, and cutting at the last slash is the
	# whole rule. The guard keeps a pathless URL ("https://host") from being
	# truncated into its own scheme.
	var scheme_end := href.find("://")
	var last_slash := href.rfind("/")
	if scheme_end == -1 or last_slash <= scheme_end + 2:
		push_warning("CouchGames SDK: cannot derive a build root from '%s'" % href)
		return ""
	_build_root = href.substr(0, last_slash)
	return _build_root


# --- Shared game assets ---

## The shared root is supplied by the parent runtime.  It must never be derived
## from build_root(): standalone experiences and normal builds have different
## URL depths, and the root is a launch-scoped capability rather than a sibling
## directory of the exported game.
func shared_root() -> String:
	var api := _get_shared_game_api()
	if api == null or api.getSharedRoot == null:
		return ""
	var root = api.getSharedRoot()
	return str(root) if root != null else ""


## Resolves a logical shared path through the platform's immutable launch
## manifest.  `getSharedFileInfo` is intentionally used instead of the URL-only
## helper: the SHA-256 and byte count make transfer and mounted-pack identities
## independent of mutable launch state.
func resolve_shared_file(relative_path: String) -> Dictionary:
	if CouchGameFiles.canonical_shared_path(relative_path) != relative_path:
		return _shared_failure("Invalid shared logical path '%s'" % relative_path)
	var api := _get_shared_game_api()
	if api == null or api.getSharedRoot == null or api.getSharedFileInfo == null:
		return _shared_failure(
			"Shared assets require a newer Couch Games platform SDK "
			+ "(game.getSharedRoot and game.getSharedFileInfo are unavailable)")

	var root_value = api.getSharedRoot()
	if root_value == null or str(root_value).is_empty():
		return _shared_failure("Shared assets are unavailable for this launch")
	var root := _normalize_shared_root(str(root_value))
	if not (root.begins_with("https://") or root.begins_with("http://")):
		return _shared_failure("Platform returned an invalid shared-assets root")

	var settled: Dictionary = await _await_promise_settled(api.getSharedFileInfo(relative_path))
	if not settled.get("ok", false):
		return _shared_failure(_js_error_text(settled.get("value")))
	var info := _js_to_dict(settled.get("value"))
	var url := str(info.get("url", ""))
	var sha256 := str(info.get("sha256", ""))
	var size_value = info.get("size", -1)
	if typeof(size_value) != TYPE_INT and typeof(size_value) != TYPE_FLOAT:
		return _shared_failure("Platform returned an invalid shared-file size")
	var size := float(size_value)
	if url.is_empty() or not url.begins_with(root + "/"):
		return _shared_failure("Platform returned a shared URL outside the current root")
	if not _is_sha256(sha256):
		return _shared_failure("Platform returned an invalid shared-file SHA-256")
	if size < 0.0 or size != floor(size):
		return _shared_failure("Platform returned an invalid shared-file size")

	return {
		"success": true,
		"error": "",
		"root_identity": _sha256_hex(root.to_utf8_buffer()),
		"file_identity": "%s\n%s" % [relative_path, sha256],
		"url": url,
		"sha256": sha256,
		"size": int(size),
		"local_path": "",
	}


func _get_shared_game_api() -> JavaScriptObject:
	var sdk := _get_sdk()
	if sdk == null:
		return null
	return sdk.game


static func _normalize_shared_root(root: String) -> String:
	var normalized := root
	while normalized.ends_with("/"):
		normalized = normalized.substr(0, normalized.length() - 1)
	return normalized


static func _is_sha256(value: String) -> bool:
	if value.length() != 64:
		return false
	for i in value.length():
		if "0123456789abcdef".find(value.substr(i, 1)) == -1:
			return false
	return true


static func _sha256_hex(bytes: PackedByteArray) -> String:
	var context := HashingContext.new()
	context.start(HashingContext.HASH_SHA256)
	if not bytes.is_empty():
		context.update(bytes)
	return context.finish().hex_encode()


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


func _get_sdk() -> JavaScriptObject:
	if not _sdk:
		if not _window:
			_window = JavaScriptBridge.get_interface("window")
		if _window:
			_sdk = _window.CouchGames
	return _sdk


# --- Classic SDK verbs ---

func save_game(
	save_data: Dictionary,
	progress: float,
	expected_revision: Variant = null,
	on_conflict: String = "",
) -> Dictionary:
	var sdk = _get_sdk()
	if not sdk:
		push_error("CouchGames SDK: Not available")
		return {"success": false, "error": "SDK not available", "persisted": false}
	var promise
	if expected_revision == null and on_conflict.is_empty():
		# The two-argument call, byte for byte as before. A game that has not
		# opted in must not start sending an options object to a platform build
		# that predates one.
		promise = sdk.saveGame(_dict_to_js(save_data), progress)
	else:
		var options := {}
		if expected_revision != null:
			options["expectedRevision"] = expected_revision
		if not on_conflict.is_empty():
			options["onConflict"] = on_conflict
		promise = sdk.saveGame(_dict_to_js(save_data), progress, _dict_to_js(options))
	return _js_to_dict(await _await_promise(promise))


func load_latest_save() -> Dictionary:
	var sdk = _get_sdk()
	if not sdk:
		return {"success": false, "error": "SDK not available"}
	# The SDK returns the save data string or null.
	#
	# The null is ambiguous — no save, session not started, or a joined guest's
	# save withheld — and reporting it as an empty success is what lets a game
	# mistake it for a new player. It stays that way ON PURPOSE. This call is a
	# synchronous read of a cache the platform already handed us; routing it
	# through loadSaveResult() would tell the platform this game read a save it
	# then discarded, disarming the very guards that stop a blind overwrite.
	# Use load_save_result() to decide whether this is a new player.
	var data = sdk.loadLatestSave()
	if data == null:
		return {"success": true, "payload": {}}
	return {"success": true, "payload": data}


func load_save_result() -> Dictionary:
	var sdk = _get_sdk()
	if not sdk:
		return _load_result_unavailable("SDK not available")
	# A game build can outlive the platform build it was compiled against, and
	# the reverse. Missing means this page predates loadSaveResult.
	if sdk.loadSaveResult == null:
		return _load_result_unavailable(
			"This platform build does not support loadSaveResult"
		)
	var settled := await _await_promise_settled(sdk.loadSaveResult())
	if not settled.ok:
		return _load_result_unavailable(_js_error_text(settled.get("value")))
	# An unrecognised or missing status is normalised to "unavailable" by
	# CouchGamesSaveLoadResult.from_dict, so a malformed answer cannot reach a
	# game as "this player is new".
	return _js_to_dict(settled.value)


func _load_result_unavailable(message: String) -> Dictionary:
	return {
		"status": CouchGamesSaveLoadResult.STATUS_UNAVAILABLE,
		"message": message,
		"hostAuthoritative": false,
	}



func gameplay_start() -> Dictionary:
	var sdk = _get_sdk()
	if not sdk:
		return {"success": false, "error": "SDK not available"}
	return _js_to_dict(await _await_promise(sdk.gameplayStart()))


func gameplay_end() -> Dictionary:
	var sdk = _get_sdk()
	if not sdk:
		return {"success": false, "error": "SDK not available"}
	return _js_to_dict(await _await_promise(sdk.gameplayEnd()))


func gameplay_completed() -> Dictionary:
	var sdk = _get_sdk()
	if not sdk:
		return {"success": false, "error": "SDK not available"}
	return _js_to_dict(await _await_promise(sdk.gameplayComplete()))


func flush_saves() -> Dictionary:
	var sdk = _get_sdk()
	if not sdk:
		return {"success": false, "error": "SDK not available", "persisted": false}
	if sdk.flushSaves == null:
		return {"success": false, "error": "This platform build does not support flushSaves", "persisted": false}
	return _js_to_dict(await _await_promise(sdk.flushSaves()))


func complete_campaign() -> Dictionary:
	var sdk = _get_sdk()
	if not sdk:
		return {"success": false, "error": "SDK not available"}
	if sdk.completeCampaign == null:
		return {"success": false, "error": "This platform build does not support completeCampaign"}
	return _js_to_dict(await _await_promise(sdk.completeCampaign()))


func delete_game_metadata(category: String, key: String) -> Dictionary:
	var sdk = _get_sdk()
	if not sdk:
		return {"success": false, "error": "SDK not available"}
	return _js_to_dict(await _await_promise(sdk.deleteGameMetadata(category, key)))


func clear_game_metadata() -> Dictionary:
	var sdk = _get_sdk()
	if not sdk:
		return {"success": false, "error": "SDK not available"}
	return _js_to_dict(await _await_promise(sdk.clearGameMetadata()))


func track(event_name: String, properties: Dictionary) -> void:
	var sdk = _get_sdk()
	if not sdk or sdk.track == null:
		return
	# The platform never throws here; an empty Dictionary is "no properties".
	sdk.track(event_name, _dict_to_js(properties) if not properties.is_empty() else null)


func flush_telemetry() -> void:
	var sdk = _get_sdk()
	if not sdk or sdk.flush == null:
		return
	await _await_promise_settled(sdk.flush())


func get_experience_data() -> Dictionary:
	var sdk = _get_sdk()
	if not sdk:
		return {"success": false, "error": "SDK not available"}
	return _js_to_dict(await _await_promise(sdk.getExperienceData()))


func list_experiences() -> Dictionary:
	var sdk = _get_sdk()
	if not sdk:
		return {"success": false, "error": "SDK not available"}
	return _js_to_dict(await _await_promise(sdk.listExperiences()))


func open_experience(experience_id: String) -> Dictionary:
	var sdk = _get_sdk()
	if not sdk:
		return {"success": false, "error": "SDK not available"}
	return _js_to_dict(await _await_promise(sdk.openExperience(experience_id)))


func get_experience_date() -> Variant:
	var sdk = _get_sdk()
	if sdk:
		return sdk.getExperienceDate()
	return null


func get_game_metadata() -> Dictionary:
	var sdk = _get_sdk()
	if not sdk:
		return {"success": false, "error": "SDK not available"}
	return _js_to_dict(sdk.getGameMetadata())


func set_game_metadata(category: String, key: String, value: Variant) -> Dictionary:
	var sdk = _get_sdk()
	if not sdk:
		return {"success": false, "error": "SDK not available"}
	return _js_to_dict(await _await_promise(sdk.setGameMetadata(category, key, value)))


func get_shared_metadata() -> Dictionary:
	var sdk = _get_sdk()
	if not sdk:
		return {"success": false, "error": "SDK not available"}
	if sdk.getSharedMetadata == null:
		return {"success": false, "error": "This platform build does not support getSharedMetadata"}
	return _js_to_dict(await _await_promise(sdk.getSharedMetadata()))


func set_shared_metadata(category: String, key: String, value: Variant) -> Dictionary:
	var sdk = _get_sdk()
	if not sdk:
		return {"success": false, "error": "SDK not available"}
	if sdk.setSharedMetadata == null:
		return {"success": false, "error": "This platform build does not support setSharedMetadata"}
	return _js_to_dict(await _await_promise(sdk.setSharedMetadata(category, key, _variant_to_js(value))))


func delete_shared_metadata(category: String, key: String) -> Dictionary:
	var sdk = _get_sdk()
	if not sdk:
		return {"success": false, "error": "SDK not available"}
	if sdk.deleteSharedMetadata == null:
		return {"success": false, "error": "This platform build does not support deleteSharedMetadata"}
	return _js_to_dict(await _await_promise(sdk.deleteSharedMetadata(category, key)))


func unlock_achievement(key: String) -> Dictionary:
	var sdk = _get_sdk()
	if not sdk:
		return {"success": false, "error": "SDK not available"}
	return _js_to_dict(await _await_promise(sdk.unlockAchievement(key)))


func get_achievements() -> Dictionary:
	var sdk = _get_sdk()
	if not sdk:
		return {"success": false, "error": "SDK not available"}
	return _js_to_dict(await _await_promise(sdk.getAchievements()))


func get_session_stats() -> Dictionary:
	var sdk = _get_sdk()
	if not sdk:
		return {"success": false, "error": "SDK not available"}
	return _js_to_dict(await _await_promise(sdk.getSessionStats()))


# --- Lobby ---

func lobby_is_available() -> bool:
	return _lobby != null


func lobby_get_current_game() -> Dictionary:
	if _lobby == null:
		return {}
	return _js_to_dict(_lobby.getCurrentGame())


func lobby_get_players() -> Array:
	if _lobby == null:
		return []
	var players = _js_to_variant(_lobby.getLobbyPlayers())
	return players if players is Array else []


func lobby_get_me() -> Dictionary:
	if _lobby == null:
		return {}
	return _js_to_dict(_lobby.getMe())


func lobby_send_event(event: String, data: Variant, target: Dictionary) -> void:
	if _lobby == null:
		push_warning("CouchGames SDK: lobby not available; event '%s' dropped" % event)
		return
	if target.is_empty():
		_lobby.sendEvent(event, _variant_to_js(data), null)
	else:
		_lobby.sendEvent(event, _variant_to_js(data), _dict_to_js(target))


func _on_any_event(args: Array) -> void:
	# args: [event: String, data: any, senderUserId: String]
	if args.is_empty():
		return
	var event := str(args[0])
	var data: Variant = _js_to_variant(args[1]) if args.size() >= 2 else null
	var sender := ""
	if args.size() >= 3 and args[2] != null:
		sender = str(args[2])
	lobby_event_received.emit(event, data, sender)


func _on_players_changed(args: Array) -> void:
	if args.is_empty():
		return
	var players = _js_to_variant(args[0])
	if players is Array:
		lobby_players_updated.emit(players)


# --- WebRTC signaling ---

func webrtc_is_available() -> bool:
	return _webrtc != null


func webrtc_connect_signaling(room_id: String) -> Dictionary:
	if _webrtc == null:
		return {"success": false, "error": "WebRTC bridge not available"}
	_webrtc_lifecycle += 1
	var token := _webrtc_lifecycle
	_webrtc_connecting = true
	var promise: JavaScriptObject
	if room_id.is_empty():
		# No argument: the platform defaults to the active lobby's room.
		promise = _webrtc.connectSignaling()
	else:
		promise = _webrtc.connectSignaling(room_id)
	var result := _js_to_dict(await _await_promise(promise))
	if token != _webrtc_lifecycle:
		# Return the physical result unchanged. CouchWebRTC still owns this old
		# attempt's serialized slot and will dispose a late successful socket before
		# allowing a replacement to start. Disconnecting here too could consume the
		# only close callback and make the coordinator wait for an acknowledgement
		# that has already happened.
		return result
	_webrtc_connecting = false
	_webrtc_joined = result.get("success", false)
	return result


func webrtc_send_signal(target_peer_id: String, data: Variant) -> void:
	if _webrtc == null:
		push_warning("CouchGames SDK: webrtc bridge not available; signal dropped")
		return
	_webrtc.sendSignal(target_peer_id, _variant_to_js(data))


func webrtc_request_ice_servers() -> void:
	if _webrtc != null:
		_webrtc.requestIceServers()


func webrtc_request_peers() -> void:
	if _webrtc != null and _webrtc.requestPeers != null:
		_webrtc.requestPeers()


func webrtc_disconnect() -> void:
	# disconnectSignaling, not disconnect: a JS method named "disconnect" is
	# unreachable through JavaScriptObject (shadowed by Object.disconnect).
	_webrtc_lifecycle += 1
	_webrtc_connecting = false
	_webrtc_joined = false
	if _webrtc != null:
		_webrtc.disconnectSignaling()


func _on_webrtc_signal(args: Array) -> void:
	# args: [senderPeerId: String, data: Variant (object; JSON string on older platform builds)]
	if args.size() < 2:
		return
	var data: Variant = _js_to_variant(args[1])
	if data is String:
		data = JSON.parse_string(data)
	webrtc_signal_received.emit(str(args[0]), data)


func _on_webrtc_peer_joined(args: Array) -> void:
	if not args.is_empty():
		webrtc_peer_joined.emit(str(args[0]))


func _on_webrtc_peer_left(args: Array) -> void:
	if not args.is_empty():
		webrtc_peer_left.emit(str(args[0]))


func _on_webrtc_peer_exists(args: Array) -> void:
	if not args.is_empty():
		webrtc_peer_exists.emit(str(args[0]))


func _on_webrtc_closed(args: Array) -> void:
	_webrtc_connecting = false
	_webrtc_joined = false
	var room := str(args[0]) if not args.is_empty() else ""
	webrtc_signaling_closed.emit(room)


func _on_webrtc_ice_servers(args: Array) -> void:
	if args.is_empty():
		return
	var servers = _js_to_variant(args[0])
	if servers is Array:
		webrtc_ice_servers_updated.emit(servers)


func _on_webrtc_peers(args: Array) -> void:
	if args.is_empty():
		return
	var peers = _js_to_variant(args[0])
	if peers is Array:
		webrtc_peers_updated.emit(peers)


# --- Fullscreen and settings ---

func request_fullscreen() -> Dictionary:
	var sdk = _get_sdk()
	if sdk == null or sdk.requestFullscreen == null:
		return _fullscreen_not_available()
	# The call reaches the browser before this awaits, inside the player's
	# input, which is all the browser allows fullscreen in (decision 0083).
	return _js_to_dict(await _await_promise(sdk.requestFullscreen()))


func exit_fullscreen() -> Dictionary:
	var sdk = _get_sdk()
	if sdk == null or sdk.exitFullscreen == null:
		return _fullscreen_not_available()
	return _js_to_dict(await _await_promise(sdk.exitFullscreen()))


func is_fullscreen() -> bool:
	var sdk = _get_sdk()
	if sdk == null or sdk.isFullscreen == null:
		return false
	var answer: Variant = sdk.isFullscreen()
	return answer is bool and answer


func can_toggle_fullscreen() -> bool:
	var sdk = _get_sdk()
	if sdk == null or sdk.canToggleFullscreen == null:
		return false
	var answer: Variant = sdk.canToggleFullscreen()
	return answer is bool and answer


func get_settings() -> Dictionary:
	var sdk = _get_sdk()
	if sdk == null or sdk.game == null:
		return _settings_from(null)
	return _settings_from(_js_to_variant(sdk.game.settings))


# --- Leaderboards ---
#
# On window.CouchGames only (decision 0090); a platform build without them
# answers Not available. The platform's calls never throw.

func submit_score(board: String, score: int) -> Dictionary:
	var sdk = _get_sdk()
	if sdk == null or sdk.submitScore == null:
		return super.submit_score(board, score)
	return _js_to_dict(await _await_promise(sdk.submitScore(board, score)))


func get_leaderboard(board: String, options: Dictionary) -> Dictionary:
	var sdk = _get_sdk()
	if sdk == null or sdk.getLeaderboard == null:
		return super.get_leaderboard(board, options)
	# No options object when the game passed none: the platform's defaults apply.
	if options.is_empty():
		return _js_to_dict(await _await_promise(sdk.getLeaderboard(board)))
	return _js_to_dict(await _await_promise(sdk.getLeaderboard(board, _dict_to_js(options))))


func request_sign_in() -> Dictionary:
	var sdk = _get_sdk()
	if sdk == null or sdk.requestSignIn == null:
		return super.request_sign_in()
	return _js_to_dict(await _await_promise(sdk.requestSignIn()))


func get_player() -> Dictionary:
	var sdk = _get_sdk()
	if sdk == null or sdk.getPlayer == null:
		return super.get_player()
	return _js_to_dict(await _await_promise(sdk.getPlayer()))


func _on_fullscreen_change(args: Array) -> void:
	fullscreen_changed.emit(args.size() > 0 and args[0] is bool and args[0])


func _on_settings_change(args: Array) -> void:
	settings_changed.emit(_settings_from(_js_to_variant(args[0]) if args.size() > 0 else null))


# --- Play mode ---

func multiplayer_get_play_mode() -> String:
	var sdk = _get_sdk()
	if sdk == null or sdk.getPlayMode == null:
		return ""
	var mode = sdk.getPlayMode()
	return str(mode) if mode != null else ""


func multiplayer_get_share_code() -> String:
	var sdk = _get_sdk()
	if sdk == null or sdk.getShareCode == null:
		return ""
	var code = sdk.getShareCode()
	return str(code) if code != null else ""


func multiplayer_is_joining() -> bool:
	var sdk = _get_sdk()
	if sdk == null or sdk.isJoining == null:
		return false
	return bool(sdk.isJoining())


func _on_play_mode_selected(args: Array) -> void:
	var mode := str(args[0]) if args.size() > 0 and args[0] != null else ""
	var code := str(args[1]) if args.size() > 1 and args[1] != null else ""
	play_mode_selected.emit(mode, code)


# --- Awaiting JS promises ---

func _await_promise(promise: JavaScriptObject) -> Variant:
	if not promise:
		return null

	var result = {"completed": false, "data": null}

	var on_success = JavaScriptBridge.create_callback(func(args):
		result.data = args[0]
		result.completed = true
	)
	var on_error = JavaScriptBridge.create_callback(func(args):
		result.data = args[0]
		result.completed = true
	)

	promise.then(on_success).catch(on_error)

	while not result.completed:
		await get_tree().process_frame

	return result.data


## Like _await_promise, but reports WHICH way the promise settled. The classic
## verbs resolve to a {success, error} envelope so they can ignore the
## difference; `experience.getFile` resolves to a bare ArrayBuffer and signals
## failure by rejecting, so for it the difference is the whole message.
## Returns {ok: bool, value: Variant}.
func _await_promise_settled(promise: JavaScriptObject) -> Dictionary:
	if not promise:
		return {"ok": false, "value": "No promise returned"}

	var result = {"completed": false, "ok": false, "value": null}

	var on_success = JavaScriptBridge.create_callback(func(args):
		result.value = args[0]
		result.ok = true
		result.completed = true
	)
	var on_error = JavaScriptBridge.create_callback(func(args):
		result.value = args[0]
		result.ok = false
		result.completed = true
	)

	promise.then(on_success).catch(on_error)

	while not result.completed:
		await get_tree().process_frame

	return {"ok": result.ok, "value": result.value}


# --- Data conversion helpers ---

func _dict_to_js(dict: Dictionary) -> JavaScriptObject:
	var js_obj = JavaScriptBridge.create_object("Object")
	for key in dict.keys():
		var value = dict[key]
		if value is Dictionary:
			js_obj[key] = _dict_to_js(value)
		elif value is Array:
			js_obj[key] = _array_to_js(value)
		else:
			js_obj[key] = value
	return js_obj


func _array_to_js(arr: Array) -> JavaScriptObject:
	var js_arr = JavaScriptBridge.create_object("Array")
	for i in range(arr.size()):
		var value = arr[i]
		if value is Dictionary:
			js_arr[i] = _dict_to_js(value)
		elif value is Array:
			js_arr[i] = _array_to_js(value)
		else:
			js_arr[i] = value
	return js_arr


func _variant_to_js(value: Variant) -> Variant:
	if value is Dictionary:
		return _dict_to_js(value)
	if value is Array:
		return _array_to_js(value)
	return value


func _js_to_variant(js_value: Variant) -> Variant:
	# Scalars cross the bridge as native Variants; only JS objects and arrays
	# need the JSON round-trip. That round-trip is also what makes JSON's usual
	# type degradation (ints arriving as floats) consistent everywhere.
	if typeof(js_value) != TYPE_OBJECT:
		return js_value
	var json = JavaScriptBridge.get_interface("JSON")
	var stringified = json.stringify(js_value)
	if stringified == null:
		return null
	return JSON.parse_string(stringified)


func _js_to_dict(js_obj: Variant) -> Dictionary:
	var parsed = _js_to_variant(js_obj)
	return parsed if parsed is Dictionary else {}
