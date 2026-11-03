# Features

Every feature in the app: what the user sees, where the code is, and which
part of the [API](https://github.com/rrizos/neatbackend/blob/main/docs/api.md)
it talks to. Paths are relative to the repository root.

- [The city model](#the-city-model)
- [Getting in: onboarding and sign-in](#getting-in-onboarding-and-sign-in)
- [Feeds](#feeds)
- [Spectator Mode](#spectator-mode)
- [Locked cities](#locked-cities)
- [Posting](#posting)
- [Virals and search](#virals-and-search)
- [Comments](#comments)
- [Notifications](#notifications)
- [Direct messages](#direct-messages)
- [Events](#events)
- [The map](#the-map)
- [Profiles](#profiles)
- [Sharing](#sharing)
- [Safety: reporting and blocking](#safety-reporting-and-blocking)
- [Invites and ambassador links](#invites-and-ambassador-links)
- [Settings](#settings)
- [Admin panel](#admin-panel)

---

## The city model

Every account has a **home city**, picked on a map at sign-up from 76 Greek
cities and islands ([`greece_cities.dart`](../lib/src/map/greece_cities.dart)).
The home city decides almost everything:

| | Home city | Any other city | Ελλάδα (national) |
|---|---|---|---|
| Read the feed | ✓ | ✓ (Spectator Mode) | ✓ |
| Post | ✓ | — | ✓ |
| Like, comment, vote | ✓ | — | ✓ |
| Start a DM | with people from your city | — | — |

The server enforces the same rules — the app's restrictions are for a clean UI,
not for safety. The home city can be changed once every 30 days, from the
profile editor.

## Getting in: onboarding and sign-in

**What the user sees.** A landing page with a typewriter slogan, then a short
three-step sign-up: what Neat is → how to sign up (Apple, Google or email) →
pick your city on the map. Apple and Google accounts are asked for a username
before the city. Signing in offers the same providers plus email-or-username
and a password, with a three-step "forgot password" flow (email → 6-digit code
→ new password).

During the city step the app may ask for location **once**, to preselect the
nearest city within 150 km. The position is never stored or sent.

| | |
|---|---|
| Code | [`auth/`](../lib/src/auth) — `landing_page`, `app_intro_page`, `sign_up_method_page`, `auth_screen`, `social_sign_in`, `username_setup_page`, `city_setup_page`, `forgot_password_screen`; routing in [`auth_gate.dart`](../lib/src/auth/auth_gate.dart); location in [`map/city_locator.dart`](../lib/src/map/city_locator.dart) |
| API | `POST /api/auth/signup/`, `login/`, `social/`, `forgot-password/`, `reset-password/`; `PATCH /api/auth/me/` for username and city |

Apple sign-in uses a SHA-256 nonce; both providers hand the server an identity
token that it verifies against the provider's published keys. The session token
lives in the Keychain / Keystore (`flutter_secure_storage`), and a fresh install
wipes any token left from a previous one so a reinstall does not sign straight
back in.

## Feeds

**What the user sees.** The home tab has two feeds: the **city feed** and
**Ακολουθείτε** (people you follow in your city). The city feed's title is a
dropdown that switches between the city and **Ελλάδα**, the national feed.
Feeds page in as you scroll, refresh on pull, and open instantly from the last
cached copy — with an offline banner if the network is gone.

| | |
|---|---|
| Code | [`home/home_page.dart`](../lib/src/home/home_page.dart) (feeds, paging, cache), [`core/post_card.dart`](../lib/src/core/post_card.dart) (a post) |
| API | `GET /api/posts/?before=<id>` (city), `GET /api/posts/greece/` (national) |

The feed is parsed off the UI thread (`compute`) and arrives in the server's
*lean* shape: 20 posts a page, each author's avatar sent once in a lookup table
instead of on every row, comments counted rather than included. Videos play
inline, muted, and only while on screen.

## Spectator Mode

**What the user sees.** Tapping a city on the map opens that city's feed with a
single city label and a "back to <home city>" pill. Everything is visible;
posting, liking, commenting, following and attending are not. The first visit
to the map explains the idea once.

| | |
|---|---|
| Code | `_activeCity` in [`home_page.dart`](../lib/src/home/home_page.dart), [`map/spectator_intro_page.dart`](../lib/src/map/spectator_intro_page.dart) |
| API | `GET /api/posts/?city=<name>` |

## Locked cities

**What the user sees.** A city that has not yet reached its threshold of local
members (100–300 depending on size; Athens and Thessaloniki are always open)
shows as locked on the map with a progress ring. People who live there see a
locked placeholder in place of their city feed — how many members the city has
and how many it needs — and post to Ελλάδα in the meantime. Once the city crosses its threshold its
feed opens for everyone who lives there.

| | |
|---|---|
| Code | [`core/locked_cities.dart`](../lib/src/core/locked_cities.dart) (flag, open list, Greek city-name forms), `_LockedFeedPlaceholder` and `_checkCityUnlock` in [`home_page.dart`](../lib/src/home/home_page.dart), `_LockedCityCard` in [`map/city_map_view.dart`](../lib/src/map/city_map_view.dart) |
| API | `GET /api/posts/city-locks/`; `cityLocked`, `cityThreshold`, `cityMemberCount` on `/api/auth/me/` |

The `referrals-and-locked-city-ui` branch adds the invite flow to both screens:
a blurred "ghost" feed, a copy-invite-link button and an explainer sheet.

## Posting

**What the user sees.** The `+` tab opens the composer: up to 280 characters,
`@mention` suggestions, and either up to **four** photos, videos (up to three
minutes) and Giphy GIFs/stickers, **or** a poll with two to four options.
Posting closes the sheet straight away; the upload carries on behind a progress
banner and the user lands on their own profile when it is done. A video shows a
"processing" tile with a progress bar until the server has finished encoding it.

| | |
|---|---|
| Code | `_openCreatePost` in [`home_page.dart`](../lib/src/home/home_page.dart); [`core/pending_post.dart`](../lib/src/core/pending_post.dart), [`core/background_upload.dart`](../lib/src/core/background_upload.dart), [`core/upload_task.dart`](../lib/src/core/upload_task.dart); [`core/mentions.dart`](../lib/src/core/mentions.dart) |
| API | `POST /api/posts/upload/` (each file, as soon as it is picked), then `POST /api/posts/` |

The upload is the most engineered path in the app — see
[Architecture → Uploading a post](architecture.md#uploading-a-post). In short:
files start uploading the moment they are picked, video is compressed on the
phone to the server's own target (so the server usually only has to remux
it), iOS hands large files to a background `URLSession` that survives the app
being closed, and an unfinished post is written to disk and completed on the
next launch.

## Virals and search

**What the user sees.** The search tab leads with **Virals**: the ten biggest
posts in your city — or across all other cities — for the day, week or month.
An empty period widens itself. Search finds people (with suggestions and top
users) and posts, and remembers recent queries.

| | |
|---|---|
| Code | `_ViralView` in [`home_page.dart`](../lib/src/home/home_page.dart) |
| API | `GET /api/posts/viral/?period=daily|weekly|monthly`, `GET /api/auth/search/?q=`, `GET /api/auth/suggestions/`, `/api/auth/search-history/` |

## Comments

**What the user sees.** A comment sheet with threaded replies, image or GIF
comments, likes, one pinned comment per post (pinned by the author), delete and
report. Opening a comment from a notification scrolls to it and highlights it.

| | |
|---|---|
| Code | `_CommentSheet` in [`home_page.dart`](../lib/src/home/home_page.dart) |
| API | `/api/posts/<id>/comments/`, `/api/posts/comments/<id>/like|pin|report/` |

## Notifications

**What the user sees.** The heart icon opens activity grouped into *Just now /
Today / Last 7 days / Last 30 days / Older*, with follow-back buttons inline.
Tapping one goes to the thing it is about. Push notifications arrive for
messages (with sound) and activity (silent), and the iOS icon badge counts
unread messages plus unread activity.

| | |
|---|---|
| Code | `_NotificationsSheet` in [`home_page.dart`](../lib/src/home/home_page.dart), [`core/push_service.dart`](../lib/src/core/push_service.dart) |
| API | `GET/POST /api/auth/notifications/`, `POST /api/push/devices/register/`, `GET /api/push/badge/` |

## Direct messages

**What the user sees.** An inbox with presence ("active now"), swipe-to-delete
and a people search. Conversations support:

- text, photos, Giphy GIFs and **voice notes** with a waveform
- **view-once** and **allow-replay** photos — the sender picks, each person gets
  one (or two) viewings, and the picture is deleted from the server once
  everyone has used theirs
- replies (swipe), emoji reactions, edit within 15 minutes, delete, save to
  gallery, report
- typing indicators, read receipts and shared-post cards

Conversations open from a local cache, older messages page in on scroll, and
photos are fetched on demand and prefetched for the newest dozen.

| | |
|---|---|
| Code | [`messages/messages_page.dart`](../lib/src/messages/messages_page.dart), [`messages/dm_media.dart`](../lib/src/messages/dm_media.dart), [`core/realtime_service.dart`](../lib/src/core/realtime_service.dart) |
| API | `/api/messages/…` (REST) and the `wss://…/ws/messages/` socket |

## Events

**What the user sees.** An events page with **Official** events (filterable by
category: music, sports, art & culture, food & drinks, tech, comedy,
networking) and **Community** events, grouped into *Live today / Upcoming /
Other*. Each event has a location map, attendance ("I'm going", with the
friends who are going), comments and a tickets link. Anyone can create a
community event; official events need an organiser badge.

| | |
|---|---|
| Code | [`events/events_page.dart`](../lib/src/events/events_page.dart) |
| API | `/api/events/…` |

## The map

**What the user sees.** A map of Greece with a pin per city. Pins are green,
turn yellow when a city is unusually busy compared with its usual week, and
orange when it is far busier. Locked cities carry a progress ring. Tapping a
pin opens a card with a photo of the city and a button to spectate it — or, at
sign-up, to make it home.

| | |
|---|---|
| Code | [`map/city_map_view.dart`](../lib/src/map/city_map_view.dart), [`ios/Runner/NativeCityMap.swift`](../ios/Runner/NativeCityMap.swift), [`map/map_snapshot.dart`](../lib/src/map/map_snapshot.dart) |
| API | `GET /api/posts/city-heat/`, `GET /api/posts/city-locks/` |

On iOS the map is a native `MKMapView` embedded as a platform view; on Android
it is MapKit JS in a WebView, with the 800 KB library bundled in the app and
the view pre-warmed in the background.

## Profiles

**What the user sees.** Posts (with a city / Ελλάδα switch), Liked and Saved
tabs; followers and following lists with mutuals; a verified badge; tap the
avatar to enlarge it. From someone else's profile: follow, message, block. From
your own: edit (name, username, bio, avatar with crop and zoom, home city),
settings, and — for admins — the admin panel.

Profile edits apply on screen immediately and are delivered by a small
persistent queue that retries with back-off and survives the app being killed.

| | |
|---|---|
| Code | [`profile/profile_page.dart`](../lib/src/profile/profile_page.dart), [`core/profile_save_queue.dart`](../lib/src/core/profile_save_queue.dart), [`core/avatar_store.dart`](../lib/src/core/avatar_store.dart) |
| API | `GET /api/auth/profiles/<username>/`, `…/followers/`, `…/following/`, `…/follow/`, `…/block/`; `PATCH /api/auth/me/` |

## Sharing

**What the user sees.** A share sheet that sends a post to DM recipients, to an
Instagram DM, WhatsApp, Threads, Telegram or Facebook, copies a link, saves the
media to the gallery, or opens the system share sheet. Links are
`https://neatapp.gr/post/<id>`: they open the app when it is installed, and
otherwise land on a server-rendered page with the post, a rich preview for chat
apps, and store badges.

| | |
|---|---|
| Code | [`core/share_sheet.dart`](../lib/src/core/share_sheet.dart), [`core/link_preview.dart`](../lib/src/core/link_preview.dart), deep-link handling in [`app.dart`](../lib/src/app.dart) |
| API | `POST /api/posts/<id>/share/`, `GET /api/posts/exist/?ids=` (marks shared posts that were since deleted) |

Links inside posts, comments and messages render as preview cards (title,
image, creator handle for Instagram and TikTok), cached on the device for a
week.

## Safety: reporting and blocking

Posts, comments, messages and events can be reported with a two-level reason
(spam, nudity, hate speech, violence, illegal goods, bullying, IP, self-injury,
eating disorders, scams, false information, or "I just don't like it"). Blocking
someone severs follows in both directions, hides them everywhere, and updates
an open conversation in real time. Blocked accounts are managed from Settings.

| | |
|---|---|
| Code | [`core/report_post_sheet.dart`](../lib/src/core/report_post_sheet.dart), [`settings/blocked_accounts_page.dart`](../lib/src/settings/blocked_accounts_page.dart) |
| API | `…/report/` on each object, `POST /api/auth/profiles/<username>/block/`, `GET /api/auth/blocked/` |

## Invites and ambassador links

*Code on the `referrals-and-locked-city-ui` branch; server side in the backend
`referrals-ambassadors-killswitch` branch.*

Every user has a personal invite link, `neatapp.gr/<username>/invite?city=<city>`.
Ambassadors — local promoters, often without an account — have short links
(`neatapp.gr/a/<code>`) printed on street posters with a QR code. When someone
installs from either, the app recovers the referral on first launch (from the
Play install referrer on Android, or a one-time clipboard hand-off on iOS) and
credits the inviter after sign-up. Nothing is paid out for invites; ambassador
sign-ups are paid only after a person reviews them.

## Settings

A new install picks its language the way neatapp.gr does: Greek if the phone
is set to Greek or the user is in Greece, English everywhere else. "In Greece"
comes from the country nginx resolves for the website (a HEAD of
`https://neatapp.gr/` returns it as the `neat_country` cookie), or from the
phone's region when that takes more than 1.5 seconds. The choice is saved, so
it doesn't change when someone travels; existing installs keep their language
([`core/locale_detect.dart`](../lib/src/core/locale_detect.dart)).

Light/dark theme, Ελληνικά / English, Terms and Privacy, support (the safety
portal), set or change password, blocked accounts, log out, and delete account
behind a typed confirmation. The footer shows the running Shorebird patch
number — the number to ask for in a bug report.

| | |
|---|---|
| Code | [`settings/`](../lib/src/settings) |

## Admin panel

Visible to admins from their own profile. Four tabs:

- **Analytics** — users, actives, growth, 30-day sign-up and post charts,
  engagement, top cities
- **Security** — the server's audit log, filterable by severity and type, with
  lock / unlock / revoke-sessions actions
- **Reports** — everything reported, with delete or dismiss
- **Users** — search, verify, grant official-event rights, delete

| | |
|---|---|
| Code | [`admin/`](../lib/src/admin) |
| API | `/api/auth/admin/…`, `/api/auth/admin/security/…` |
