<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="landing/brand/logo-dark.png">
    <img src="landing/brand/logo-light.png" width="72" alt="Neat">
  </picture>
</p>

<h1 align="center">Neat</h1>

<p align="center">
  <strong>A social network with one feed per city.</strong><br>
  You post in the city you live in. Every other city in Greece you can watch.
</p>

<p align="center">
  <a href="https://apps.apple.com/gr/app/id6748038152">App Store</a> ·
  <a href="https://play.google.com/store/apps/details?id=gr.app.neat">Google Play</a> ·
  <a href="https://neatapp.gr">neatapp.gr</a> ·
  <a href="https://github.com/rrizos/neatbackend">Backend repo</a>
</p>

<p align="center">
  <img src="docs/images/feed.jpg" width="250" alt="A city feed: Thessaloniki">
  <img src="docs/images/virals.jpg" width="250" alt="Virals: the top posts in a city this month">
  <img src="docs/images/map.jpg" width="250" alt="The map of Greece, about to drop into Patras in Spectator Mode">
</p>

---

## What Neat is

Every social app shows you what the rest of the world is doing. Almost none of
them show you what happened on your street today — the most interesting thing
that happened in your city this afternoon may never surface anywhere.

Neat splits Greece into cities, and every city has its own feed:

- **You post where you live.** The city you choose at sign-up is the one you
  can post, like and comment in. That restriction is the product: it is what
  keeps a city's feed made of the people who are actually there.
- **You can watch everywhere else.** Tap any city on the map and you are in its
  feed in **Spectator Mode** — read-only, so you see Patras the way people in
  Patras see it, without changing it.
- **Ελλάδα** is the one national feed, for the conversations every city shares.
- **Virals** ranks the ten biggest posts in each city by day, week and month.
- **Direct messages, events and a live map** round it out: DMs with photos,
  voice notes and view-once pictures; official and community events with
  attendance; and a map of Greece whose pins warm up when a city is unusually
  busy.

Cities open as they reach critical mass. Athens and Thessaloniki are open from
day one; every other city is **locked** until enough locals have joined (100
to 300 people, depending on its size). A locked city shows how close it is, its
people use the national feed in the meantime, and personal invite links and a
street-poster ambassador programme bring the rest of the city in.

Neat is live on iOS and Android, Greek-first with a full English translation,
and covers 76 Greek cities.

## This repository

This is the **mobile app** (Flutter, iOS + Android) and the **marketing site**
at neatapp.gr. The API, the realtime messaging server, the video pipeline and
the admin tools live in **[rrizos/neatbackend](https://github.com/rrizos/neatbackend)**.

```mermaid
flowchart LR
    subgraph app["This repo · Flutter app"]
        ui["Screens"]
        api["api.dart<br/>HTTPS + JSON"]
        rt["realtime_service.dart<br/>WebSocket"]
        push["push_service.dart<br/>FCM"]
        ui --> api & rt & push
    end
    subgraph server["neatbackend · Django"]
        nginx["nginx<br/>neatapp.gr"]
        views["JSON views"]
        chan["Channels<br/>(DM socket)"]
        worker["video worker"]
    end
    api --> nginx --> views
    rt --> nginx --> chan
    views -.-> fcm["Firebase Cloud Messaging"] -.-> push
    worker -.- views
```

| Path | What it is |
|---|---|
| [`lib/src/home/`](lib/src/home) | The main shell: feeds, composer, Virals and search, notifications, Spectator Mode |
| [`lib/src/messages/`](lib/src/messages) | Inbox and conversations, DM media cache |
| [`lib/src/events/`](lib/src/events) | Official and community events |
| [`lib/src/map/`](lib/src/map) | The map of Greece (native MapKit on iOS, MapKit JS on Android), city data, locator |
| [`lib/src/profile/`](lib/src/profile) | Profiles, followers, avatar editing |
| [`lib/src/auth/`](lib/src/auth) | Onboarding, sign-in (email, Apple, Google), username and city setup |
| [`lib/src/settings/`](lib/src/settings), [`lib/src/admin/`](lib/src/admin) | Settings; the in-app admin panel (analytics, security log, reports, users) |
| [`lib/src/core/`](lib/src/core) | API client, realtime, push, upload queue, caches, post card, shared widgets |
| [`lib/l10n/`](lib/l10n) | Greek and English strings (478 keys each) |
| [`ios/Runner/`](ios/Runner), [`android/`](android) | Native code: the MapKit map view, background uploads, the iOS 26 tab bar, share targets |
| [`landing/`](landing) | neatapp.gr: the landing page, Terms and Privacy |
| [`test/`](test) | Unit and widget tests |

## Documentation

| Doc | Read it for |
|---|---|
| [Features](docs/features.md) | Every feature: what the user sees, which code does it, which endpoint it calls |
| [Architecture](docs/architecture.md) | How the app is put together: networking, realtime, push, media, map, state, localization |
| [Releasing](docs/releasing.md) | Store releases and over-the-air Shorebird patches |
| [Website](docs/website.md) | neatapp.gr, the legal pages, and how they are published |

## Running it

Requires Flutter 3.44 (Dart 3.12) and, for iOS, Xcode with CocoaPods.

```sh
flutter pub get
flutter run          # talks to production, https://neatapp.gr
```

The server is a compile-time setting, so a build can be pointed at a staging
backend with `--dart-define=NEAT_API_BASE_URL=https://<host>`. Keep it HTTPS:
the realtime socket address is derived from it by swapping the scheme for
`wss://`. The [backend README](https://github.com/rrizos/neatbackend#running-it-locally)
covers running the server.

## Tests

```sh
flutter test        # 64 tests
flutter analyze
```

The tests cover the pieces most likely to fail quietly: the offline profile-save
queue, avatar propagation, link-preview parsing and caching, error scrubbing,
nearest-city lookup, deleted-post detection and the cold-start route.

## Licence

Proprietary. © 2026 Neat. All rights reserved.
