[![Party - GameSpice addon](https://raw.githubusercontent.com/gamespice-platform/party/main/docs/banner.png)](https://moddingcommunity.com/a/69-gs-party)

Parties for a Godot 4.7+ game: people who play together. A party is tracked from the lobby to the game server, its members join that server together, and a server can be booked for a party and actually keep the seats for them. It works with the TMC website's party system. It needs only [GameSpice Core](https://github.com/gamespice-platform/core). Part of TMC's open source [**GameSpice**](https://gamespice.net) collection (MIT licence).

> A GameSpice addon under the MIT licence, built with Claude Code. It carries a headless test suite you can run from the example scene. The games in [Zee's Games](https://zeesgames.com) are built on the GameSpice addons and run on live servers, which is where addons like this one get exercised.

## What it does

| Feature | State |
| --- | --- |
| Party tracked from the lobby to the game server | Works |
| Website backend (`GSPartyBackendApp`) | Works |
| Local backend for LAN, offline builds and tests (`GSPartyBackendLocal`) | Works |
| Members join a server together | Works |
| Book a server for a party and keep its seats | Works |
| Website's refusal reason keys passed through in `GSError.detail` | Works |

## Install / Getting started

Copy `addons/gs_party/` and gs-core's `addons/gs_core/` into your project and enable gs-party under **Project > Project Settings > Plugins**. gs-auth's client and gs-server's admission check are used when present but never required.

```bash
git clone https://github.com/gamespice-platform/party
cp -r party/addons/gs_party your-project/addons/   # then enable the plugin; copy gs_core too
```

## Backends

A game holds one backend and does not need to know which.

| Backend | What it talks to |
| --- | --- |
| `GSPartyBackendApp` | The website, as the signed-in player. |
| `GSPartyBackendLocal` | The website's rules run inside your process, for a LAN, an offline build and tests. |

A refusal carries the website's own reason key (such as `party.join.deny.full` or `party.reserve.deny.window`) in `GSError.detail`, from either backend. The website translates those keys into nine languages, and [GameSpice Locale](https://github.com/gamespice-platform/locale) can show them in the player's.

## Joining a server together

The party's ready round is how it moves. The host picks a server, everybody is told where to connect, and the round starts when everyone is ready, or, if the party set a threshold, when that share is ready and a countdown runs out.

`GSPartyClient` polls the party (fast during a ready round, slower otherwise), sends a heartbeat so the website does not drop the player, and turns each new snapshot into events: someone joined, someone was kicked, the stage changed. When a ready round opens it asks your game to connect once, reports that the player arrived, and does it again the next time the party moves.

```gdscript
var party := GSPartyClient.new()
var app := GSPartyBackendApp.new()
app.client = auth          # gs-auth's GSAuthClient: it holds the token and refreshes it
party.backend = app
party.user_id = auth.identity().uid.trim_prefix("backbone:")
party.connect_fn = func(url: String, _info: Dictionary) -> GSResult:
    return await game.connect_to(url)
add_child(party)

party.member_joined.connect(func(m): hud.toast("%s joined" % m.display_name))
party.left_party.connect(func(_id, why): if why == "kicked": hud.toast("You were removed from the party"))
```

## Booking a server

A party can book a server for a while if the server's owner allows it. `GSPartyReservations` is the game server's half. It learns the booking (from the website, a local hub or the owner at the console) and answers the admission question GameSpice Server already asks on every join.

| Booking | What the server does |
| --- | --- |
| Private | Admits the party and nobody else, apart from people the owner lets through (usually admins). |
| Public | Stays open, but holds a seat for every member who has not arrived yet, for the first `seat_hold_sec` seconds. |

It chains onto whatever ban list is already installed, so a banned player is still banned on a booked server. If the website cannot be reached the booking stays in force, because an outage must not open a private server.

The owner's booking terms are `GSPartyReservePolicy`, using the same rules as the website:

| Setting | Default | What it does |
| --- | --- | --- |
| `enabled` | false | Whether bookings are allowed at all. |
| `lobbies` | public only | Which shapes may be booked (public, private or both). |
| `empty_only` | true | Only book a server with nobody on it. |
| `max_minutes` | 0 | Longest booking the owner allows. 0 = the site's limit. A longer request is shortened, not refused. |
| `site_max_minutes` | 180 | The website's own limit. |
| `auto_approve` | true | Accept bookings without the owner's approval. |
| `cooldown_minutes` | 15 | Wait between bookings. |
| `days`, `from_minute`, `to_minute` | all days, 0, 0 | Allowed days and booking window in UTC. A window can cross midnight. |

## Tracking a party on a game server

`GSPartyServer` tells the website who from which party is on the server, so play time, rounds and scores are recorded. It sends a full roster report every `state_report_sec` seconds, exact join and leave events, and round results with places.

A joining client names its party. The server fetches that party's roster and checks the player is on it before tracking anything, so claiming a party you are not in does nothing.

`groups(uids)` returns connected players grouped by party, for a team balancer that should keep parties together.

## Settings

`GSPartyConfig` is layered like every GameSpice config: defaults, JSON file, `GS_PARTY_*` environment, `--party-*` command line. Several values mirror the website's own numbers. A client that heartbeats less often than the site expects is dropped from its own party, so `heartbeat_sec` must stay under 150.

| Setting | Default | What it does |
| --- | --- | --- |
| `poll_sec` | 22.5 | Seconds between polls in a lobby. |
| `ready_poll_sec` | 1.5 | Seconds between polls during a ready round. Must not exceed `poll_sec`. |
| `heartbeat_sec` | 45.0 | Seconds between heartbeats. The site drops a silent member after 150. |
| `state_report_sec` | 15.0 | Seconds between full roster reports. The site asks for 10 to 30. |
| `roster_refresh_sec` | 60.0 | Seconds between re-reading the rosters of the parties on this server. |
| `reservation_sync_sec` | 30.0 | Seconds between asking whether this server is booked. |
| `seat_hold_sec` | 180.0 | Seconds after a public booking starts that seats are held for members who have not arrived. 0 = no hold. |
| `reservation_warn_sec` | 300.0 | Seconds before a booking ends to warn the people on the server. |
| `release_when_empty_sec` | 600.0 | Seconds a booked server may sit with none of its party before the booking is released early. 0 = never. The website's copy runs to its own end; this server stops enforcing it. |

## The website routes

The server half uses the website's integration routes under `/api/integration/v1/party/`, and the player half uses `/api/app/v1/party/`. [docs/backbone-contract.md](docs/backbone-contract.md) lists every route. A website without them makes `GSPartyBackendApp` fail each call with a message that says so, and `GSPartyBackendLocal` gives a game the same behaviour offline.

## Test

```bash
godot --headless --path . --import
godot --headless --path . res://examples/party_selftest.tscn
godot --headless --path . res://examples/cfg_selftest.tscn
```

## More

[docs/design.md](docs/design.md) explains the choices and [docs/history.md](docs/history.md) lists bugs worth recognising if they return.

## Used by

### Zee's Games

Zee's Games is a collection of games I made on GameSpice, for demonstration and for fun. They show what the platform can do, and they run on live servers you can join. Anybody can create games on GameSpice, and each addon is its own repository and can be used separately from the games and from the rest of GameSpice.

No shipped game uses it yet; the example scene (`party_selftest`) shows it.

The whole collection is at [zeesgames.com](https://zeesgames.com).

## Documentation

- [`docs/backbone-contract.md`](docs/backbone-contract.md): What gs-party speaks: the game server's half under /api/integration/v1/party/, and the player's half under /api/app/v1/party/.
- [`docs/design.md`](docs/design.md): Why gs-party is shaped the way it is.
- [`docs/history.md`](docs/history.md): What building GameSpice Party found.

## Status

GameSpice is still a big work in progress and in active development. A lot of it works, but it is not ready yet.

GameSpice and the games built on it are now over 1.5 million lines of code as a whole. There is a lot to it, and that is a big part of why things take time. It is developed by one person right now, [gamemann](https://github.com/gamemann).

Expect rough edges and breaking changes. No dates are promised. Report problems on the [issue tracker](https://github.com/gamespice-platform/party/issues).

## Licence

MIT. See [LICENSE](LICENSE).
