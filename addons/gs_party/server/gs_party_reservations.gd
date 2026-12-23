class_name GSPartyReservations
extends Node

## A game server keeping the promise the website made when a party booked it.
##
## [b]Until this, nothing kept it.[/b] website-city lets a party book a server for an
## evening, privately if the owner allows — and no integration route ever told the game
## server, so a "private" booking admitted anybody who found the address. This node is the
## server's half: it learns the booking (from the backbone, from a local hub, or from the
## owner at the console), and it answers the admission question GameSpice Server already asks.
##
## [b]It admits through [code]gs_ban_source[/code], chained.[/b] That is the seam GameSpice Server
## consults on every join, and GameSpice Moderation and GameSpice Server Security's ban feeds already
## share it by chaining. This does the same — whatever was registered before is kept and
## asked as well — so installing parties does not quietly switch off anybody's bans. The
## trap in that seam is ordering: the previous holder is captured BEFORE registering, or
## this node finds itself and every admission recurses until the stack gives out.
##
## [b]Two shapes, as on the site.[/b] A private booking admits the party and nobody else.
## A public one leaves the server open but [i]holds seats[/i] for members who have not
## arrived yet, for [member GSPartyConfig.seat_hold_sec] — the join-together window.
## Without that, eight friends who booked a server lose it to whoever connects in the
## thirty seconds it takes them all to load a map, which is the exact failure the site's
## own reservation rules say the feature exists to prevent.
##
## [b]The address-only pass is not judged.[/b] GameSpice Server asks twice: once with an address,
## before anybody has said who they are, and once with both. A booking is about people, so
## the first pass is always admitted here and the second is where the decision is.
##
## [b]A member is recognised by uid, never by name.[/b] A session's uid is
## [code]backbone:<user id>[/code] after GameSpice Auth, and the party's roster carries user ids.
## A display name can be chosen by anybody; matching on it would let a stranger in by
## calling themselves the host.

const CHANNEL := "party.reserve"
const SERVICE := &"gs_party_reservations"

## The seam GameSpice Server asks. GameSpice Moderation and GameSpice Server Security publish the same name.
const BAN_SOURCE := &"gs_ban_source"

## Starts the id of a booking made here with [method book], which the site knows nothing about.
const LOCAL_PREFIX := "local-"

signal reservation_started(reservation: GSPartyReservation, party: GSParty)
signal reservation_ending(reservation: GSPartyReservation, seconds_left: int)
## [param reason]: "expired", "released", "empty", "cancelled".
signal reservation_ended(reservation: GSPartyReservation, reason: String)
signal admission_refused(uid: String, reason: String)

@export var config: GSPartyConfig = null

## This server's terms, for bookings made here rather than on the website.
@export var policy: GSPartyReservePolicy = null

## Also consult whatever held [code]gs_ban_source[/code] before this node. Off replaces the
## ban list's enforcement rather than adding to it, which is almost never what anybody wants.
@export var chain_previous: bool = true

## This server's id on the backbone, for bookings made through a hub.
@export var server_id: int = 0

## [code]func() -> Vector2i[/code]: occupied seats and the maximum. Needed for a public
## booking to hold seats; without it a public booking holds none.
var seats_fn: Callable = Callable()

## [code]func(uid: String) -> bool[/code]: people admitted to a private booking regardless,
## usually admins with the reservation flag. An owner locked out of their own server by a
## party is a support ticket.
var bypass_fn: Callable = Callable()

## [code]func() -> GSResult[/code] (awaited): the booking now, as [code]{reservation, party}[/code]
## or null. See [method use_backbone] and [method use_hub].
var fetch_fn: Callable = Callable()

## [code]func(reservation_id: String) -> GSResult[/code] (awaited): tells whoever keeps the bookings that
## this server gave one up early, so the party may book again. Never called for a booking made here.
var release_fn: Callable = Callable()

## Unix seconds. The suite replaces it.
var now_fn: Callable = func() -> int: return int(Time.get_unix_time_from_system())

var previous_source: Object = null

## The booking in force, or null.
var current: GSPartyReservation = null

## The party it is for, as last fetched.
var party: GSParty = null

## Everybody here now by uid, member or not: a booking can start with its party already on
## the server, and nobody arrives a second time.
var _here: Dictionary = {}
var _warned: bool = false
var _empty_since: int = 0
var _since_sync: float = 0.0
var _since_tick: float = 0.0
var _refusals: int = 0

## The booking this server gave up before its end. Whoever keeps the bookings still calls it
## active, so without this the next [method sync] would put it back.
var _given_up_id: String = ""


func _ready() -> void:
	if Engine.is_editor_hint():
		return
	if config == null:
		config = GSPartyConfig.new()
	if policy == null:
		policy = GSPartyReservePolicy.new()

	var existing := GSRegistry.get_service(BAN_SOURCE)
	if chain_previous and existing != null and existing != self and is_instance_valid(existing) \
			and existing.has_method("check_admission"):
		previous_source = existing
		GSLog.info(CHANNEL, "chaining to the ban source that was already registered", {"was": existing.get_class()})

	GSRegistry.register(SERVICE, self)
	GSRegistry.register(BAN_SOURCE, self)


func _exit_tree() -> void:
	GSRegistry.unregister_instance(SERVICE, self)
	GSRegistry.unregister_instance(BAN_SOURCE, self)
	# Hand the seam back rather than leaving it empty, so removing parties at runtime does
	# not also remove the bans.
	if previous_source != null and is_instance_valid(previous_source):
		GSRegistry.register(BAN_SOURCE, previous_source)


func _process(delta: float) -> void:
	_since_tick += delta
	_since_sync += delta
	if _since_tick >= 1.0:
		_since_tick = 0.0
		tick()
	if fetch_fn.is_valid() and _since_sync >= config.reservation_sync_sec:
		_since_sync = 0.0
		sync()


# --- The seam GameSpice Server asks ------------------------------------------------

func check_admission(uid: String, address: String) -> GSResult:
	var mine := judge(uid)
	if not mine.ok:
		_refusals += 1
		admission_refused.emit(uid, mine.error.message)
		GSLog.info(CHANNEL, "refused by a party booking", {"uid": uid, "reason": mine.error.detail})
		return mine
	if previous_source != null and is_instance_valid(previous_source):
		var chained: Variant = previous_source.call("check_admission", uid, address)
		if chained is GSResult:
			return chained as GSResult
	return GSResult.success(true)


## The booking's answer alone, without the chain.
func judge(uid: String) -> GSResult:
	var now := _now()
	if current == null or not current.is_active_at(now):
		return GSResult.success(true)
	if uid.strip_edges() == "":
		return GSResult.success(true)
	if is_member(uid):
		return GSResult.success(true)
	if bypass_fn.is_valid() and bool(bypass_fn.call(uid)):
		return GSResult.success(true)

	if current.is_private:
		return GSResult.fail(
			GSError.CODE_FORBIDDEN,
			"This server is booked for a private party until %s UTC." % _clock(current.ends_at),
			"party.reserve.private"
		)

	var owed := seats_owed(now)
	if owed > 0 and seats_fn.is_valid():
		var seats: Vector2i = seats_fn.call()
		var free := seats.y - seats.x
		if free <= owed:
			return GSResult.fail(
				GSError.CODE_CONFLICT,
				"The last seats are held for a party that is on its way. Try again in a few minutes.",
				"party.reserve.held"
			)
	return GSResult.success(true)


func is_member(uid: String) -> bool:
	return party != null and party.server_uids().has(uid)


## Seats still held for members who have not arrived, or 0 once the hold window is over.
func seats_owed(now: int) -> int:
	if current == null or current.is_private or party == null:
		return 0
	if now >= current.starts_at + int(config.seat_hold_sec):
		return 0
	var owed := 0
	for uid in party.server_uids():
		if not _here.has(uid):
			owed += 1
	return owed


# --- What the game tells it --------------------------------------------------

## A session was admitted. The game calls this from its join handler, for everybody and
## whether or not a booking is in force.
func note_arrival(uid: String) -> void:
	_here[uid] = true
	if is_member(uid):
		_empty_since = 0


## A session left. Only the last member going starts the abandoned clock: a stranger leaving
## says nothing about a party that is still on its way.
func note_departure(uid: String) -> void:
	var was_here := _here.erase(uid)
	if was_here and is_member(uid) and arrived_count() == 0 and _empty_since == 0:
		_empty_since = _now()


## Members of the booked party who are here.
func arrived_count() -> int:
	if party == null:
		return 0
	var count := 0
	for uid in party.server_uids():
		if _here.has(uid):
			count += 1
	return count


# --- Where bookings come from ------------------------------------------------

## Books this server for [param p] here, under [member policy]. For a LAN, or an owner at
## the console; a website booking arrives through [method sync] instead.
func book(p: GSParty, minutes: int, want_private: bool) -> GSResult:
	var now := _now()
	var humans := 0
	if seats_fn.is_valid():
		humans = (seats_fn.call() as Vector2i).x
	var held: GSPartyReservation = current if current != null and current.is_active_at(now) else null
	var offered := policy.offer(now, p.id, humans, held)
	var granted := policy.grant(now, minutes, want_private, offered)
	if not granted.ok:
		return granted
	var g: Dictionary = granted.value
	var r := GSPartyReservation.new()
	r.id = LOCAL_PREFIX + str(now)
	r.server_id = server_id
	r.party_id = p.id
	r.is_private = bool(g["private"])
	r.starts_at = int(g["starts_at"])
	r.ends_at = int(g["ends_at"])
	r.status = GSPartyReservation.Status.ACTIVE
	apply(r, p)
	return GSResult.success(r)


## Puts a booking in force, or with null lifts the one in force.
func apply(r: GSPartyReservation, p: GSParty) -> void:
	var now := _now()
	if r == null or not r.is_active_at(now):
		if current != null:
			_end("released")
		return
	var is_new := current == null or current.id != r.id
	current = r
	party = p
	if is_new:
		_warned = false
		_empty_since = 0
		GSLog.info(CHANNEL, "booked for a party", {
			"party": r.party_id, "private": r.is_private, "until": _clock(r.ends_at),
		})
		reservation_started.emit(r, p)


## Asks [member fetch_fn] for the booking now and applies it.
func sync() -> GSResult:
	if not fetch_fn.is_valid():
		return GSResult.fail(GSError.CODE_STATE, "nowhere to fetch bookings from")
	var res: Variant = await fetch_fn.call()
	if not (res is GSResult):
		return GSResult.fail(GSError.CODE_INTERNAL, "fetch_fn did not return a GSResult")
	var got: GSResult = res
	if not got.ok:
		# Keep the booking we have. A backbone outage must not open a private server.
		return got
	if got.value == null:
		# "Not booked" is about the site's bookings, so it does not end one made here.
		if current == null or not current.id.begins_with(LOCAL_PREFIX):
			apply(null, null)
		return got
	var d: Dictionary = got.value
	var booking := d.get("reservation") as GSPartyReservation
	if booking != null and booking.id != "" and booking.id == _given_up_id:
		return got
	apply(booking, d.get("party") as GSParty)
	return got


## Fetches bookings from the backbone as this server, through any object with
## [code]get_integration(path, query)[/code] — GameSpice Auth's [code]GSBackboneClient[/code].
##
## The route, [code]GET party/reservation[/code], is served by website-city since its
## `feat/game-backbone` work was merged to `main` (by 2026-09-26; whether a given site is
## deployed with it is the operator's to know);
## it is specified in this repository's [code]docs/backbone-contract.md[/code].
func use_backbone(client: Object) -> void:
	fetch_fn = func() -> GSResult:
		var res: GSResult = await client.call("get_integration", "party/reservation", {})
		if not res.ok:
			return res
		return GSPartyReservations.parse_backbone(res.value)
	if client.has_method("post_integration"):  # perf-lint: allow dynamic_call once, at setup
		release_fn = func(id: String) -> GSResult:
			return await client.call("post_integration", "party/reservation/release", {"reservationId": id})  # perf-lint: allow all one request per booking given up


## Fetches bookings from an in-process hub, as server [member server_id].
func use_hub(hub: GSPartyLocalHub) -> void:
	fetch_fn = func() -> GSResult:
		return hub.active_for_server(server_id)


## Reads [code]{ok, reservation, party, members}[/code]. Either may be null.
static func parse_backbone(value: Variant) -> GSResult:
	if not (value is Dictionary):
		return GSResult.fail(GSError.CODE_PARSE, "a reservation answer that is not an object")
	var d: Dictionary = value
	if d.get("reservation") == null:
		return GSResult.success(null)
	if not (d["reservation"] is Dictionary):
		return GSResult.fail(GSError.CODE_PARSE, "reservation is not an object")
	var r := GSPartyReservation.from_dict(d["reservation"] as Dictionary)
	if not r.ok:
		return r
	var p: GSParty = null
	if d.get("party") is Dictionary:
		var parsed := GSParty.from_dict({"party": d["party"], "members": d.get("members", [])})
		if not parsed.ok:
			return parsed
		p = parsed.value
	return GSResult.success({"reservation": r.value, "party": p})


# --- Time ----------------------------------------------------------------------

## Expiry, the warning, and releasing a booking its party has abandoned.
func tick() -> void:
	if current == null:
		return
	var now := _now()
	if now >= current.ends_at:
		_end("expired")
		return
	var left := current.seconds_left(now)
	if not _warned and config.reservation_warn_sec > 0.0 and left <= int(config.reservation_warn_sec):
		_warned = true
		reservation_ending.emit(current, left)
	if config.release_when_empty_sec > 0.0 and _empty_since > 0 \
			and now - _empty_since >= int(config.release_when_empty_sec):
		release("empty")


func release(reason: String = "released") -> void:
	if current != null:
		var id := current.id
		_given_up_id = id
		_end(reason)
		_tell_released(id)


## Not awaited by [method release]: the booking is over here whatever the answer.
func _tell_released(id: String) -> void:
	if not release_fn.is_valid() or id.is_empty() or id.begins_with(LOCAL_PREFIX):
		return
	var told: GSResult = await release_fn.call(id)  # perf-lint: allow dynamic_call once per booking given up
	if told != null and not told.ok:
		GSLog.warn(CHANNEL, "the site was not told a booking was given up", {"id": id, "why": told.error.message})  # perf-lint: allow alloc only when the site did not answer


func _end(reason: String) -> void:
	var r := current
	current = null
	party = null
	_empty_since = 0
	GSLog.info(CHANNEL, "booking over", {"party": r.party_id, "reason": reason})
	reservation_ended.emit(r, reason)


func describe_lines() -> PackedStringArray:
	var out := PackedStringArray()
	if current == null:
		out.append("party booking: none")
	else:
		out.append(current.describe(_now()))
		out.append("  %d of %d members here, %d seats held, %d refused" % [
			arrived_count(), party.size() if party != null else 0, seats_owed(_now()), _refusals,
		])
	out.append_array(policy.describe_lines() if policy != null else PackedStringArray())
	return out


func _now() -> int:
	return int(now_fn.call())


static func _clock(t: int) -> String:
	return Time.get_datetime_string_from_unix_time(t, true).substr(11, 5)
