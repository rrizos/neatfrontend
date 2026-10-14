# Architecture

How the Neat app is put together. For what each screen does, see
[Features](features.md); for the server, see the
[backend architecture](https://github.com/rrizos/neatbackend/blob/main/docs/architecture.md).

- [Shape of the code](#shape-of-the-code)
- [Startup](#startup)
- [Navigation and the auth gate](#navigation-and-the-auth-gate)
- [Talking to the server](#talking-to-the-server)
- [Realtime](#realtime)
- [Push notifications](#push-notifications)
- [Uploading a post](#uploading-a-post)
- [Media caching](#media-caching)
- [The map](#the-map)
- [State and persistence](#state-and-persistence)
- [Localization](#localization)
- [Native code](#native-code)
- [Over-the-air updates](#over-the-air-updates)
- [Tests](#tests)
- [Known gaps](#known-gaps)

## Shape of the code

```
lib/
  main.dart                 startup
  l10n/                     ARB strings (el, en) + generated AppLocalizations
  src/
    app.dart                MaterialApp, theme, locale, deep links
    auth/                   onboarding, sign-in, AuthGate
    home/home_page.dart     the shell: feeds, composer, Virals, notifications
    messages/               inbox, conversations, DM media cache
    events/                 events
    map/                    the map of Greece, city data, locator, snapshots
    profile/                profiles, avatar editing
    settings/  admin/       settings; the admin panel
    core/                   API, realtime, push, uploads, caches, shared widgets
```

The app is deliberately plain Flutter: no state-management framework, no code
generation beyond localization, no dependency-injection container. Screens own
their state with `StatefulWidget`; the few things the whole app shares are
`ValueNotifier`s and small singletons (see [State](#state-and-persistence)).

## Startup

[`main.dart`](../lib/main.dart) does the minimum before the first frame:

1. Installs the HTTP override (see [TLS](#tls)) and fixes the system bar colours.
2. Configures Giphy.
3. Starts, **without awaiting**, everything that would otherwise delay the
   first frame: push registration, the link-preview disk cache, the Shorebird
   update check.
4. `runApp(NeatApp())`.

[`app.dart`](../lib/src/app.dart) restores the saved theme (dark by default)
and language (Greek by default), wires up deep links, and hands off to
`AuthGate`.

## Navigation and the auth gate

There is no router. `MaterialApp.home` is [`AuthGate`](../lib/src/auth/auth_gate.dart),
which picks the first screen from the session:

```
no token                    → LandingPage
signed in, no username yet  → UsernameSetupPage   (Apple / Google sign-ups)
signed in, no city yet      → CitySetupPage
otherwise                   → HomePage
```

On launch it validates the stored token with `GET /api/auth/me/` (10 s
timeout). A 401/403 signs out; any other failure opens the app from the cached
profile so a bad connection never locks anyone out. Everything past that is
imperative `Navigator.push` and bottom sheets.

`HomePage` is the shell: five tabs (Home, Search, Create, Map, Profile) in an
`IndexedStack` so each keeps its state. On iOS 26 the tab bar is a native
`UITabBar` driven over a method channel; elsewhere it is a Flutter
`BottomNavigationBar`.

**Deep links** (`app_links`): `neat://post/<id>` and `https://neatapp.gr/post/<id>`
open a post (on its author's profile, scrolled to it).

## Talking to the server

All endpoints are defined in [`core/api.dart`](../lib/src/core/api.dart).

| | |
|---|---|
| Base URL | `https://neatapp.gr`, overridable at build time with `--dart-define=NEAT_API_BASE_URL=…` |
| Auth | `Authorization: Token <key>`; the key is stored in the Keychain / Keystore |
| Format | JSON; post media, DM media and avatars go up as multipart file uploads |
| Client | One shared `http.Client` ([`http_client.dart`](../lib/src/core/http_client.dart)) so keep-alive reuses TLS connections across the ~100 call sites; uploads get their own client so they can be cancelled |

### The `X-Neat-Client` header

Every authenticated request says which API generation the build understands.
The server keeps older shapes alive for builds already installed, and upgrades
newer ones:

| Value | What the server does differently |
|---|---|
| none / `1` | The original shapes: whole feeds, base64 media inline |
| `2` | Paginated *lean* feed (avatars in a shared lookup table, comments counted not included); DM media fetched on demand instead of inline |
| `3` | Avatars and media as **URLs** rather than base64 — measured on the live server, notifications went from 1191 KB to 19 KB and the inbox from 125 KB to 5 KB |

The current value is `3`. Raise it only together with a server change, and
only once every screen can handle what the new shape sends.

### Errors and retries

`friendlyError` / `friendlyHttpError` turn transport failures and server
messages into one-line, user-facing text, with hosts, URLs and IPs scrubbed
out. There is no blanket retry: retries are placed where they matter — the
realtime socket, the profile-save queue, link previews, pending posts — each
with its own back-off.

### TLS

The app uses ordinary CA validation against `neatapp.gr` (Let's Encrypt).
Builds released before the move to the domain talk to the server's IP address
with a self-signed certificate and a pinned fingerprint;
[`pinned_http.dart`](../lib/src/core/pinned_http.dart) keeps that pin for
exactly that host, and the server keeps serving it until those builds are gone.

## Realtime

[`core/realtime_service.dart`](../lib/src/core/realtime_service.dart) keeps one
WebSocket per session to `wss://<api host>/ws/messages/`, owned by `HomePage`.

- **Auth** is the first frame — `{"action":"auth","token":…}` — so the token
  never appears in a URL or a proxy log.
- **Server → app:** `message.new | edited | deleted | reaction`,
  `conversation.new | deleted`, `typing`, `read_receipt`, `presence`, `block`,
  `unblock`.
- **App → server:** `typing`, `mark_read`.
- After every (re)connect the service emits a synthetic `resynced` event so
  open screens refetch whatever they missed.
- Reconnects back off 1 → 2 → 5 → 10 → 20 → 30 s, and reset when the app
  returns to the foreground. A slow 25 s poll stays on as a safety net.

## Push notifications

[`core/push_service.dart`](../lib/src/core/push_service.dart) uses Firebase
Cloud Messaging on both platforms.

- **Channels (Android):** `messages_channel` (high importance, sound) for DMs,
  `soft_channel` (silent) for activity.
- **Registration:** `POST /api/push/devices/register/` with the FCM token and a
  stable device id kept in the Keychain, so a reinstall replaces its old
  registration instead of adding a second one (which used to deliver every
  notification twice).
- **Taps** are routed by `data.type` — a DM opens the conversation; an activity
  notification goes where the in-app one would. The tap listener is attached
  synchronously at startup so the tap that *launched* the app is never lost;
  taps that arrive before `HomePage` exists are queued and replayed.
- **Badge:** the iOS icon badge is unread DMs + unread notifications, refreshed
  from `GET /api/push/badge/` and from the push payload itself.
- An iOS Notification Service Extension attaches images (for DM avatars).

## Uploading a post

The most engineered path in the app, because it is where a phone connection
hurts most. The design goal: tapping **Post** should feel instant, and an
upload should survive the user leaving the app.

```mermaid
sequenceDiagram
    participant U as User
    participant A as App
    participant S as Server
    U->>A: picks a video
    A->>A: compress to the server's target (1080p)
    A->>S: POST /api/posts/upload/  (starts now, while the caption is typed)
    S-->>A: upload_id
    U->>A: taps Post
    A->>S: POST /api/posts/  {text, media:[{upload_id}]}  (a few hundred bytes)
    S-->>A: 201, media status "processing"
    A->>A: feed re-polls every 5 s and shows encode progress
    S-->>A: status "ready"
```

1. **Stage on pick.** Each file starts uploading as soon as it is chosen; the
   post only refers to it by `upload_id`. A post request that used to carry
   ~750 KB is now a few hundred bytes.
2. **Compress to match the server.** Videos are compressed on the phone
   (`video_compress`, 1920×1080) to the same target the server encodes to, so
   the server usually only has to remux the file — about a second instead of
   twenty. The two must stay in step: if the app produces something the server
   would re-encode anyway, the compression is wasted. Compression happens
   behind the composer, so it never blocks typing.
3. **Survive the app closing.** On iOS, video goes through a native background
   `URLSession` ([`BackgroundUploader.swift`](../ios/Runner/BackgroundUploader.swift))
   that keeps going after the app is suspended or killed; if that path fails,
   an in-app upload runs under a background-task assertion.
4. **Survive a crash.** The unfinished post (text, media, poll, upload ids) is
   written to `pending_post.json` by [`pending_post.dart`](../lib/src/core/pending_post.dart)
   and completed on the next launch or resume. A server refusal drops it; a
   network failure keeps it.
5. **Processing.** The server encodes video in a background worker. Until it
   finishes, the card shows a progress tile, and the feed re-polls every 5 s
   (at most 24 times).

Limits: four media per post, photos 6 MB after on-device resizing, videos up
to three minutes and 140 MB.

## Media caching

| Cache | Where | Policy |
|---|---|---|
| Feed images | `flutter_cache_manager` | 14 days, 500 objects; decoded at screen width, not full size (a 3000×4000 photo otherwise decodes to ~48 MB) |
| Feed video | `flutter_cache_manager` | 3 days, 25 objects; a miss **streams** rather than downloading first (starts in ~1 s instead of ~9 s for a six-second clip) and fills the cache behind playback |
| DM media | [`dm_media.dart`](../lib/src/messages/dm_media.dart) | 30-entry memory LRU + disk; requests de-duplicated; the newest ~12 photos of a thread prefetched two at a time. View-once photos are never prefetched — fetching one would spend a viewing |
| Avatars | [`avatar_store.dart`](../lib/src/core/avatar_store.dart) | A changed avatar is pushed to every screen at once through one `ValueNotifier` |
| Link previews | [`link_preview.dart`](../lib/src/core/link_preview.dart) | `link_previews_v2.json`, 7 days, 400 entries |

## The map

[`map/city_map_view.dart`](../lib/src/map/city_map_view.dart) renders the map
differently per platform, because neither option worked well on both:

- **iOS:** a native `MKMapView` ([`NativeCityMap.swift`](../ios/Runner/NativeCityMap.swift))
  embedded as a platform view, driven over a method channel (`focusCity`,
  `updateHeat`, `updateLock`, …).
- **Android:** MapKit JS in a WebView. The 800 KB library is bundled
  ([`assets/mapkit.js`](../assets/mapkit.js)) and one WebView is pre-warmed per
  home city and theme.

Onboarding screens use **still** images of the map (an `MKMapSnapshotter`
render on iOS) rather than a live one, because a live platform view under a
Flutter overlay stops responding to gestures on iOS.

Pin colour comes from `GET /api/posts/city-heat/` (how busy the last hour was
compared with the city's past week) and lock state from
`GET /api/posts/city-locks/`. [`city_locator.dart`](../lib/src/map/city_locator.dart)
finds the nearest city to the phone during sign-up only; the position is never
stored or sent.

## State and persistence

- **State:** `setState` inside screens; app-wide signals are `ValueNotifier`s
  (`NeatApp.localeNotifier`, `AvatarStore.revision`, `DeletedPosts.revision`,
  `ProfileSaveQueue.pending`, …) and a few singletons (`PushService`,
  `CodePushService`, `SessionTracker`).
- **Secure storage** (Keychain / Keystore): the auth token, the cached
  profile, the device id, the inbox cache.
- **SharedPreferences:** theme, language, feed caches per scope, events cache
  per city, search history, one-off flags (seen the spectator intro, seen an
  announcement).
- **Files:** the pending post and pending profile save (app-support), one JSON
  cache per conversation (documents), DM media and map stills (cache).

**Offline-first reads.** Feed, notifications, inbox, conversations and events
all paint from their last cached copy first and refresh behind it, with an
offline banner when the refresh fails.

**Optimistic writes.** Likes, saves, poll votes, sent messages (negative ids
until the server answers) and profile edits all update the UI before the
server confirms. Profile edits go through
[`profile_save_queue.dart`](../lib/src/core/profile_save_queue.dart), which
persists the job to disk first and retries with back-off (3 s → 5 min); a 4xx
is final, anything else waits for the next launch.

## Localization

Flutter `gen_l10n` with ARB files in [`lib/l10n/`](../lib/l10n):
`app_en.arb` is the template and `app_el.arb` the Greek, 478 keys each. The app
starts in **Greek**; Settings switches language at runtime and the choice is
saved.

Conventions:
- Widget text → a key in both ARB files, read with `AppLocalizations.of(context)`.
- Values the server stores or compares (event categories, notification verbs)
  stay English in the data and get a display mapping.
- A few context-free helpers (date formatting, network error text, push
  channel names) are hard-coded Greek.

After editing an ARB file: `flutter gen-l10n`.

## Native code

| File | What it does |
|---|---|
| [`ios/Runner/AppDelegate.swift`](../ios/Runner/AppDelegate.swift) | Push registration and launch-notification replay; method channels for the badge, background uploads, background-task assertions, sharing to Instagram, and the iOS 26 tab bar |
| [`ios/Runner/NativeCityMap.swift`](../ios/Runner/NativeCityMap.swift) | The MapKit map view and the map snapshotter |
| [`ios/Runner/BackgroundUploader.swift`](../ios/Runner/BackgroundUploader.swift) | Background `URLSession` uploads that outlive the app |
| [`ios/NotificationServiceExtension/`](../ios/NotificationServiceExtension) | Attaches images to push notifications |
| [`android/…/MainActivity.kt`](../android/app/src/main/kotlin/com/example/neat/MainActivity.kt) | Image sharing and the Instagram DM hand-off |

Identifiers: iOS bundle `NeatApp.Neat` (iOS 15+), Android application id
`gr.app.neat`.

## Over-the-air updates

[`code_push_service.dart`](../lib/src/core/code_push_service.dart) checks
Shorebird for a newer patch on every launch, downloads it in the background,
and it takes effect on the next cold start — nothing interrupts a session.
Settings shows the running patch number. How to cut releases and patches is in
[Releasing](releasing.md).

## Tests

```sh
flutter test        # 64 tests, ~5 s
```

| File | Covers |
|---|---|
| `profile_save_queue_test.dart` | persist-before-upload, retry, leftover jobs, 4xx not retried |
| `avatar_store_test.dart` | avatar changes propagating everywhere |
| `link_preview_test.dart` | URL extraction, preview parsing, cache bounds |
| `friendly_error_test.dart` | error text never leaks hosts or IPs |
| `city_locator_test.dart` | nearest city, cutoffs, edge coordinates |
| `deleted_posts_test.dart` | shared-post existence checks |
| `dm_user_search_test.dart` | the new-message people search (widget) |
| `widget_test.dart` | a cold start with no session lands on the landing page |

## Known gaps

Worth knowing before changing things:

- `home_page.dart` (8k lines) and `messages_page.dart` (6k) hold most of the
  app and are due to be split by feature.
- There is no CI; tests and `flutter analyze` are run by hand.
- Flutter web is no longer shipped. `web/`, `netlify.toml`, `netlify/` and
  `tools/build_web.sh` are left from when it was, and some comments in
  `api.dart` still describe it.
- Some Greek strings live outside the ARB files (see [Localization](#localization)).
