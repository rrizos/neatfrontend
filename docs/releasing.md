# Releasing

Neat ships two ways:

- **A store release** — a new binary through App Store review and Google Play.
  Needed for anything native.
- **A Shorebird patch** — new Dart code pushed straight to installed apps, no
  review. Used for fixes between releases.

## What needs which

| Change | Patch | Store release |
|---|---|---|
| Dart code: layout, logic, strings, a bad condition | ✓ | |
| A new or upgraded plugin, anything in `pubspec.yaml`'s dependencies | | ✓ |
| `android/`, `ios/`, entitlements, permissions | | ✓ |
| Assets (images, `mapkit.js`) | | ✓ |
| The app version | | ✓ |
| **A Material icon the app has never used before** | | ✓ |

The last row bites quietly. Release builds tree-shake the icon font down to the
glyphs in use, and a patch cannot add glyphs back — a new `Icons.something`
renders as an empty box. New UI meant for a patch draws its icons with
`CustomPainter` or text instead (see the Greece-feed popup).

## Store release

```sh
# 1. Bump the version in pubspec.yaml (e.g. 2.0.8+25 → 2.0.9+26).
# 2. Cut the release with Shorebird, not flutter build:
shorebird release --platforms android      # instead of flutter build appbundle
shorebird release --platforms ios          # instead of flutter build ipa
# 3. Upload exactly those artifacts to Play Console / App Store Connect.
```

> **Upload the artifact `shorebird release` produced — never a separately
> built one.** A binary built any other way has no patch line: the store
> build and the Shorebird release no longer describe the same app, and every
> later patch goes to a release nobody has installed. Nothing fails at the
> time; fixes simply never arrive.

Use a version number that has never been used before, in either store or in
Shorebird.

## Patch

```sh
shorebird patch --platforms android --release-version 2.0.8+25
shorebird patch --platforms ios     --release-version 2.0.8+25
```

`--release-version` is the version **people have installed** — the pubspec
version at the time that release was cut, not the one in the working tree.
`--release-version=latest` targets the most recently uploaded release.

Installed apps check for a patch on every launch, download it in the
background, and switch to it on the **next cold start**. Nothing interrupts a
session or asks for a restart. To make devices fetch a new patch sooner, the
backend can send a silent push (`python manage.py send_code_push`, on the
backend's `referrals-ambassadors-killswitch` branch).

Settings shows the running patch number — the number to ask for in a bug
report.

### Trying a patch first

```sh
shorebird patch --platforms ios --release-version 2.0.8+25 --track beta
shorebird preview                                   # run a release + patch on a device
shorebird patches promote --release-version 2.0.8+25 --patch-number 3
```

### Undoing

A bad patch is rolled back from the [Shorebird console](https://console.shorebird.dev);
devices return to the last good code on their next launch. A bad **release**
cannot be undone that way — which is why fixes go out as patches.

### Inspecting

```sh
shorebird releases list
shorebird patches list --release-version 2.0.8+25
```

## One-time setup on a new machine

```sh
curl --proto '=https' --tlsv1.2 \
  https://raw.githubusercontent.com/shorebirdtech/install/main/install.sh -sSf | bash
shorebird login
shorebird doctor
```

The project is already registered: [`shorebird.yaml`](../shorebird.yaml) holds
the app id and is listed as an asset in `pubspec.yaml`. **Do not run
`shorebird init` again.** The app id is not a secret, and a build made without
that file ships an app that can never be patched.

Android release signing reads `android/key.properties` and the keystore it
points to; neither is in git. iOS signing is automatic through Xcode.

## Before a release

- `flutter test` and `flutter analyze`.
- If the release touches video upload: the app's compression target
  (`VideoQuality.Res1920x1080Quality` in `home_page.dart`) must still match the
  server's (`_TARGET_MAX_EDGE` in the backend's `posts/transcode.py`). When
  they drift apart, every upload is re-encoded and "processing" goes from about
  a second to twenty.
- If the release changes what the app sends or expects, check it against the
  server first — the server must keep answering every build still installed.
