import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

import '../../l10n/app_localizations.dart';
import '../core/api.dart';
import '../core/city_names.dart';
import '../core/invite_sheet.dart';
import '../core/locale_state.dart';
import '../core/locked_cities.dart';
import '../core/media_cache.dart';
import '../core/neat_loader.dart';
import 'city_locator.dart';
import 'greece_cities.dart';

// MapKit JS JWT — origin: netnest.net
const _kMapKitToken =
    'eyJraWQiOiIySDdDRjVUOVRSIiwidHlwIjoiSldUIiwiYWxnIjoiRVMyNTYifQ'
    '.eyJpc3MiOiJSWjM2UE5XUzgyIiwiaWF0IjoxNzUyMDkwNjM2LCJvcmlnaW4iO'
    'iJuZXRuZXN0Lm5ldCJ9.r9qHYkpSBP65h1O9HkVJcxiYN4rHgtwdHgLyhbS0f'
    'FnbZOlvx5LcYZELtt4Q7MBQEGDFICKLp-9nUpsMlA-ZuQ';

const _kMapKitCdnUrl = 'https://cdn.apple-mapkit.com/mk/5.x.x/mapkit.js';

// ─────────────────────────────────────────────────────────────────────────────
// Android: Apple Maps via MapKit JS
//
// Apple doesn't ship native MapKit for Android, so the map is MapKit JS in a
// WebView. The design keeps every stateful decision in exactly one place:
//
//  * Input — while the Flutter city card is open, the card's opaque barrier
//    swallows all touches before they can reach the WebView, so the page
//    holds no lock/unlock state of its own and nothing can ever be left
//    "stuck". A tapped pin is deselected right away; selection is a tap
//    signal, not state.
//  * Bounds — panning and zoom are fenced by the camera itself
//    (cameraBoundary + cameraZoomRange), so gestures stop at a smooth wall
//    instead of triggering corrective snap-back animations.
//  * Bridge — one JSON channel out (ready / pin / error) and one call in
//    (NeatMap.reset()). The widget only attaches the WebView after 'ready',
//    so a half-initialized page is never on screen.
//
// mapkit.js is inlined from the asset bundle so first paint never waits on a
// CDN, and prewarm() builds the whole page off-screen (the native WebView
// exists and runs JS before it is ever attached to the widget tree), so
// opening the map tab shows an already-rendered map.
/// How long focusCity() will wait for the WebView's page to report 'ready'
/// before giving up. Generous: this covers a cold sign-up with no prewarm,
/// where the page is built from scratch on a slow device.
const Duration _kReadyTimeout = Duration(seconds: 12);

class _AndroidMap {
  _AndroidMap._();

  final ValueNotifier<bool> ready = ValueNotifier(false);
  late final WebViewController controller;
  void Function(String city)? onPinTap;

  void reset() {
    controller.runJavaScript('NeatMap.reset()').catchError((Object e) {
      debugPrint('[map] reset: $e');
    });
  }

  /// Waits for the page to come up before flying, and resolves once the
  /// command has actually been issued so the caller can time what follows.
  ///
  /// Unlike iOS — where the native map is live the moment the platform view
  /// exists — this map is a WebView that has to load and run MapKit JS first.
  /// Firing NeatMap.focusCity() into a page that has not reached 'ready' just
  /// throws "NeatMap is not defined" into the catchError below, which is
  /// precisely how the sign-up fly-to went missing on Android.
  Future<void> focusCity(String name) async {
    if (!ready.value) {
      final loaded = Completer<void>();
      void onReady() {
        if (ready.value && !loaded.isCompleted) loaded.complete();
      }

      ready.addListener(onReady);
      try {
        await loaded.future.timeout(_kReadyTimeout);
      } catch (_) {
        debugPrint('[map] focusCity: page never became ready');
        return;
      } finally {
        ready.removeListener(onReady);
      }
    }
    final encoded = jsonEncode(name);
    await controller.runJavaScript('NeatMap.focusCity($encoded)').catchError((Object e) {
      debugPrint('[map] focusCity: $e');
    });
  }

  static String? _mapkitJs;
  static Future<_AndroidMap>? _warmed;
  static String? _warmedKey;

  static String _cacheKey(String homeCity, bool isDark) =>
      '${homeCity.trim().toLowerCase()}|$isDark';

  static Future<void> prewarm({required String homeCity, required bool isDark}) {
    final key = _cacheKey(homeCity, isDark);
    if (_warmed == null || _warmedKey != key) {
      _warmedKey = key;
      _warmed = _build(homeCity: homeCity, isDark: isDark);
    }
    return _warmed!.then((_) {});
  }

  /// Claims the prewarmed instance when it matches, else builds fresh. The
  /// cache slot is cleared either way — a non-matching leftover would just
  /// hold a dead WebView in memory.
  static Future<_AndroidMap> obtain({required String homeCity, required bool isDark}) {
    final warmed = _warmed;
    final matches = warmed != null && _warmedKey == _cacheKey(homeCity, isDark);
    _warmed = null;
    _warmedKey = null;
    if (matches) return warmed;
    return _build(homeCity: homeCity, isDark: isDark);
  }

  /// The hero's own warm slot, kept apart from [_warmed] because that one
  /// belongs to the map tab and is claimed destructively by [obtain].
  ///
  /// Unlike the tab's, this instance is *kept* rather than handed over: the
  /// hero appears on two different screens and may be revisited, and building
  /// a WebView costs the same second every time. One live map is a fair price
  /// for a hero that is there the moment the screen is.
  static final Map<bool, Future<_AndroidMap>> _heroes = {};

  /// The already-built hero for [isDark], or null if it is still building.
  ///
  /// Synchronous on purpose: the widget needs an answer during `initState`, and
  /// going through the future would cost a frame of empty placeholder even when
  /// the map has been ready for minutes.
  static _AndroidMap? _readyHeroes(bool isDark) => _heroesReady[isDark];
  static final Map<bool, _AndroidMap> _heroesReady = {};

  static _AndroidMap? warmHero({required bool isDark}) => _readyHeroes(isDark);

  /// A map for the onboarding hero: framed tight on Greece, and reused.
  static Future<_AndroidMap> buildHero({required bool isDark}) =>
      _heroes[isDark] ??= _build(
        homeCity: '',
        isDark: isDark,
        // Matches MapSnapshot.overview on iOS, so the two platforms open on
        // the same picture.
        centerLat: 38.6,
        centerLng: 24.0,
        spanLat: 5.2,
        spanLng: 5.2,
      ).then((map) {
        _heroesReady[isDark] = map;
        return map;
      });

  static Future<_AndroidMap> _build({
    required String homeCity,
    required bool isDark,
    double centerLat = 39.0,
    double centerLng = 22.9,
    double spanLat = 7.5,
    double spanLng = 7.5,
  }) async {
    if (_mapkitJs == null) {
      try {
        _mapkitJs = await rootBundle.loadString('assets/mapkit.js');
      } catch (e) {
        debugPrint('[map] mapkit.js asset unavailable, falling back to CDN: $e');
      }
    }
    final map = _AndroidMap._();
    final controller = WebViewController();
    map.controller = controller;
    controller
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(isDark ? const Color(0xff000000) : const Color(0xfff2f2f7))
      ..setNavigationDelegate(NavigationDelegate(
        onWebResourceError: (e) => debugPrint('[map] resource: ${e.description}'),
      ))
      ..addJavaScriptChannel('NeatBridge', onMessageReceived: map._onBridgeMessage);
    if (kDebugMode) {
      unawaited(controller.setOnConsoleMessage((m) => debugPrint('[map js] ${m.message}')));
    }
    final platform = controller.platform;
    if (platform is AndroidWebViewController) {
      // The page never scrolls (fixed, overflow:hidden canvas) — the native
      // edge-glow would only ever appear by mistake during a fast drag.
      unawaited(platform.setOverScrollMode(WebViewOverScrollMode.never));
    }
    unawaited(controller.loadHtmlString(
      _androidMapPage(
        homeCity: homeCity,
        isDark: isDark,
        inlineMapkitJs: _mapkitJs,
        centerLat: centerLat,
        centerLng: centerLng,
        spanLat: spanLat,
        spanLng: spanLng,
      ),
      // Must match the origin the MapKit JWT was issued for.
      baseUrl: 'https://netnest.net',
    ));
    return map;
  }

  void _onBridgeMessage(JavaScriptMessage message) {
    Object? decoded;
    try {
      decoded = jsonDecode(message.message);
    } catch (_) {
      return;
    }
    if (decoded is! Map<String, dynamic>) return;
    switch (decoded['event']) {
      case 'ready':
        ready.value = true;
      case 'pin':
        final city = decoded['city'];
        if (city is String && city.isNotEmpty) onPinTap?.call(city);
      case 'error':
        debugPrint('[map] js: ${decoded['message']}');
    }
  }
}

/// A still map of Greece for the onboarding heroes, on Android.
///
/// iOS renders those from `MKMapSnapshotter` ([CityMapSnapshot]); Apple ships
/// no equivalent for Android, so the hero was simply absent there — the
/// spectator and city-setup screens opened with their copy and no map above
/// it. This is the same MapKit page the map tab uses, framed tighter and with
/// every touch blocked, so it behaves as the picture it is meant to be.
///
/// Built fresh rather than taken from the prewarm cache: that instance
/// belongs to the map tab, and handing it over here would leave the tab to
/// build its own from cold at the moment it is opened.
class AndroidCityMapHero extends StatefulWidget {
  const AndroidCityMapHero({super.key, required this.isDark});

  final bool isDark;

  /// Whether this platform needs it — everywhere else has the snapshot.
  static bool get isSupported => !kIsWeb && Platform.isAndroid;

  @override
  State<AndroidCityMapHero> createState() => _AndroidCityMapHeroState();
}

class _AndroidCityMapHeroState extends State<AndroidCityMapHero> {
  _AndroidMap? _map;

  @override
  void initState() {
    super.initState();
    // Synchronously if it is already warm: awaiting an already-complete future
    // still costs a frame with nothing in it, and that frame is the flash of
    // empty grey this is here to remove.
    final warm = _AndroidMap.warmHero(isDark: widget.isDark);
    if (warm != null) {
      _map = warm;
    } else {
      _build();
    }
  }

  @override
  void didUpdateWidget(AndroidCityMapHero old) {
    super.didUpdateWidget(old);
    if (old.isDark != widget.isDark) {
      final warm = _AndroidMap.warmHero(isDark: widget.isDark);
      if (warm != null) {
        setState(() => _map = warm);
      } else {
        _build();
      }
    }
  }

  Future<void> _build() async {
    final map = await _AndroidMap.buildHero(isDark: widget.isDark);
    if (!mounted) return;
    setState(() => _map = map);
  }

  @override
  Widget build(BuildContext context) {
    final placeholder = ColoredBox(
      color: widget.isDark ? const Color(0xff000000) : const Color(0xfff2f2f7),
    );
    final map = _map;
    if (map == null) return placeholder;
    return ValueListenableBuilder<bool>(
      valueListenable: map.ready,
      builder: (context, ready, child) => ready ? child! : placeholder,
      // No gesture recognizers and no hit testing: a hero is scenery, and the
      // page under it has its own scrolling and buttons to get on with.
      child: IgnorePointer(
        child: WebViewWidget(controller: map.controller),
      ),
    );
  }
}

/// Builds the onboarding hero's map before a screen asks for it.
///
/// Android has no snapshotter, so the hero is the live map held still — and
/// building it means booting a WebView and fetching tiles, which took the top
/// third of the first screen a new user sees and left it empty until the
/// network answered. Warmed from the screens before it, that work happens
/// while they are reading something else.
Future<void> prewarmCityMapHero({required bool isDark}) {
  if (kIsWeb || !Platform.isAndroid) return Future.value();
  // Both themes: the hero follows the system, and a switch should not put
  // somebody back to watching an empty band.
  return Future.wait([
    _AndroidMap.buildHero(isDark: isDark),
    _AndroidMap.buildHero(isDark: !isDark),
  ]).then((_) {});
}

Future<void> prewarmCityMap({required String homeCity, required bool isDark}) {
  if (kIsWeb || !Platform.isAndroid) return Future.value();
  return _AndroidMap.prewarm(homeCity: homeCity, isDark: isDark);
}

// ─────────────────────────────────────────────────────────────────────────────
// Public widget
// ─────────────────────────────────────────────────────────────────────────────

class CityMapView extends StatefulWidget {
  const CityMapView({
    super.key,
    required this.token,
    required this.homeCity,
    this.username = '',
    required this.onOpenUserProfile,
    required this.onCitySelected,
    this.isSignUp = false,
    this.isEditProfile = false,
  this.onCardOpened,
  this.onCardClosed,
  });

  final String token;
  final String homeCity;

  /// Who is doing the inviting, for the link on a locked city's invite sheet.
  /// Empty at sign-up, where there is no account yet — the sheet copes.
  final String username;
  final ValueChanged<String> onOpenUserProfile;
  final ValueChanged<String> onCitySelected;
  final bool isSignUp;
  /// True when opened from the edit-profile city picker.
  /// Changes the card button text to "Μετακόμισε στην/στον/… {city}".
  final bool isEditProfile;
  final VoidCallback? onCardOpened;
  final VoidCallback? onCardClosed;

  @override
  State<CityMapView> createState() => _CityMapViewState();
}

class _CityMapViewState extends State<CityMapView> {
  // ── iOS channel ──────────────────────────────────────────────────────────
  static const _iosChannel = MethodChannel('neat/native_city_map_channel');

  // The channel is one shared name, so only one handler can be installed at a
  // time. Two maps can exist at once (sign-up, and the home tab's), and the
  // second one to be torn down used to clear the handler out from under the
  // first — after which every 'citySelected' from the live map went nowhere:
  // no card, and so nothing left to call zoomOut. Tracking the owner means
  // only the instance that installed the handler can remove it.
  static Object? _iosHandlerOwner;

  _AndroidMap? _androidMap;
  // The same map as _androidMap, but available from the moment it is asked
  // for rather than only once it has been built. Sign-up's auto-focus resolves
  // the device's city on its own schedule and regularly wins that race, and
  // firing at a null _androidMap simply did nothing — which is why Android
  // never travelled to the detected city while iOS, whose native map exists
  // with the platform view, always did.
  Future<_AndroidMap>? _androidMapPending;
  // Guards against an in-flight obtain() from a superseded theme/config
  // finishing late and overwriting the newer map.
  int _mapEpoch = 0;

  // ── UI state ──────────────────────────────────────────────────────────────
  GreeceCity? _activeCity;
  String? _joiningCityName;

  // Bumped whenever the card is dismissed, to build a fresh platform view.
  //
  // On iOS a live map that has had a full-screen Flutter layer over it does
  // not reliably get its gestures back once that layer goes away — the map
  // still draws, but no longer pans, which is the "it became a photo" people
  // hit after opening a city and closing it again. This codebase has met the
  // same limitation before and worked around it by not putting the live map
  // under Flutter layers at all (see CitySetupPage's doc comment); here the
  // card has to sit over the map, so the map is rebuilt instead.
  //
  // The cost is a tile reload, and nothing else: the card only ever closes
  // back to the country-wide view, which is exactly where a new map starts,
  // so there is no camera state worth preserving across the swap.
  int _mapGeneration = 0;
  Timer? _mapRebuild;
  Brightness _brightness = Brightness.dark;
  bool _androidInitDone = false;

  // Current heat values per city name, 0.0–1.0. Empty until the first
  // successful fetch. Cold (0) cities are absent from the server response.
  Map<String, double> _cityHeat = {};

  // Lock state per city name. Empty until the first successful fetch.
  // Only contains cities that have a CityConfig row on the server.
  Map<String, CityLockInfo> _cityLocks = {};

  // ─────────────────────────────────────────────────────────────────────────
  // Lifecycle
  // ─────────────────────────────────────────────────────────────────────────

  @override
  void initState() {
    super.initState();
    _iosHandlerOwner = this;
    _iosChannel.setMethodCallHandler(_onNativeCall);
    if (widget.isSignUp) unawaited(_preselectCurrentCity());
    if (!widget.isSignUp) unawaited(_fetchCityHeat());
    if (kLockedCitiesEnabled) unawaited(_fetchCityLocks());
  }

  /// How long the map is given to reach the detected city before the card
  /// covers it: a settle at the country view, the glide across to the city,
  /// and a two-stage descent onto it — all set on both native sides.
  ///
  /// The native legs are chained on arrival rather than run to a stopwatch, so
  /// this cannot be derived exactly; it is a comfortable margin over the
  /// typical flight. Land the card any earlier and it hides the movement that
  /// is the whole point of showing someone where their city is.
  static const _kFocusTravel = Duration(milliseconds: 2400);

  /// Asks for location permission and, if it is granted, opens the card for
  /// the city the device is in so the user only has to press connect.
  ///
  /// The map travels there first. Dropping the card straight onto a map still
  /// showing the whole country gave no sense of where "your city" is; flying
  /// to it and then presenting the card reads as one movement.
  Future<void> _preselectCurrentCity() async {
    final name = await CityLocator.detectCity();
    // The prompt is modal and the fix can take seconds — by now the user may
    // have left, or already picked a city by hand. Never override either.
    if (!mounted || name == null || _activeCity != null) return;

    // Awaited, so _kFocusTravel is measured from when the map actually starts
    // moving. On Android that can be a second or two after detection resolves
    // (the WebView still has to load), and timing the card from detection
    // instead used to drop it over a map that had not gone anywhere.
    await _focusNativeCity(name);
    if (!mounted || _activeCity != null) return;

    await Future<void>.delayed(_kFocusTravel);
    // Re-check: the wait is long enough for the user to have tapped a pin of
    // their own, and their choice wins over the one we guessed.
    if (!mounted || _activeCity != null) return;
    _onCityPinTapped(name);
  }

  /// Zooms the map to [name] without a tap, on whichever map is in play.
  /// Completes once the map has been told to travel, not when it arrives.
  Future<void> _focusNativeCity(String name) async {
    if (kIsWeb) return;
    // Never lets a failure to travel stop the card from opening — a map that
    // stayed put is the old behaviour, a sign-up stuck with no card is not.
    // iOS installs the channel handler with the platform view, so an early
    // detection can still find nothing listening there.
    try {
      if (Platform.isAndroid) {
        // Not `_androidMap?.` — that field is only set once the map is built,
        // and this runs on location's schedule, which is often sooner.
        final pending = _androidMapPending;
        if (pending == null) return;
        final map = await pending;
        if (!mounted) return;
        await map.focusCity(name);
      } else if (Platform.isIOS) {
        await _iosChannel.invokeMethod('focusCity', name);
      }
    } catch (e) {
      debugPrint('[map] focusNativeCity: $e');
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final newBrightness = Theme.of(context).brightness;
    final changed = newBrightness != _brightness;
    _brightness = newBrightness;
    if (kIsWeb) return;
    if (Platform.isAndroid) {
      // First build, or the theme flipped — either way the page must be
      // (re)built for the right color scheme.
      if (!_androidInitDone || changed) {
        _androidInitDone = true;
        _initAndroid();
      }
    } else if (Platform.isIOS && changed) {
      _iosChannel.invokeMethod('updateColorScheme', _brightness == Brightness.dark);
    }
  }

  @override
  void dispose() {
    _mapRebuild?.cancel();
    if (identical(_iosHandlerOwner, this)) {
      _iosChannel.setMethodCallHandler(null);
      _iosHandlerOwner = null;
    }
    _androidMap?.onPinTap = null;
    super.dispose();
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Native → Flutter  (iOS)
  // ─────────────────────────────────────────────────────────────────────────

  Future<void> _onNativeCall(MethodCall call) async {
    if (call.method == 'citySelected') {
      final name = call.arguments?.toString() ?? '';
      if (name.isNotEmpty && mounted) _onCityPinTapped(name);
    }
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Android WebView
  // ─────────────────────────────────────────────────────────────────────────

  Future<void> _initAndroid() async {
    final epoch = ++_mapEpoch;
    // Published before the first await so a waiter that arrives during the
    // build gets this map rather than nothing.
    final pending = _AndroidMap.obtain(
      homeCity: widget.homeCity,
      isDark: _brightness == Brightness.dark,
    );
    _androidMapPending = pending;
    final map = await pending;
    if (!mounted || epoch != _mapEpoch) return;
    map.onPinTap = _onCityPinTapped;
    setState(() => _androidMap = map);
    // Push any heat/lock data that arrived before the map was ready.
    _pushHeatToAndroid();
    _pushLocksToAndroid();
  }

  // ─────────────────────────────────────────────────────────────────────────
  // City heat
  // ─────────────────────────────────────────────────────────────────────────

  /// Fetches the current per-city heat from the backend and pushes it to both
  /// map platforms. Cold cities (< 0.33) show a plain green pin; warm cities
  /// (0.33–0.65) show a yellow pin with gentle animated flames; hot cities
  /// (≥ 0.66) show an orange pin with intense animated flames.
  Future<void> _fetchCityHeat() async {
    try {
      final resp = await http.get(
        Uri.parse('$apiBaseUrl/api/posts/city-heat/'),
      );
      if (resp.statusCode == 200) {
        final data = jsonDecode(resp.body) as Map<String, dynamic>;
        if (!mounted) return;
        _cityHeat = data.map(
          (k, v) => MapEntry(k, (v as num).toDouble()),
        );
        _pushHeatToAndroid();
        _pushHeatToIos();
      }
    } catch (_) {}
  }

  void _pushHeatToAndroid() {
    final map = _androidMap;
    if (map == null || _cityHeat.isEmpty) return;
    map.controller
        .runJavaScript('NeatMap.updateHeat(${jsonEncode(_cityHeat)});')
        .catchError((Object _) {});
  }

  void _pushHeatToIos() {
    if (_cityHeat.isEmpty) return;
    _iosChannel
        .invokeMethod<void>('updateHeat', _cityHeat)
        .catchError((Object _) {});
  }

  // ─────────────────────────────────────────────────────────────────────────
  // City locks
  // ─────────────────────────────────────────────────────────────────────────

  Future<void> _fetchCityLocks() async {
    try {
      final resp = await http.get(cityLocksEndpoint);
      if (resp.statusCode == 200) {
        final data = jsonDecode(resp.body) as Map<String, dynamic>;
        final raw = data['locks'] as Map<String, dynamic>? ?? {};
        if (!mounted) return;
        _cityLocks = raw.map((k, v) =>
            MapEntry(k, CityLockInfo.fromJson(v as Map<String, dynamic>)));
        _pushLocksToAndroid();
        _pushLocksToIos();
        // Rebuild so the locked card logic applies to any pre-selected city.
        if (mounted) setState(() {});
      }
    } catch (_) {}
  }

  /// Compact lock payload: {"Ρόδος": {"locked": true, "progress": 0.24}, ...}
  Map<String, dynamic> _lockPayload() {
    final result = <String, dynamic>{};
    for (final city in greeceCities) {
      final isLocked = isCityLocked(city.name, _cityLocks);
      if (!isLocked) continue;
      final info = _cityLocks[city.name];
      result[city.name] = {
        'locked': true,
        'progress': info?.progress ?? 0.0,
      };
    }
    return result;
  }

  void _pushLocksToAndroid() {
    final map = _androidMap;
    if (map == null) return;
    final payload = _lockPayload();
    map.controller
        .runJavaScript('NeatMap.updateLock(${jsonEncode(payload)});')
        .catchError((Object _) {});
  }

  void _pushLocksToIos() {
    final payload = _lockPayload();
    // Always send — even an empty payload tells iOS to clear rings on
    // any city that was previously locked but has since unlocked.
    _iosChannel
        .invokeMethod<void>('updateLock', payload)
        .catchError((Object _) {});
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Shared event handlers
  // ─────────────────────────────────────────────────────────────────────────

  // Shows the card immediately — no awaits on the way. The card's
  // CachedNetworkImage paints a placeholder and loads the real image on its
  // own; while the card is up, its opaque barrier is what blocks map input.
  void _onCityPinTapped(String name) {
    final city = greeceCities.firstWhere(
      (c) => c.name == name,
      orElse: () => greeceCities.first,
    );
    if (_activeCity?.name == city.name) return;

    // Locked cities are only tappable in sign-up mode (to show the join card).
    // In edit-profile and regular spectator maps they are silently non-interactive.
    if (kLockedCitiesEnabled && !widget.isSignUp && isCityLocked(name, _cityLocks)) {
      return;
    }

    if (mounted) {
      setState(() => _activeCity = city);
      widget.onCardOpened?.call();
    }
  }

  void _closeCard() {
    if (_activeCity == null) return;
    setState(() => _activeCity = null);
    widget.onCardClosed?.call();
    // Always animate out first. The rebuild that follows on iOS is only there
    // to restore gestures; letting it replace the animation would drop the
    // user at the country view with no sense of having travelled back.
    _resetNativeMap();
    if (_needsFreshMapAfterOverlay) _scheduleMapRebuild();
  }

  /// iOS only: see [_mapGeneration]. Elsewhere the map survives having Flutter
  /// drawn over it, so it is reset in place rather than rebuilt.
  bool get _needsFreshMapAfterOverlay => !kIsWeb && Platform.isIOS;

  /// Long enough for the zoom-out to finish before the map is swapped, so the
  /// new one is built at the camera the old one just animated to and the
  /// exchange is invisible.
  static const _kZoomOutSettle = Duration(milliseconds: 900);

  void _scheduleMapRebuild() {
    _mapRebuild?.cancel();
    _mapRebuild = Timer(_kZoomOutSettle, () {
      // A card opened again during the wait means the map is under an overlay
      // once more; rebuilding now would swap it out from under the card, and
      // the next close will schedule this again anyway.
      if (!mounted || _activeCity != null) return;
      setState(() => _mapGeneration++);
      // The new NativeCityMapView starts all city annotations at heat = 0
      // (green). Push cached heat so the fresh map gets the right tier colours
      // as soon as its channel handler is installed.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _pushHeatToIos();
        if (mounted) _pushLocksToIos();
      });
    });
  }

  void _joinCity() {
    final city = _activeCity;
    if (city == null) return;

    // Optimistically increment the member count for this city the moment the
    // button is pressed — before the profile-save round trip. Both native maps
    // are updated immediately so the pin ring and any visible card reflect the
    // new X+1 / Y numbers straight away.
    if (kLockedCitiesEnabled) {
      final info = _cityLocks[city.name];
      if (info != null) {
        final newCount  = info.memberCount + 1;
        final nowOpen   = !info.isLocked ? false : newCount >= info.threshold;
        _cityLocks = {
          ..._cityLocks,
          city.name: CityLockInfo(
            isLocked: nowOpen ? false : info.isLocked,
            threshold: info.threshold,
            memberCount: newCount,
          ),
        };
        _pushLocksToAndroid();
        _pushLocksToIos();
      }
    }

    widget.onCardClosed?.call();
    setState(() {
      _activeCity = null;
      _joiningCityName = city.name;
    });
    _resetNativeMap();
    Future<void>.delayed(const Duration(milliseconds: 1500), () {
      if (!mounted) return;
      widget.onCitySelected(city.name);
    });
  }

  // Called on every card-close path — dismiss AND join — to zoom the map
  // back out to the overview.
  void _resetNativeMap() {
    if (kIsWeb) return;
    if (Platform.isAndroid) {
      _androidMap?.reset();
    } else if (Platform.isIOS) {
      _iosChannel.invokeMethod('zoomOut');
    }
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Build
  // ─────────────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final city = _activeCity;
    final isDark = _brightness == Brightness.dark;
    return Stack(
      children: [
        Positioned.fill(
          child: _MapLayer(
            // Changing key = new platform view; see [_mapGeneration].
            key: ValueKey(_mapGeneration),
            androidMap: _androidMap,
            homeCity: widget.homeCity,
            isDark: isDark,
            isSignUp: widget.isSignUp,
          ),
        ),

        if (city != null)
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _closeCard,
              child: ColoredBox(
                color: Colors.black.withValues(alpha: 0.45),
                child: Center(
                  child: GestureDetector(
                    onTap: () {},
                    child: kLockedCitiesEnabled && isCityLocked(city.name, _cityLocks)
                        ? _LockedCityCard(
                            city: city,
                            imageUrl: city.imageUrl,
                            lockInfo: _cityLocks[city.name],
                            username: widget.username,
                            token: widget.token,
                            onClose: _closeCard,
                            onJoin: _joinCity,
                          )
                        : _CityCard(
                            city: city,
                            imageUrl: city.imageUrl,
                            onClose: _closeCard,
                            onJoin: _joinCity,
                            isSignUp: widget.isSignUp,
                            isEditProfile: widget.isEditProfile,
                          ),
                  ),
                ),
              ),
            ),
          ),

        if (_joiningCityName != null)
          Positioned.fill(
            // Follows the theme. This covers the whole screen while the city
            // loads, so leaving it black meant a light-mode user watched the
            // app go dark for a second and come back.
            child: ColoredBox(
              color: isDark ? Colors.black : Colors.white,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  NeatLoader(size: 72, color: isDark ? Colors.white : Colors.black),
                  const SizedBox(height: 24),
                  Text(
                    AppLocalizations.of(context).joiningCity(_joiningCityName!),
                    style: TextStyle(
                      color: isDark ? Colors.white : Colors.black,
                      fontSize: 18,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Android map page
//
// A self-contained HTML document. The page exposes exactly one JS object
// (NeatMap) and talks back over exactly one channel (NeatBridge, JSON).
// mapkit.js is inlined from the asset bundle when available so the page
// boots without any network; the CDN is only a fallback.
// ─────────────────────────────────────────────────────────────────────────────

String _androidMapPage({
  required String homeCity,
  required bool isDark,
  String? inlineMapkitJs,
  // The opening framing. The hero screens want Greece tighter than the map
  // tab does, because they show it in a short strip rather than a full page.
  double centerLat = 39.0,
  double centerLng = 22.9,
  double spanLat = 7.5,
  double spanLng = 7.5,
}) {
  final home = homeCity.trim().toLowerCase();
  final config = jsonEncode({
    'token': _kMapKitToken,
    'dark': isDark,
    'center': [centerLat, centerLng],
    'span': [spanLat, spanLng],
    'cities': [
      for (final c in greeceCities)
        if (c.name.trim().toLowerCase() != home)
          {
            'name': c.name,
            'lat': c.latitude,
            'lng': c.longitude,
            'priority': c.displayPriority,
          },
    ],
  });
  final bg = isDark ? '#0a0a0a' : '#f2f2f7';

  // StringBuffer so the ~800 KB of minified mapkit.js is appended verbatim,
  // never embedded inside a Dart string literal.
  final page = StringBuffer();

  page.write('''<!DOCTYPE html>
<html>
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width,initial-scale=1.0,maximum-scale=1.0,user-scalable=no">
  <style>
    html, body { margin:0; padding:0; width:100%; height:100%; overflow:hidden; background:$bg; }
    /* touch-action:none hands every pointer straight to MapKit. Without it
       the WebView first arbitrates each drag as a possible page scroll or
       pinch-zoom, and the map only hears about the gesture ~100-300ms in. */
    #map { position:fixed; inset:0; background:$bg; touch-action:none; }
    /* No tap-highlight flashes on pin taps — this page is a map, not a
       document. */
    * { -webkit-tap-highlight-color:transparent; -webkit-user-select:none; user-select:none; }

    /* ── Flame-only overlay elements ─────────────────────────────────────
       Each warm/hot city gets a separate 1×1 px annotation placed above the
       native MarkerAnnotation. Five flame "fingers" hang off it via
       overflow:visible, each with a different base lean angle (--a) so they
       fan out across the pin top instead of forming a single spike.
       The native pin keeps its shape entirely — we only add fire above it.
       ──────────────────────────────────────────────────────────────────── */
    .fl { position:relative; width:1px; height:1px; overflow:visible; pointer-events:none; }
    /* Common base shape for all flame fingers.
       90% vertical border-radius at the top corners makes the tip sharp and
       pointed — wide base, narrows quickly to an apex like a real flame. */
    .fl .f1,.fl .f2,.fl .f3,.fl .f4 {
      position:absolute; bottom:0;
      border-radius:50% 50% 40% 40% / 90% 90% 50% 50%;
      transform-origin:50% 100%;
      will-change:transform,opacity; pointer-events:none; }

    /* ── Tier 1: warm — 3 yellow tongues, tight group, mostly upward ──── */
    .fl.t1 .f1 { width:8px;  height:20px; left:-11px; --a:-5deg;
      background:radial-gradient(ellipse at 50% 88%,rgba(255,235,0,.92),rgba(255,190,0,.80) 55%,transparent);
      animation:fw 1.40s ease-in-out infinite; animation-delay:-0.10s; }
    .fl.t1 .f2 { width:10px; height:26px; left:-5px;  --a:0deg;
      background:radial-gradient(ellipse at 50% 88%,rgba(255,255,140,.95),rgba(255,220,0,.88) 50%,rgba(255,175,0,.55) 76%,transparent);
      animation:fw 1.20s ease-in-out infinite; animation-delay:0s; }
    .fl.t1 .f3 { width:8px;  height:18px; left:2px;   --a:6deg;
      background:radial-gradient(ellipse at 50% 88%,rgba(255,225,0,.90),rgba(255,180,0,.78) 55%,transparent);
      animation:fw 1.55s ease-in-out infinite; animation-delay:-0.50s; }

    /* ── Tier 2: hot — 4 orange tongues, uneven heights (18/30/24/16 px) ─
       Leaning at most 11° so they go UP, not out. One tall tongue breaks
       the silhouette like fire does — never a symmetric crown shape.      */
    .fl.t2 .f1 { width:9px;  height:18px; left:-14px; --a:-8deg;
      background:radial-gradient(ellipse at 50% 85%,rgba(255,140,0,.90),rgba(255,52,0,.82) 50%,rgba(180,12,0,.28) 82%,transparent);
      animation:fh 0.66s ease-in-out infinite; animation-delay:-0.09s; }
    .fl.t2 .f2 { width:11px; height:30px; left:-8px;  --a:-2deg;
      background:radial-gradient(ellipse at 50% 85%,rgba(255,222,0,.96),rgba(255,102,0,.88) 42%,rgba(210,22,0,.36) 78%,transparent);
      animation:fh 0.52s ease-in-out infinite; animation-delay:-0.28s; }
    .fl.t2 .f3 { width:10px; height:24px; left:-1px;  --a:5deg;
      background:radial-gradient(ellipse at 50% 85%,rgba(255,200,0,.92),rgba(255,85,0,.85) 44%,rgba(200,15,0,.32) 80%,transparent);
      animation:fh 0.70s ease-in-out infinite; animation-delay:0s; }
    .fl.t2 .f4 { width:8px;  height:16px; left:6px;   --a:11deg;
      background:radial-gradient(ellipse at 50% 85%,rgba(255,118,0,.88),rgba(255,44,0,.78) 50%,rgba(172,8,0,.26) 83%,transparent);
      animation:fh 0.58s ease-in-out infinite; animation-delay:-0.17s; }

    /* Warm: gentle sway around --a, slow breathing */
    @keyframes fw {
      0%   { transform:rotate(var(--a)) scaleY(1.00); opacity:.82 }
      30%  { transform:rotate(calc(var(--a) + 6deg)) scaleY(1.10); opacity:.90 }
      60%  { transform:rotate(calc(var(--a) - 5deg)) scaleY(0.92); opacity:.74 }
      85%  { transform:rotate(calc(var(--a) + 3deg)) scaleY(1.05); opacity:.86 }
      100% { transform:rotate(var(--a)) scaleY(1.00); opacity:.82 }
    }
    /* Hot: tongue surges up (scaleY rises, scaleX narrows — fire pulls thin
       when it stretches) then collapses (scaleX widens, scaleY drops).
       Sway angles are ≤13° so the motion stays vertical. */
    @keyframes fh {
      0%   { transform:rotate(var(--a)) scaleX(1.00) scaleY(1.00); opacity:.88 }
      18%  { transform:rotate(calc(var(--a) +  9deg)) scaleX(0.72) scaleY(1.28); opacity:1.0  }
      36%  { transform:rotate(calc(var(--a) -  8deg)) scaleX(1.18) scaleY(0.74); opacity:.66 }
      56%  { transform:rotate(calc(var(--a) +  6deg)) scaleX(0.80) scaleY(1.20); opacity:.92 }
      76%  { transform:rotate(calc(var(--a) -  5deg)) scaleX(1.10) scaleY(0.82); opacity:.72 }
      92%  { transform:rotate(calc(var(--a) +  2deg)) scaleX(0.90) scaleY(1.10); opacity:.88 }
      100% { transform:rotate(var(--a)) scaleX(1.00) scaleY(1.00); opacity:.88 }
    }
  </style>
</head>
<body>
  <div id="map"></div>
  <script>
    'use strict';
    var NeatMap = (function () {
      var map = null;
      var allPinsRef = [];
      /* The same pins, best known first — the order decluttering walks. */
      var rankedPins = [];
      var userTouched = false;
      var settleTimer = null;

      /* Heat values received before NeatMap.start() finishes are queued here
         and replayed once the map and all pins exist. */
      var pendingHeat = null;

      /* Marker colours per tier. */
      var TIER_COLORS = ['#34C759', '#FFCC00', '#FF6A00'];

      /* Lock state: city name → {locked: bool, progress: 0-1}. */
      var lockData = {};
      /* SVG ring overlays per city name. */
      var lockRings = {};

      /* Coordinate lookup for flame overlay creation during updateHeat. */
      var cityCoords = {};

      /* Build a flame-only overlay element for tier 1 or 2.
         Tier 1 (warm) gets 3 tongues — minimal, going upward.
         Tier 2 (hot)  gets 4 tongues — more intensity, uneven heights. */
      function makeFlameEl(tier) {
        var el = document.createElement('div');
        el.className = 'fl t' + tier;
        el.innerHTML = tier === 1
          ? '<div class="f1"></div><div class="f2"></div><div class="f3"></div>'
          : '<div class="f1"></div><div class="f2"></div><div class="f3"></div><div class="f4"></div>';
        return el;
      }

      /* Set once focusCity() has aimed the camera somewhere deliberate. From
         then on the home-framing retries below must only re-apply the fence,
         never the country-wide region: their whole job is to correct a camera
         that nothing has claimed yet, and left unguarded they land squarely on
         top of the sign-up fly-to and snap it back to the whole of Greece. */
      var cameraClaimed = false;
      var focusAttempts = 0;

      function post(payload) {
        try { NeatBridge.postMessage(JSON.stringify(payload)); } catch (e) {}
      }

      var homeRegion = { center: [39.0, 22.9], span: [7.5, 7.5] };

      function overview() {
        return new mapkit.CoordinateRegion(
          new mapkit.Coordinate(homeRegion.center[0], homeRegion.center[1]),
          new mapkit.CoordinateSpan(homeRegion.span[0], homeRegion.span[1])
        );
      }

      // Same fence as the native iOS map: the camera center may not leave a
      // padded Greece box (center 38,24, span 12x16) and zoom-out is capped
      // at 2,500,000 m. NOTE: in MapKit JS cameraBoundary takes a
      // CoordinateRegion — assigning a BoundingRegion (the obvious guess,
      // and what an earlier version did) is silently rejected, which is why
      // the fence never held.
      function applyFence() {
        try {
          map.cameraBoundary = new mapkit.CoordinateRegion(
            new mapkit.Coordinate(38.0, 24.0),
            new mapkit.CoordinateSpan(12.0, 16.0)
          );
        } catch (e) {}
        try { map.cameraZoomRange = new mapkit.CameraZoomRange(1000, 2500000); } catch (e) {}
      }

      /* The fence is re-applied on every pass — it is cheap and the comment
         above explains why it needs the repetition — but the framing is not,
         once someone has claimed the camera. */
      function applyHome() {
        applyFence();
        if (userTouched || cameraClaimed) return;
        map.region = overview();
      }

      // The page usually boots PREWARMED, in a WebView not yet attached to
      // the widget tree — the viewport is 0x0 or a placeholder size, and it
      // grows to the real screen size in steps. Anything MapKit is told at a
      // wrong size produces a wrong result once the final size arrives (US
      // default view, or Greece framed absurdly far out for a tiny
      // viewport). There is no single reliable "final size is in" moment,
      // so: every resize re-applies the home framing, debounced so only the
      // last size of a layout burst wins — and all of it stops permanently
      // the first time the user actually touches the map, so a late settle
      // can never yank the view away from them.
      function scheduleHome() {
        if (userTouched || !map) return;
        if (settleTimer) clearTimeout(settleTimer);
        settleTimer = setTimeout(function () {
          settleTimer = null;
          if (!userTouched && map) applyHome();
        }, 120);
      }

      document.addEventListener('touchstart', function () {
        userTouched = true;
        if (settleTimer) { clearTimeout(settleTimer); settleTimer = null; }
      }, { capture: true, passive: true, once: true });
      window.addEventListener('resize', scheduleHome);

      function start(config) {
        try {
          if (config.center && config.span) {
            homeRegion = { center: config.center, span: config.span };
          }
          mapkit.init({
            authorizationCallback: function (done) { done(config.token); }
          });

          map = new mapkit.Map('map', {
            colorScheme: config.dark ? mapkit.Map.ColorSchemes.Dark
                                     : mapkit.Map.ColorSchemes.Light,
            isRotationEnabled: false,
            showsCompass: mapkit.FeatureVisibility.Hidden,
            showsScale: mapkit.FeatureVisibility.Hidden,
            showsMapTypeControl: false,
            showsZoomControl: false,
            showsUserLocationControl: false
          });
          try { map.isPitchEnabled = false; } catch (e) {}
          try { map.pointOfInterestFilter = mapkit.PointOfInterestFilter.excludingAllCategories; } catch (e) {}

          applyHome();
          // Capped retries cover the cases where attach never changes the
          // viewport size (so no resize fires) or an event is missed; each
          // one is a no-op after the user's first touch.
          [250, 750, 1500, 3000].forEach(function (ms) {
            setTimeout(scheduleHome, ms);
          });

          config.cities.forEach(function (c) {
            // Store coords for later flame-overlay creation in updateHeat.
            cityCoords[c.name] = { lat: c.lat, lng: c.lng };

            // Native MarkerAnnotation — unchanged appearance.
            var pin = new mapkit.MarkerAnnotation(
              new mapkit.Coordinate(c.lat, c.lng),
              { title: c.name, color: '#34C759', calloutEnabled: false }
            );
            pin._neatPriority = c.priority || 400;
            pin._neatName = c.name;
            pin._neatTier = 0;
            pin._neatFlame = null;  // flame overlay annotation, if any
            pin.addEventListener('select', function () {
              // Mirror iOS: the pin stays selected (raised) while its card is
              // open; reset() deselects it when the card closes. While the
              // card is up the Flutter overlay swallows all map input, so no
              // lock is needed here.
              map.setRegionAnimated(new mapkit.CoordinateRegion(
                new mapkit.Coordinate(c.lat, c.lng),
                new mapkit.CoordinateSpan(0.63, 0.81)
              ));
              post({ event: 'pin', city: c.name });
            });
            allPinsRef.push(pin);
            map.addAnnotation(pin);
          });

          rankedPins = allPinsRef.slice().sort(function (a, b) {
            return b._neatPriority - a._neatPriority;
          });

          /* Show as many cities as the screen can hold.
             ────────────────────────────────────────────────────────────────
             Every pin is projected to a screen point and taken in order of
             priority; a pin is shown unless its marker would overlap one
             already placed, in which case it waits for a zoom that gives the
             pair room. The result is a map that fills up as you go in — the
             small towns are there the moment they stop fighting a city for
             the same patch of screen, rather than at a zoom threshold
             somebody guessed in advance. Mirrors applyDeclutter() in
             NativeCityMap.swift, so both platforms fill up alike.

             The gaps are the marker's own footprint in CSS px — taller than
             it is wide, because it is a balloon, and treating it as a circle
             would waste the horizontal room a wide country on a narrow screen
             has least of. Smaller than the iOS numbers: MapKit JS draws
             smaller pins. */
          var PIN_GAP_X = 32;
          var PIN_GAP_Y = 40;
          var PIN_MARGIN = 80;       /* keep pins just off-screen placed too */

          function updatePinVisibility() {
            try {
              var w = window.innerWidth;
              var h = window.innerHeight;
              if (!w || !h) return;
              var placed = [];
              rankedPins.forEach(function (p) {
                var pt = map.convertCoordinateToPointOnPage(p.coordinate);
                if (!pt) { p.visible = false; return; }
                var show =
                  pt.x > -PIN_MARGIN && pt.x < w + PIN_MARGIN &&
                  pt.y > -PIN_MARGIN && pt.y < h + PIN_MARGIN;
                for (var i = 0; show && i < placed.length; i++) {
                  var dx = (pt.x - placed[i].x) / PIN_GAP_X;
                  var dy = (pt.y - placed[i].y) / PIN_GAP_Y;
                  if (dx * dx + dy * dy < 1) show = false;
                }
                if (show) placed.push(pt);
                p.visible = show;
                // Mirror visibility to the flame overlay (if any).
                if (p._neatFlame) p._neatFlame.visible = show;
                // Mirror visibility to the lock ring (if any).
                if (lockRings[p._neatName]) lockRings[p._neatName].visible = show;
              });
            } catch (e) {}
          }
          map.addEventListener('region-change-end', updatePinVisibility);
          // region-change-end only fires for animated region changes, not
          // instant `map.region = ...` assignments, and the projection is
          // meaningless until the page has a real size — so run it again as
          // the map settles into its first layout.
          [300, 800, 2000].forEach(function (ms) { setTimeout(updatePinVisibility, ms); });
          window.addEventListener('resize', updatePinVisibility);

          // Apply any heat that arrived via updateHeat() before start() ran.
          if (pendingHeat) {
            var h = pendingHeat; pendingHeat = null;
            updateHeat(h);
          }

          // Apply default lock state immediately so pins are gray from the
          // first render, without waiting for updateLock() from the server.
          // All cities except the always-open whitelist start locked at 0%.
          // updateLock() from _fetchCityLocks() will overwrite with real data.
          if (Object.keys(lockData).length === 0) {
            var ALWAYS_OPEN = { 'Αθήνα': true, 'Θεσσαλονίκη': true };
            var defaultLock = {};
            allPinsRef.forEach(function (p) {
              if (!ALWAYS_OPEN[p._neatName]) {
                defaultLock[p._neatName] = { locked: true, progress: 0 };
              }
            });
            updateLock(defaultLock);
          }

          post({ event: 'ready' });
        } catch (e) {
          post({ event: 'error', message: String(e) });
        }
      }

      /* Zooms to a city by name without waiting for a tap, so sign-up can
         travel to the city it detected rather than dropping the card over an
         untouched map of the whole country. */
      function focusCity(name) {
        if (!map) return;
        /* The WebView reaches 'ready' while it is still off the widget tree,
           so the element can be 0x0 here. Every region below would then be
           computed against a viewport with no size and land nowhere — and
           because focusing claims the camera, nothing would come along to
           correct it. Wait for a real layout instead. */
        var el = document.getElementById('map');
        if (el && (el.clientWidth === 0 || el.clientHeight === 0)) {
          if (focusAttempts++ < 40) setTimeout(function () { focusCity(name); }, 100);
          return;
        }
        var target = null;
        map.annotations.forEach(function (a) {
          if (a.title === name) target = a;
        });
        if (!target) return;

        cameraClaimed = true;
        if (settleTimer) { clearTimeout(settleTimer); settleTimer = null; }
        /* Two stages so it reads as travel rather than a cut: glide across
           the country at the height you were already at, then descend once
           the city is under you.

           Camera only. Assigning selectedAnnotation fires the pin's own
           'select' listener, which posts back as a tap and opens the card
           instantly — over the animation this exists to let people watch. */
        try {
          /* 1. back to the country view, so every trip starts alike */
          map.setRegionAnimated(overview());
          setTimeout(function () {
            try {
              /* 2. glide to the city at that height */
              map.setRegionAnimated(new mapkit.CoordinateRegion(
                target.coordinate, overview().span));
            } catch (e) {}
            setTimeout(function () {
              try {
                /* 3. descend onto it */
                map.setRegionAnimated(new mapkit.CoordinateRegion(
                  target.coordinate,
                  new mapkit.CoordinateSpan(0.63, 0.81)
                ));
              } catch (e) {}
            }, 750);
          }, 350);
        } catch (e) {}
      }

      function reset() {
        if (!map) return;
        // Deselect FIRST — this is what visually lowers the pin the moment
        // the card closes (same order as iOS zoomOut()). In MapKit JS the
        // documented way is assigning null to the selectedAnnotation
        // property (deselectAnnotation/selectedAnnotations are iOS-only).
        try { map.selectedAnnotation = null; } catch (e) {}
        // MapKit JS resets a MarkerAnnotation's colour to its creation-time
        // value (#34C759 green) when the annotation is deselected. Re-apply
        // the correct tier colour to every warm/hot pin so they stay yellow
        // or orange rather than flashing back to green after card close.
        allPinsRef.forEach(function (p) {
          if (p._neatTier > 0) p.color = TIER_COLORS[p._neatTier];
        });
        try { map.setRegionAnimated(overview()); }
        catch (e) { try { map.region = overview(); } catch (e2) {} }
      }

      /* Apply server-supplied heat values to each pin.
         Called from Dart via runJavaScript; queued if NeatMap.start() hasn't
         finished yet (pendingHeat pattern).

         For each city pin (always a native MarkerAnnotation):
           • Change the pin's colour to match the tier.
           • For warm/hot: add a flame-only overlay annotation positioned
             ~42 px above the tip so flames appear above the balloon head.
           • For cold (tier 0): remove the overlay if one was present. */
      function updateHeat(heatMap) {
        if (!map) { pendingHeat = heatMap; return; }
        allPinsRef.forEach(function (p) {
          var name = p._neatName;
          var h = heatMap[name] || 0;
          var newTier = h >= 2.5 ? 2 : h >= 1.75 ? 1 : 0;
          if (newTier === p._neatTier) return;
          p._neatTier = newTier;

          // Change the native marker's balloon colour.
          p.color = TIER_COLORS[newTier];

          // Remove previous flame overlay (if any).
          if (p._neatFlame) {
            map.removeAnnotation(p._neatFlame);
            p._neatFlame = null;
          }

          // Add new flame overlay for warm/hot tiers.
          if (newTier >= 1) {
            var coords = cityCoords[name];
            if (!coords) return;
            var flEl = makeFlameEl(newTier);
            var flAnn = new mapkit.Annotation(
              new mapkit.Coordinate(coords.lat, coords.lng),
              function () { return flEl; },
              {
                calloutEnabled: false,
                // anchorOffset centres the 1×1 px overlay 42 px above the
                // coordinate (pin tip), so flames emerge from the balloon top.
                anchorOffset: new DOMPoint(0, -42)
              }
            );
            map.addAnnotation(flAnn);
            // Mirror the current pin visibility immediately.
            flAnn.visible = (p.visible !== false);
            p._neatFlame = flAnn;
          }
        });
      }

      /* Apply lock state to each city pin.
         Locked cities get a gray marker and an SVG progress-ring overlay.
         Unlocked cities revert to their heat-based colour.

         lockMap: { "Ρόδος": { "locked": true, "progress": 0.24 }, ... }
      */
      function updateLock(newLockData) {
        if (!map) { return; }   // will be called again after start() via _pushLocksToAndroid
        lockData = newLockData || {};

        allPinsRef.forEach(function (p) {
          var name = p._neatName;
          var lock = lockData[name];
          var isLocked = lock && lock.locked;

          if (isLocked) {
            // Override heat colour with gray.
            p.color = '#8E8E93';

            // Remove any flame overlay (locked cities don't show heat).
            if (p._neatFlame) {
              map.removeAnnotation(p._neatFlame);
              p._neatFlame = null;
            }

            // Add or update the progress ring overlay.
            var progress = (lock && lock.progress) || 0;
            var coords = cityCoords[name];
            if (!coords) return;

            // Remove previous ring if any.
            if (lockRings[name]) {
              map.removeAnnotation(lockRings[name]);
              lockRings[name] = null;
            }

            // Build an SVG ring.
            // MapKit JS MarkerAnnotation ≈ 26×36px CSS. Head radius ≈ 9px,
            // centre ≈ 9px from top = 27px above the pin tip.
            var R = 10;            // ring radius px (1px outside head edge)
            var S = 3.5;           // stroke width
            var W = (R + S + 2) * 2;
            var cx = W / 2;
            var circumference = 2 * Math.PI * R;
            var dash = circumference * progress;
            var gap  = circumference * (1 - progress);
            var svgEl = document.createElement('div');
            svgEl.style.cssText = 'position:relative;width:' + W + 'px;height:' + W + 'px;overflow:visible;pointer-events:none;';
            svgEl.innerHTML = '<svg width="' + W + '" height="' + W + '" viewBox="0 0 ' + W + ' ' + W + '">' +
              '<circle cx="' + cx + '" cy="' + cx + '" r="' + R + '" fill="none" stroke="rgba(0,0,0,0.45)" stroke-width="' + S + '"/>' +
              '<circle cx="' + cx + '" cy="' + cx + '" r="' + R + '" fill="none" stroke="#ffffff" stroke-width="' + S + '"' +
              ' stroke-dasharray="' + dash + ' ' + gap + '"' +
              ' stroke-dashoffset="' + (circumference / 4) + '"' +
              ' stroke-linecap="round"/>' +
              '</svg>';

            var ringAnn = new mapkit.Annotation(
              new mapkit.Coordinate(coords.lat, coords.lng),
              function () { return svgEl; },
              {
                calloutEnabled: false,
                // Centre the SVG on the pin balloon head (≈ 27px above pin tip).
                anchorOffset: new DOMPoint(0, -(27 + W / 2))
              }
            );
            map.addAnnotation(ringAnn);
            ringAnn.visible = (p.visible !== false);
            lockRings[name] = ringAnn;

          } else {
            // City unlocked — restore heat-based colour.
            p.color = TIER_COLORS[p._neatTier || 0];

            // Remove ring if present.
            if (lockRings[name]) {
              map.removeAnnotation(lockRings[name]);
              lockRings[name] = null;
            }
          }
        });
      }

      return { start: start, reset: reset, focusCity: focusCity, updateHeat: updateHeat, updateLock: updateLock };
    })();
  </script>
''');

  if (inlineMapkitJs != null) {
    page
      ..write('<script>')
      ..write(inlineMapkitJs)
      ..write('</script>\n<script>NeatMap.start($config);</script>\n');
  } else {
    page.write('''<script>
(function () {
  var s = document.createElement('script');
  s.src = '$_kMapKitCdnUrl';
  s.onload = function () { NeatMap.start($config); };
  s.onerror = function () {
    try { NeatBridge.postMessage(JSON.stringify({ event: 'error', message: 'mapkit cdn unreachable' })); } catch (e) {}
  };
  document.head.appendChild(s);
})();
</script>
''');
  }

  page.write('</body>\n</html>');
  return page.toString();
}

// ─────────────────────────────────────────────────────────────────────────────
// Map layer widget
// ─────────────────────────────────────────────────────────────────────────────

class _MapLayer extends StatelessWidget {
  const _MapLayer({
    super.key,
    this.androidMap,
    required this.homeCity,
    required this.isDark,
    this.isSignUp = false,
  });
  final _AndroidMap? androidMap;
  final String homeCity;
  final bool isDark;
  final bool isSignUp;

  @override
  Widget build(BuildContext context) {
    if (kIsWeb) {
      return ColoredBox(
        color: const Color(0xff050505),
        child: Center(
          child: Text(
            AppLocalizations.of(context).mapMobileOnly,
            style: const TextStyle(color: Color(0xffd0d0d0)),
          ),
        ),
      );
    }

    if (Platform.isIOS) {
      final homeCity = this.homeCity.trim().toLowerCase();
      return UiKitView(
        viewType: 'neat/native_city_map',
        // Without this the map dies mid-pan and stays dead.
        //
        // A UiKitView with no recognizers of its own only *borrows* touches:
        // Flutter withholds them pending the gesture arena, and hands them to
        // the platform view only while nothing in Flutter has claimed them.
        // The moment an ancestor recognizer wins — the route's own
        // back-swipe, a parent page view — the native map is sent
        // touchesCancelled and the pan stops dead, which is why it froze a
        // second or two in rather than immediately. Claiming eagerly means the
        // map owns the gesture from touch-down and cannot have it taken away.
        gestureRecognizers: <Factory<OneSequenceGestureRecognizer>>{
          Factory<OneSequenceGestureRecognizer>(EagerGestureRecognizer.new),
        },
        creationParams: {
          'cities': greeceCities
              .where((c) => c.name.trim().toLowerCase() != homeCity)
              .map((c) => {
                    'name': c.name,
                    'latitude': c.latitude,
                    'longitude': c.longitude,
                    'priority': c.displayPriority,
                  })
              .toList(),
          'isDark': isDark,
          'isSignUp': isSignUp,
        },
        creationParamsCodec: const StandardMessageCodec(),
      );
    }

    // Android.
    //
    // Uses the default Texture Layer embedding on purpose — full hybrid
    // composition (displayWithHybridComposition) merges Flutter's UI and
    // platform threads and slows the whole app down (flutter#167547).
    //
    // The WebView is only attached once the page reports 'ready', so what
    // slides in is an already-rendered map — never a white page or a
    // half-initialized one. Until then (and while a rebuild for a theme
    // change is in flight) a map-colored surface shows instead.
    final map = androidMap;
    final placeholderColor = isDark ? const Color(0xff000000) : const Color(0xfff2f2f7);
    if (map == null) return ColoredBox(color: placeholderColor);
    return ValueListenableBuilder<bool>(
      valueListenable: map.ready,
      builder: (context, ready, child) =>
          ready ? child! : ColoredBox(color: placeholderColor),
      // Claims touches eagerly for the same reason as the iOS map above: an
      // ancestor winning the arena mid-pan would cancel the WebView's gesture
      // and leave the map unresponsive.
      child: WebViewWidget(
        controller: map.controller,
        gestureRecognizers: <Factory<OneSequenceGestureRecognizer>>{
          Factory<OneSequenceGestureRecognizer>(EagerGestureRecognizer.new),
        },
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Locked city card  (sign-up only)
// ─────────────────────────────────────────────────────────────────────────────

class _LockedCityCard extends StatelessWidget {
  const _LockedCityCard({
    required this.city,
    required this.onClose,
    required this.onJoin,
    this.imageUrl,
    this.lockInfo,
    this.username = '',
    this.token = '',
  });

  final GreeceCity city;
  final VoidCallback onClose;
  final VoidCallback onJoin;
  final String? imageUrl;
  final CityLockInfo? lockInfo;
  final String username;
  final String token;

  @override
  Widget build(BuildContext context) {
    final demonym = demonymForCity(city.name);
    final memberCount = lockInfo?.memberCount ?? 0;
    final threshold = lockInfo?.threshold ?? 50;
    final progress = lockInfo?.progress ?? 0.0;

    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 340),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Container(
          decoration: BoxDecoration(
            color: const Color(0xff0d0e12),
            borderRadius: BorderRadius.circular(22),
            boxShadow: const [
              BoxShadow(color: Colors.black54, blurRadius: 32, offset: Offset(0, 16)),
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // ── Image + close button ──────────────────────────────────────
              Padding(
                padding: const EdgeInsets.fromLTRB(22, 22, 22, 0),
                child: Stack(
                  children: [
                    Container(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: Colors.white38, width: 2),
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(14),
                        child: SizedBox(
                          height: 160,
                          width: double.infinity,
                          child: imageUrl != null
                              ? ColorFiltered(
                                  colorFilter: const ColorFilter.matrix([
                                    0.2126, 0.7152, 0.0722, 0, 0,
                                    0.2126, 0.7152, 0.0722, 0, 0,
                                    0.2126, 0.7152, 0.0722, 0, 0,
                                    0,      0,      0,      1, 0,
                                  ]),
                                  child: CachedNetworkImage(
                                    imageUrl: imageUrl!,
                                    cacheManager: imageCacheManager,
                                    fit: BoxFit.cover,
                                    fadeInDuration: Duration.zero,
                                    placeholder: (ctx, _) => const ColoredBox(color: Color(0xff1e1f21)),
                                    errorWidget: (ctx, _, __) => const ColoredBox(color: Color(0xff1e1f21)),
                                  ),
                                )
                              : const ColoredBox(color: Color(0xff1e1f21)),
                        ),
                      ),
                    ),
                    // Lock icon over image
                    Positioned.fill(
                      child: Center(
                        child: Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.55),
                            shape: BoxShape.circle,
                          ),
                          child: const Icon(Icons.lock_rounded, color: Colors.white, size: 28),
                        ),
                      ),
                    ),
                    // X button
                    Positioned(
                      top: 8, right: 8,
                      child: GestureDetector(
                        onTap: onClose,
                        behavior: HitTestBehavior.opaque,
                        child: const Padding(
                          padding: EdgeInsets.all(4),
                          child: Icon(Icons.close_rounded, color: Colors.white, size: 22),
                        ),
                      ),
                    ),
                  ],
                ),
              ),

              // ── Counter + progress ────────────────────────────────────────
              Padding(
                padding: const EdgeInsets.fromLTRB(22, 18, 22, 0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          '$memberCount/$threshold',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 20,
                            fontWeight: FontWeight.w800,
                            letterSpacing: -0.3,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          AppLocalizations.of(context).peopleWord,
                          style: const TextStyle(color: Color(0xff999999), fontSize: 14),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    // Progress bar
                    ClipRRect(
                      borderRadius: BorderRadius.circular(4),
                      child: LinearProgressIndicator(
                        value: progress,
                        minHeight: 6,
                        backgroundColor: const Color(0xff2a2a2e),
                        valueColor: const AlwaysStoppedAnimation<Color>(Color(0xff2F80ED)),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      AppLocalizations.of(context).lockExplainerBody(threshold),
                      style: const TextStyle(
                        color: Color(0xff999999),
                        fontSize: 13,
                        height: 1.45,
                      ),
                    ),
                  ],
                ),
              ),

              // ── Buttons ───────────────────────────────────────────────────
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Primary: join with this city (redirects to Greece feed)
                    SizedBox(
                      height: 48,
                      child: FilledButton(
                        onPressed: onJoin,
                        style: FilledButton.styleFrom(
                          backgroundColor: const Color(0xff2F80ED),
                          foregroundColor: Colors.white,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(30),
                          ),
                        ),
                        child: Text(
                          isEnglishLocale ? 'Join as a local' : 'Συνδέσου ως $demonym',
                          style: const TextStyle(
                            fontWeight: FontWeight.w700,
                            fontSize: 15,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    // Secondary: invite. Forced dark because this card is
                    // dark on any theme, and a light sheet over it would be
                    // the only light thing on the screen.
                    SizedBox(
                      height: 44,
                      child: OutlinedButton(
                        onPressed: () => showInviteSheet(
                          context,
                          city: city.name,
                          username: username,
                          token: token,
                          memberCount: memberCount,
                          threshold: threshold,
                          forceDark: true,
                        ),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: Colors.white70,
                          side: const BorderSide(color: Color(0xff3a3a3e)),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(30),
                          ),
                        ),
                        child: Text(
                          AppLocalizations.of(context).inviteFriendsButton,
                          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// City card
// ─────────────────────────────────────────────────────────────────────────────

class _CityCard extends StatelessWidget {
  const _CityCard({
    required this.city,
    required this.onClose,
    required this.onJoin,
    this.imageUrl,
    this.isSignUp = false,
    this.isEditProfile = false,
  });

  final GreeceCity city;
  final VoidCallback onClose;
  final VoidCallback onJoin;
  final String? imageUrl;
  final bool isSignUp;
  final bool isEditProfile;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 340),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Container(
          decoration: BoxDecoration(
            color: const Color(0xff0d0e12),
            borderRadius: BorderRadius.circular(22),
            boxShadow: const [
              BoxShadow(color: Colors.black54, blurRadius: 32, offset: Offset(0, 16)),
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Image with white border frame — X button inside image at top-right
              Padding(
                padding: const EdgeInsets.fromLTRB(22, 22, 22, 0),
                child: Stack(
                  children: [
                    Container(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: Colors.white, width: 2.5),
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(14),
                        child: SizedBox(
                          height: 190,
                          width: double.infinity,
                          child: imageUrl != null
                              ? CachedNetworkImage(
                                  imageUrl: imageUrl!,
                                  cacheManager: imageCacheManager,
                                  fit: BoxFit.cover,
                                  memCacheWidth: (MediaQuery.sizeOf(context).width *
                                          MediaQuery.devicePixelRatioOf(context))
                                      .round(),
                                  fadeInDuration: Duration.zero,
                                  placeholder: (ctx, _) => _placeholder(),
                                  errorWidget: (ctx, url, err) {
                                    debugPrint('[CityCard] image failed: $err');
                                    return _placeholder();
                                  },
                                )
                              : _placeholder(),
                        ),
                      ),
                    ),
                    // X inside image, top-right corner
                    Positioned(
                      top: 8,
                      right: 8,
                      child: GestureDetector(
                        onTap: onClose,
                        behavior: HitTestBehavior.opaque,
                        child: const Padding(
                          padding: EdgeInsets.all(4),
                          child: Icon(Icons.close_rounded, color: Colors.white, size: 22),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              // Description text — sign-up only
              if (isSignUp)
                Padding(
                  padding: const EdgeInsets.fromLTRB(22, 18, 22, 0),
                  child: Text(
                    AppLocalizations.of(context).citySignupTip,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 14,
                      height: 1.5,
                    ),
                  ),
                ),
              // Button
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 18, 16, 20),
                child: SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: onJoin,
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xff2F80ED),
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(30),
                      ),
                    ),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        isEnglishLocale
                            ? (isEditProfile
                                ? 'Move to ${cityDisplayName(city.name)}'
                                : isSignUp
                                    ? 'Join ${cityDisplayName(city.name)}'
                                    : 'Follow ${cityDisplayName(city.name)}')
                            : (isEditProfile
                                ? 'Μετακόμισε ${cityLocative(city.name)}'
                                : isSignUp
                                    ? 'Συνδέσου ${city.name}'
                                    : 'Παρακολούθησε ${city.name}'),
                        textAlign: TextAlign.center,
                        maxLines: 1,
                        style: const TextStyle(
                          fontWeight: FontWeight.w600,
                          fontSize: 15,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _placeholder() {
    return const ColoredBox(
      color: Color(0xff1e1f21),
      child: NeatLoader(size: 52, color: Colors.white),
    );
  }

}

// Keep this top-level so home_page.dart can still call it if needed.
String cityInitialFor(String value) {
  final t = value.trim();
  return t.isEmpty ? '?' : t[0].toUpperCase();
}
