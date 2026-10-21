import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../core/http_client.dart' as http;
import 'package:giphy_flutter_sdk/giphy_dialog.dart';
import 'package:giphy_flutter_sdk/dto/giphy_content_type.dart';
import 'package:giphy_flutter_sdk/dto/giphy_media.dart';
import 'package:giphy_flutter_sdk/dto/giphy_settings.dart';
import 'package:giphy_flutter_sdk/dto/giphy_theme.dart';
import 'package:image_picker/image_picker.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../l10n/app_localizations.dart';
import '../core/api.dart';
import '../core/comment_photo.dart';
import '../core/link_preview.dart';
import '../core/media_cache.dart';
import '../core/mentions.dart';
import '../core/models.dart';
import '../core/post_card.dart' show decodeAvatarUrl;
import '../core/report_post_sheet.dart';
import '../core/sheet_style.dart';

part 'event_widgets.dart';
part 'demo_events.dart';

const _kMapToken =
    'eyJraWQiOiIySDdDRjVUOVRSIiwidHlwIjoiSldUIiwiYWxnIjoiRVMyNTYifQ'
    '.eyJpc3MiOiJSWjM2UE5XUzgyIiwiaWF0IjoxNzUyMDkwNjM2LCJvcmlnaW4iO'
    'iJuZXRuZXN0Lm5ldCJ9.r9qHYkpSBP65h1O9HkVJcxiYN4rHgtwdHgLyhbS0f'
    'FnbZOlvx5LcYZELtt4Q7MBQEGDFICKLp-9nUpsMlA-ZuQ';
const _kMapKitCdn = 'https://cdn.apple-mapkit.com/mk/5.x.x/mapkit.js';

String? _eventMapkitJs;

// Strips the "lat,lon|" coordinate prefix that gets stored when a Nominatim
// suggestion is selected. Returns the human-readable part for display.
String _locationDisplay(String loc) {
  final pipe = loc.indexOf('|');
  return pipe >= 0 ? loc.substring(pipe + 1) : loc;
}

// --- Android event map: single warm WebView, reused for the app's lifetime ---
//
// On Android the cost that makes the event-location map feel laggy isn't the
// network (mapkit.js is CDN-cached after the first load) — it's that every
// time an event's detail sheet opened, we tore down the WebView and paid the
// ~807 KB mapkit.js parse + mapkit.init() cost all over again. Only one event
// sheet can be open at a time, so instead we keep exactly one WebViewController
// alive for the whole session: it's created (and mapkit.js parsed) once, and
// every subsequent event just runs a small JS call on the already-initialized
// map to move the pin, instead of reloading the page. It's pre-warmed as soon
// as the events tab opens, so the JS parse happens while the user is still
// scrolling the feed, well before they tap into an event.
WebViewController? _androidSharedMapCtrl;
Completer<void>? _androidSharedMapReady;

Future<WebViewController> _ensureAndroidSharedMapController() async {
  if (_androidSharedMapCtrl != null) return _androidSharedMapCtrl!;
  if (_androidSharedMapReady != null) {
    await _androidSharedMapReady!.future;
    return _androidSharedMapCtrl!;
  }
  final ready = Completer<void>();
  _androidSharedMapReady = ready;
  final ctrl = WebViewController()
    ..setJavaScriptMode(JavaScriptMode.unrestricted)
    ..setBackgroundColor(const Color(0xff141414))
    ..setNavigationDelegate(NavigationDelegate(
      onPageFinished: (_) {
        if (!ready.isCompleted) ready.complete();
      },
      onWebResourceError: (e) => debugPrint('[eventmap] ${e.description}'),
    ))
    ..loadHtmlString(_buildSharedAndroidMapHtml(), baseUrl: 'https://netnest.net');
  _androidSharedMapCtrl = ctrl;
  await ready.future;
  return ctrl;
}

// Pushes a location update to the shared map controller. Safe to call before
// mapkit finishes loading — the JS side queues the request and applies it as
// soon as the map is ready.
Future<void> _applyLocationToSharedMap(WebViewController ctrl, String location, bool isLight) async {
  await ctrl.setBackgroundColor(isLight ? const Color(0xfff0f2f5) : const Color(0xff141414));
  await ctrl.runJavaScript('neatSetColorScheme(${!isLight});');
  final (:lat, :lon) = _parseCoords(location);
  if (lat != null && lon != null) {
    await ctrl.runJavaScript('neatSetPin($lat, $lon);');
  } else {
    final escaped = _locationDisplay(location).replaceAll("'", "\\'").replaceAll('\n', ' ');
    await ctrl.runJavaScript("neatSetAddress('$escaped');");
  }
}

String _buildSharedAndroidMapHtml() {
  return '''<!DOCTYPE html>
<html>
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="initial-scale=1.0,width=device-width">
  <style>
    html,body,#map{margin:0;padding:0;width:100%;height:100%;overflow:hidden;}
    * { -webkit-tap-highlight-color: transparent; -webkit-user-select: none; user-select: none; }
  </style>
</head>
<body>
  <div id="map"></div>
  <script>
    var map;
    var pendingLat, pendingLon, pendingAddr;
    function placePin(lat, lon) {
      (map.annotations || []).slice().forEach(function(a){ map.removeAnnotation(a); });
      var coord = new mapkit.Coordinate(lat, lon);
      var pin = new mapkit.MarkerAnnotation(coord, { color: '#ff3040', calloutEnabled: false });
      map.addAnnotation(pin);
      map.setRegionAnimated(new mapkit.CoordinateRegion(coord, new mapkit.CoordinateSpan(0.008, 0.008)), false);
    }
    function neatApply() {
      if (!map) return;
      if (pendingLat != null && pendingLon != null) {
        placePin(pendingLat, pendingLon);
      } else if (pendingAddr) {
        var geocoder = new mapkit.Geocoder({ language: 'en-GB' });
        var addr = pendingAddr;
        geocoder.lookup(addr, function(err, data) {
          if (err || !data.results || !data.results.length || pendingAddr !== addr) return;
          var c = data.results[0].coordinate;
          placePin(c.latitude, c.longitude);
        });
      }
    }
    function neatSetPin(lat, lon) {
      pendingLat = lat; pendingLon = lon; pendingAddr = null;
      neatApply();
    }
    function neatSetAddress(addr) {
      pendingLat = null; pendingLon = null; pendingAddr = addr;
      neatApply();
    }
    function neatSetColorScheme(dark) {
      if (map) map.colorScheme = dark ? mapkit.Map.ColorSchemes.Dark : mapkit.Map.ColorSchemes.Light;
    }
    function initMap() {
      mapkit.init({ authorizationCallback: function(done) { done('$_kMapToken'); } });
      map = new mapkit.Map('map', {
        colorScheme: mapkit.Map.ColorSchemes.Dark,
        showsCompass: mapkit.FeatureVisibility.Hidden,
        showsScale: mapkit.FeatureVisibility.Hidden,
        showsMapTypeControl: false,
        showsZoomControl: false,
        showsUserLocationControl: false,
      });
      map.isScrollEnabled = false;
      map.isZoomEnabled = false;
      map.isRotationEnabled = false;
      map.isPitchEnabled = false;
      try { map.pointOfInterestFilter = mapkit.PointOfInterestFilter.excludingAllCategories; } catch(_) {}
      neatApply();
    }
  </script>
  <script>
    (function(){
      var s = document.createElement('script');
      s.src = '$_kMapKitCdn';
      s.onload = initMap;
      document.head.appendChild(s);
    })();
  </script>
</body>
</html>''';
}

// Parses the "lat,lon|Display Name" format written by _selectSuggestion.
// Returns nulls when the location has no embedded coordinates (e.g. it was
// typed by hand rather than picked from a suggestion).
({double? lat, double? lon}) _parseCoords(String location) {
  final pipe = location.indexOf('|');
  if (pipe <= 0) return (lat: null, lon: null);
  final coords = location.substring(0, pipe).split(',');
  if (coords.length != 2) return (lat: null, lon: null);
  return (lat: double.tryParse(coords[0]), lon: double.tryParse(coords[1]));
}

String _timeAgo(DateTime dt) {
  final d = DateTime.now().difference(dt);
  if (d.inMinutes < 1) return 'τώρα';
  if (d.inMinutes < 60) return '${d.inMinutes}λ πριν';
  if (d.inHours < 24) return '${d.inHours}ω πριν';
  return '${d.inDays}η πριν';
}

// Top-level so it can run on a background isolate via `compute`, keeping the
// decode + map + city-filter + sort off the UI isolate. Accepts either the
// server's `{events: [...]}` wrapper or a bare cached list. Must stay pure with
// no captured state for `compute` to accept it.
List<EventItem> _parseEvents((String, String) args) {
  final (body, city) = args;
  final decoded = jsonDecode(body);
  final rawList = decoded is Map<String, dynamic>
      ? (decoded['events'] as List<dynamic>? ?? const [])
      : decoded as List<dynamic>;
  final lc = city.toLowerCase();
  final events = rawList
      .whereType<Map<String, dynamic>>()
      .map(EventItem.fromJson)
      .where((e) => e.city.toLowerCase() == lc)
      .toList();
  events.sort((a, b) => b.attendees.compareTo(a.attendees));
  return events;
}

class EventsPage extends StatefulWidget {
  const EventsPage({
    super.key,
    required this.token,
    required this.city,
    required this.currentUser,
    required this.onOpenUserProfile,
    this.preferredTab,
    this.attendEnabled = true,
    this.initialEventId,
  });

  final String token;
  final String city;
  final UserProfile currentUser;
  final ValueChanged<String> onOpenUserProfile;
  final int? preferredTab;
  final bool attendEnabled;
  final int? initialEventId;

  @override
  State<EventsPage> createState() => _EventsPageState();
}

class _EventsPageState extends State<EventsPage> {
  int _tab = 0; // 0 = Official, 1 = Community
  bool _loading = true;
  bool _isOffline = false;
  List<EventItem> _events = [];
  final ImagePicker _picker = ImagePicker();
  String _selectedCategory = 'All';
  _When _when = _When.anytime;
  bool _openedInitialEvent = false;

  final ScrollController _outerScroll = ScrollController();

  String get _cacheKey => 'neat_events_cache_${widget.city}';

  @override
  void initState() {
    super.initState();
    if (widget.preferredTab != null) _tab = widget.preferredTab!;
    _loadEventsCache().then((_) => _load());
    // Pay the one-time mapkit.js parse cost now, in the background, while the
    // user is still scrolling the feed — so the first event they open doesn't
    // pay it on the critical path.
    if (!kIsWeb && Platform.isAndroid) unawaited(_ensureAndroidSharedMapController());
  }

  @override
  void dispose() {
    _outerScroll.dispose();
    super.dispose();
  }

  Future<void> _saveEventsCache(String rawBody) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_cacheKey, rawBody);
    } catch (_) {}
  }

  Future<void> _loadEventsCache() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_cacheKey);
      if (raw == null || !mounted) return;
      final events = _withDemo(await compute(_parseEvents, (raw, widget.city)));
      if (!mounted || events.isEmpty) return;
      setState(() { _events = events; _loading = false; });
    } catch (_) {}
  }

  @override
  void didUpdateWidget(EventsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.preferredTab != null &&
        widget.preferredTab != oldWidget.preferredTab) {
      setState(() => _tab = widget.preferredTab!);
    }
  }

  Future<void> _load() async {
    try {
      final res = await http.get(
        eventsEndpoint(city: widget.city),
        headers: authGetHeaders(widget.token),
      );
      if (res.statusCode != 200) {
        if (mounted) setState(() { _loading = false; if (_events.isEmpty) _events = _withDemo([]); });
        return;
      }
      unawaited(_saveEventsCache(res.body));
      final events = _withDemo(await compute(_parseEvents, (res.body, widget.city)));
      if (!mounted) return;
      setState(() { _events = events; _loading = false; _isOffline = false; });
      _openInitialEvent();
    } catch (_) {
      if (mounted) {
        setState(() {
          _loading = false;
          _isOffline = true;
          if (_events.isEmpty) _events = _withDemo([]);
        });
      }
    }
  }

  /// In a demo build (NEAT_DEMO_EVENTS), the invented events in
  /// demo_events.dart are shown alongside whatever the server has.
  List<EventItem> _withDemo(List<EventItem> events) {
    if (!kDemoEvents) return events;
    return [..._demoEventsFor(widget.city), ...events.where((e) => e.id > 0)];
  }

  /// Arriving from a notification about one event opens that event, rather
  /// than leaving the reader to find it in the list.
  void _openInitialEvent() {
    if (_openedInitialEvent || widget.initialEventId == null) return;
    final match = _events.where((e) => e.id == widget.initialEventId);
    if (match.isEmpty) return;
    _openedInitialEvent = true;
    final event = match.first;
    setState(() => _tab = event.eventType == 'community' ? 1 : 0);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _showEventDetail(event);
    });
  }

  Future<void> _createEvent() async {
    final isLight = Theme.of(context).brightness == Brightness.light;
    final result = await showModalBottomSheet<Map<String, dynamic>>(
      context: context,
      isScrollControlled: true,
      backgroundColor: isLight ? Colors.white : const Color(0xff0a0a0a),
      shape: sheetShape(radius: 24, isLight: isLight),
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.9,
      ),
      builder: (_) => _CreateEventSheet(
        picker: _picker,
        canCreateOfficial: widget.currentUser.canCreateOfficialEvents || widget.currentUser.isAdmin,
      ),
    );
    if (result == null) return;
    final res = await http.post(
      eventsEndpoint(),
      headers: authJsonHeaders(widget.token),
      body: jsonEncode({...result, 'city': widget.city}),
    );
    if (res.statusCode >= 200 && res.statusCode < 300) {
      await _load();
      if (mounted) {
        final isOfficial = (result['eventType'] as String?) == 'official';
        setState(() => _tab = isOfficial ? 0 : 1);
      }
    } else if (mounted) {
      final body = res.body.trim();
      final msg = body.length > 120 ? body.substring(0, 120) : body;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(AppLocalizations.of(context).couldNotCreateEvent(res.statusCode, msg)),
          duration: const Duration(seconds: 8),
        ),
      );
    }
  }

  /// Toggles attendance for the event with id [eventId] and returns the
  /// resulting (isAttending, attendees) so a caller holding a stale copy of
  /// the event (the detail sheet, opened once and never rebuilt while the
  /// user taps around inside it) can sync its own display to what actually
  /// happened rather than guessing.
  ///
  /// Always reads and writes `_events` — never the id's original caller-side
  /// [EventItem] — because that is the only copy that gets updated on every
  /// toggle. Deriving "attending or not" from the caller's own object was
  /// the bug: the sheet is built once with the event as it was when opened,
  /// so a second tap in the same sheet session always computed the flip
  /// against that first, frozen snapshot — alternately double-counting and
  /// skipping the real change, which is exactly how the count went negative.
  Future<(bool isAttending, int attendees)> _attend(int eventId) async {
    final current = _events.firstWhere((e) => e.id == eventId);
    final cur = current.isAttending;
    final next = !cur;
    final optimisticCount = next ? current.attendees + 1 : current.attendees - 1;
    setState(() {
      _events = _events.map((e) {
        if (e.id != eventId) return e;
        return EventItem(
          id: e.id, city: e.city, eventType: e.eventType,
          category: e.category, title: e.title, description: e.description,
          location: e.location, imageUrl: e.imageUrl, creator: e.creator,
          organizer: e.organizer, hasTickets: e.hasTickets,
          ticketsUrl: e.ticketsUrl,
          attendees: optimisticCount,
          isAttending: next,
          date: e.date,
        );
      }).toList();
    });
    // Demo events exist only on this phone; attending them stays here too.
    if (eventId < 0) return (next, optimisticCount);
    final res = await http.post(eventAttendEndpoint(eventId), headers: authGetHeaders(widget.token));
    if (res.statusCode < 200 || res.statusCode >= 300) {
      setState(() {
        _events = _events.map((e) {
          if (e.id != eventId) return e;
          return EventItem(
            id: e.id, city: e.city, eventType: e.eventType,
            category: e.category, title: e.title, description: e.description,
            location: e.location, imageUrl: e.imageUrl, creator: e.creator,
            organizer: e.organizer, hasTickets: e.hasTickets,
            ticketsUrl: e.ticketsUrl,
            attendees: current.attendees,
            isAttending: cur,
            date: e.date,
          );
        }).toList();
      });
      return (cur, current.attendees);
    }
    // The server's own count — attendance_rows.count(), never negative or
    // guessable — replaces the optimistic one here so any earlier drift
    // (from before this fix) self-heals the next time someone toggles.
    try {
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      final serverEvent = body['event'] as Map<String, dynamic>?;
      final serverAttendees = serverEvent?['attendees'] as int?;
      if (serverAttendees != null && serverAttendees != optimisticCount) {
        setState(() {
          _events = _events.map((e) {
            if (e.id != eventId) return e;
            return EventItem(
              id: e.id, city: e.city, eventType: e.eventType,
              category: e.category, title: e.title, description: e.description,
              location: e.location, imageUrl: e.imageUrl, creator: e.creator,
              organizer: e.organizer, hasTickets: e.hasTickets,
              ticketsUrl: e.ticketsUrl,
              attendees: serverAttendees,
              isAttending: next,
              date: e.date,
            );
          }).toList();
        });
        return (next, serverAttendees);
      }
    } catch (_) {}
    return (next, optimisticCount);
  }

  Future<void> _deleteEvent(EventItem event) async {
    final res = await http.delete(
      eventDeleteEndpoint(event.id),
      headers: authGetHeaders(widget.token),
    );
    if (res.statusCode == 200) {
      await _load();
    }
  }

  void _reportEvent(EventItem event) {
    showReportEventSheet(context, eventId: event.id, token: widget.token);
  }

  Future<void> _editEvent(EventItem event) async {
    final isLight = Theme.of(context).brightness == Brightness.light;
    final result = await showModalBottomSheet<Map<String, dynamic>>(
      context: context,
      isScrollControlled: true,
      backgroundColor: isLight ? Colors.white : const Color(0xff0a0a0a),
      shape: sheetShape(radius: 24, isLight: isLight),
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.9,
      ),
      builder: (_) => _EditEventSheet(event: event, picker: _picker),
    );
    if (result == null) return;
    final payload = jsonEncode(result);

    final res = await http.post(
      eventUpdateEndpoint(event.id),
      headers: authJsonHeaders(widget.token),
      body: payload,
    );

    if (!mounted) return;

    if (res.statusCode >= 200 && res.statusCode < 300) {
      // Optimistically reflect the edited fields in local state immediately
      final updated = EventItem(
        id: event.id,
        city: widget.city,
        eventType: (result['eventType'] as String?) ?? event.eventType,
        category: (result['category'] as String?) ?? event.category,
        title: (result['title'] as String?) ?? event.title,
        description: (result['description'] as String?) ?? event.description,
        location: (result['location'] as String?) ?? event.location,
        imageUrl: (result['imageUrl'] as String?) ?? event.imageUrl,
        creator: event.creator,
        organizer: event.organizer,
        hasTickets: (result['hasTickets'] as bool?) ?? event.hasTickets,
        ticketsUrl: (result['ticketsUrl'] as String?) ?? event.ticketsUrl,
        attendees: event.attendees,
        isAttending: event.isAttending,
        date: (result['date'] as String?) ?? event.date,
      );
      setState(() {
        _events = _events.map((e) => e.id == event.id ? updated : e).toList();
      });
      unawaited(_load());
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(AppLocalizations.of(context).couldNotSaveEvent(res.statusCode))),
      );
    }
  }

  void _showEventDetail(EventItem event) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    showModalBottomSheet(
      context: context,
      useRootNavigator: true,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: isLight ? Colors.white : const Color(0xff0a0a0a),
      shape: sheetShape(radius: 24, isLight: isLight),
      builder: (_) => _EventDetailSheet(
        event: event,
        token: widget.token,
        currentUsername: widget.currentUser.username,
        currentUserAvatar: widget.currentUser.avatarUrl,
        onAttend: () => _attend(event.id),
        onDelete: () {
          Navigator.of(context).pop();
          _deleteEvent(event);
        },
        onReport: () {
          Navigator.of(context).pop();
          _reportEvent(event);
        },
        onOpenUserProfile: widget.onOpenUserProfile,
        onEdit: () {
          Navigator.of(context).pop();
          _editEvent(event);
        },
        attendEnabled: widget.attendEnabled,
        isAdmin: widget.currentUser.isAdmin,
      ),
    );
  }

  List<EventItem> get _official =>
      _events.where((e) => e.eventType == 'official').toList();
  List<EventItem> get _community =>
      _events.where((e) => e.eventType == 'community').toList();

  /// The current tab's events that pass the category filter, with their
  /// start times, oldest first. Undated events cannot go on a day, so they
  /// are left out here as they always were.
  List<(EventItem, DateTime)> _dated() {
    final source = _tab == 0 ? _official : _community;
    final rows = <(EventItem, DateTime)>[
      for (final e in source)
        if (_tab != 0 || _selectedCategory == 'All' || e.category == _selectedCategory)
          if (_eventStart(e) case final start?) (e, start),
    ];
    rows.sort((a, b) => a.$2.compareTo(b.$2));
    return rows;
  }

  /// Up to six upcoming events worth leading with: the ones with pictures,
  /// busiest first and soonest among equals, at most two of any one kind so
  /// the carousel is not six football matches.
  List<EventItem> _featured(List<(EventItem, DateTime)> upcoming, DateTime today) {
    final horizon = today.add(const Duration(days: 45));
    final pool = [
      for (final r in upcoming)
        if (r.$1.imageUrl.isNotEmpty && r.$2.isBefore(horizon)) r,
    ]..sort((a, b) {
        final busier = b.$1.attendees.compareTo(a.$1.attendees);
        return busier != 0 ? busier : a.$2.compareTo(b.$2);
      });
    final perKind = <String, int>{};
    final picked = <EventItem>[];
    for (final r in pool) {
      final kind = r.$1.category;
      if ((perKind[kind] ?? 0) >= 2) continue;
      perKind[kind] = (perKind[kind] ?? 0) + 1;
      picked.add(r.$1);
      if (picked.length == 6) break;
    }
    return picked;
  }

  @override
  Widget build(BuildContext context) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    final l10n = AppLocalizations.of(context);
    final bg = isLight ? Colors.white : const Color(0xff0a0a0a);
    final muted = isLight ? const Color(0xff6b7280) : const Color(0xff9c9c9c);
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final weekAgo = today.subtract(const Duration(days: 7));

    final dated = _dated();
    final upcoming = [for (final r in dated) if (!_dayOf(r.$2).isBefore(today)) r];
    final shown = [for (final r in upcoming) if (_inWindow(_when, _dayOf(r.$2), today)) r];
    final recent = [
      for (final r in dated.reversed)
        if (_dayOf(r.$2).isBefore(today) && !_dayOf(r.$2).isBefore(weekAgo)) r,
    ];
    final filtering = _when != _When.anytime || (_tab == 0 && _selectedCategory != 'All');
    final featured = filtering ? const <EventItem>[] : _featured(upcoming, today);

    final days = <DateTime, List<EventItem>>{};
    for (final r in shown) {
      days.putIfAbsent(_dayOf(r.$2), () => []).add(r.$1);
    }
    final upcomingInCity = _events.where((e) {
      final start = _eventStart(e);
      return start != null && !_dayOf(start).isBefore(today);
    }).length;

    // Only the kinds this city actually has coming up, in the usual order.
    final kinds = {
      for (final e in _official)
        if (_eventStart(e) case final start? when !_dayOf(start).isBefore(today)) e.category,
    };
    final categories = [
      for (final c in _kEventCategories)
        if (c == 'All' || kinds.contains(c)) c,
    ];

    Widget sectionTitle(String text) => Padding(
          padding: const EdgeInsets.fromLTRB(16, 24, 16, 12),
          child: Text(
            text,
            style: TextStyle(
              color: isLight ? Colors.black : Colors.white,
              fontSize: 20,
              fontWeight: FontWeight.w800,
              letterSpacing: -0.3,
            ),
          ),
        );

    final slivers = <Widget>[
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
          child: Row(
            children: [
              Icon(Icons.location_on_rounded, size: 16, color: muted),
              const SizedBox(width: 4),
              Flexible(
                child: Text(
                  '${widget.city} · ${l10n.eventsUpcomingCount(upcomingInCity)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: muted, fontSize: 14, fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
        ),
      ),
      SliverToBoxAdapter(
        child: _SegmentedTabs(
          labels: [l10n.eventsOfficial, l10n.eventsCommunity],
          selected: _tab,
          onSelect: (i) => setState(() {
            _tab = i;
            _selectedCategory = 'All';
          }),
        ),
      ),
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.only(top: 14),
          child: _ChipRow(children: [
            for (final w in _When.values)
              _FilterChip(
                label: _whenLabel(context, w),
                selected: _when == w,
                onTap: () => setState(() => _when = w),
              ),
          ]),
        ),
      ),
      if (_tab == 0 && categories.length > 2)
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.only(top: 8),
            child: _ChipRow(children: [
              for (final c in categories)
                _FilterChip(
                  label: c == 'All'
                      ? l10n.catAll
                      : _badgeLabel(_styleForCategory(c), _categoryLabel(c, l10n)),
                  selected: _selectedCategory == c,
                  accent: c == 'All' ? null : _styleForCategory(c).color,
                  onTap: () => setState(() => _selectedCategory = c),
                ),
            ]),
          ),
        ),
      if (featured.length >= 2) ...[
        SliverToBoxAdapter(child: sectionTitle('🔥 ${l10n.eventsFeatured}')),
        SliverToBoxAdapter(
          child: _FeaturedCarousel(events: featured, onOpen: _showEventDetail),
        ),
      ],
      if (shown.isEmpty)
        SliverToBoxAdapter(
          child: _EventsEmpty(
            title: filtering ? l10n.noEventsMatchFilters : l10n.eventsEmptyTitle,
            body: filtering ? '' : l10n.eventsEmptyBody,
            onCreate: !filtering && widget.attendEnabled ? _createEvent : null,
          ),
        )
      else
        SliverList.list(children: [
          const SizedBox(height: 4),
          for (final entry in days.entries) ...[
            _DayHeading(
              text: _dayHeading(context, entry.key, today),
              isToday: entry.key == today,
              count: entry.value.length,
            ),
            for (final e in entry.value)
              _EventRow(key: ValueKey(e.id), event: e, onTap: () => _showEventDetail(e)),
          ],
        ]),
      if (recent.isNotEmpty && _when == _When.anytime)
        SliverList.list(children: [
          sectionTitle(l10n.eventsRecent),
          for (final r in recent)
            _EventRow(key: ValueKey(r.$1.id), event: r.$1, dimmed: true,
                onTap: () => _showEventDetail(r.$1)),
        ]),
      const SliverToBoxAdapter(child: SizedBox(height: 32)),
    ];

    return Scaffold(
      backgroundColor: bg,
      appBar: AppBar(
        backgroundColor: bg,
        surfaceTintColor: Colors.transparent,
        centerTitle: false,
        titleSpacing: 16,
        title: Text(
          l10n.eventsTitle,
          style: TextStyle(
            color: isLight ? Colors.black : Colors.white,
            fontSize: 26,
            fontWeight: FontWeight.w800,
            letterSpacing: -0.5,
          ),
        ),
        actions: [
          if (widget.attendEnabled)
            Padding(
              padding: const EdgeInsets.only(right: 12),
              child: GestureDetector(
                onTap: _createEvent,
                child: Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    color: isLight ? Colors.black : Colors.white,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(Icons.add_rounded, size: 22,
                      color: isLight ? Colors.white : Colors.black),
                ),
              ),
            ),
        ],
      ),
      body: Column(
        children: [
          if (_isOffline) _EventsOfflineBanner(isLight: isLight),
          Expanded(
            child: _loading
                ? const _EventsSkeleton()
                : RefreshIndicator(
                    onRefresh: _load,
                    child: CustomScrollView(
                      controller: _outerScroll,
                      physics: const AlwaysScrollableScrollPhysics(),
                      slivers: slivers,
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}

class _EventsOfflineBanner extends StatelessWidget {
  const _EventsOfflineBanner({required this.isLight});
  final bool isLight;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      color: isLight ? const Color(0xfff5f5f5) : const Color(0xff141414),
      child: Row(
        children: [
          Icon(Icons.wifi_off_rounded, size: 13,
              color: isLight ? const Color(0xff888888) : const Color(0xff666666)),
          const SizedBox(width: 6),
          Text(
            AppLocalizations.of(context).noInternet,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w500,
              color: isLight ? const Color(0xff888888) : const Color(0xff666666),
            ),
          ),
        ],
      ),
    );
  }
}

Future<void> _openUrl(String raw) async {
  var url = raw.trim();
  if (!url.startsWith('http://') && !url.startsWith('https://')) {
    url = 'https://$url';
  }
  final uri = Uri.tryParse(url);
  if (uri == null) return;
  if (await canLaunchUrl(uri)) {
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }
}

// Reuses event_widgets.dart's own month/weekday tables and _isEnglish(context)
// (same library via `part of`) rather than a second, Greek-only copy — this
// function used to ignore the app's language entirely and always rendered
// Greek month/weekday names, even with English selected.
String _formatEventDate(BuildContext context, String date) {
  final d = DateTime.tryParse(date);
  if (d == null) return date;
  final en = _isEnglish(context);
  final months = en ? _kEnMonthsLong : _kElMonthsBadge;
  final weekdays = en ? _kEnWeekdaysShort : _kElWeekdaysShort;
  final monthLabel = en ? months[d.month - 1].substring(0, 3) : months[d.month - 1];
  final datePart = '${weekdays[d.weekday - 1]}, ${d.day} $monthLabel ${d.year}';
  if (d.hour != 0 || d.minute != 0) {
    final h = d.hour.toString().padLeft(2, '0');
    final m = d.minute.toString().padLeft(2, '0');
    return en ? '$datePart at $h:$m' : '$datePart στις $h:$m';
  }
  return datePart;
}

String _dateTimeIso(DateTime date, TimeOfDay? time) {
  final t = time ?? const TimeOfDay(hour: 0, minute: 0);
  return DateTime(date.year, date.month, date.day, t.hour, t.minute).toIso8601String();
}

String _formatTime(TimeOfDay t) {
  final h = t.hour.toString().padLeft(2, '0');
  final m = t.minute.toString().padLeft(2, '0');
  return '$h:$m';
}

const _kEventCategories = [
  'All',
  'Music Concert',
  'Live Concert',
  'Sports',
  'Art & Culture',
  'Food & Drinks',
  'Tech',
  'Comedy',
  'Networking',
];

// The category values above are the server contract (stored + filtered on),
// so they stay in English; this maps them to a localized display label.
String _categoryLabel(String value, AppLocalizations l10n) => switch (value) {
      'All' => l10n.catAll,
      'Music Concert' => l10n.catMusicConcert,
      'Live Concert' => l10n.catLiveConcert,
      'Sports' => l10n.catSports,
      'Art & Culture' => l10n.catArtCulture,
      'Food & Drinks' => l10n.catFoodDrinks,
      'Tech' => l10n.catTech,
      'Comedy' => l10n.catComedy,
      'Networking' => l10n.catNetworking,
      _ => value,
    };

class EventItem {
  const EventItem({
    required this.id,
    required this.city,
    required this.eventType,
    required this.category,
    required this.title,
    required this.description,
    required this.location,
    required this.imageUrl,
    required this.creator,
    required this.organizer,
    required this.hasTickets,
    required this.ticketsUrl,
    required this.attendees,
    required this.isAttending,
    required this.date,
  });

  final int id;
  final String city;
  final String eventType;
  final String category;
  final String title;
  final String description;
  final String location;
  final String imageUrl;
  final String creator;
  final String organizer;
  final bool hasTickets;
  final String ticketsUrl;
  final int attendees;
  final bool isAttending;
  final String date;

  factory EventItem.fromJson(Map<String, dynamic> json) {
    int p(Object? v) => int.tryParse(v?.toString() ?? '') ?? 0;
    String? s(List<String> keys) {
      for (final k in keys) {
        final v = json[k];
        if (v != null) return v.toString();
      }
      return null;
    }
    bool b(List<String> keys) => keys.any((k) => json[k] == true);
    return EventItem(
      id: p(json['id']),
      city: json['city']?.toString() ?? '',
      eventType: s(['eventType', 'event_type']) ?? 'community',
      category: s(['category', 'eventCategory', 'event_category']) ?? '',
      title: json['title']?.toString() ?? '',
      description: json['description']?.toString() ?? '',
      location: json['location']?.toString() ?? '',
      imageUrl: s(['imageUrl', 'image_url']) ?? '',
      creator: json['creator']?.toString() ?? '',
      organizer: json['organizer']?.toString() ?? '',
      hasTickets: b(['hasTickets', 'has_tickets']),
      ticketsUrl: s(['ticketsUrl', 'tickets_url']) ?? '',
      attendees: p(json['attendees'] ?? json['attendee_count']),
      isAttending: b(['isAttending', 'is_attending']),
      date: s(['date', 'eventDate', 'event_date', 'scheduledAt', 'scheduled_at']) ?? '',
    );
  }
}

class _PlaceSuggestion {
  const _PlaceSuggestion({
    required this.label,
    required this.sublabel,
    required this.stored,
    required this.lat,
    required this.lon,
  });
  final String label;
  final String sublabel;
  final String stored;
  final double lat;
  final double lon;
}

class _CreateEventSheet extends StatefulWidget {
  const _CreateEventSheet({required this.picker, required this.canCreateOfficial});

  final ImagePicker picker;
  final bool canCreateOfficial;

  @override
  State<_CreateEventSheet> createState() => _CreateEventSheetState();
}

class _CreateEventSheetState extends State<_CreateEventSheet> {
  final _title = TextEditingController();
  final _desc = TextEditingController();
  final _location = TextEditingController();
  final _ticketsUrl = TextEditingController();
  final _locationFocus = FocusNode();
  bool _official = false;
  bool _tickets = false;
  String _category = _kEventCategories[1];
  String _imageUrl = '';
  bool _showPhotoError = false;
  bool _showTicketsUrlError = false;
  bool _showLocationError = false;
  bool _showTitleError = false;
  bool _showDescError = false;
  DateTime? _date;
  TimeOfDay? _time;
  bool _showDateError = false;
  bool _showTimeError = false;

  List<_PlaceSuggestion> _suggestions = [];
  bool _loadingSuggestions = false;
  Timer? _debounce;
  double? _selectedLat;
  double? _selectedLon;

  @override
  void initState() {
    super.initState();
    _locationFocus.addListener(() {
      if (!_locationFocus.hasFocus && mounted) {
        setState(() { _suggestions = []; _loadingSuggestions = false; });
      }
    });
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _title.dispose();
    _desc.dispose();
    _location.dispose();
    _ticketsUrl.dispose();
    _locationFocus.dispose();
    super.dispose();
  }

  void _onLocationChanged(String value) {
    _selectedLat = null;
    _selectedLon = null;
    _debounce?.cancel();
    final q = value.trim();
    if (q.length < 3) {
      setState(() { _suggestions = []; _loadingSuggestions = false; });
      return;
    }
    setState(() => _loadingSuggestions = true);
    _debounce = Timer(const Duration(milliseconds: 450), () => _fetchSuggestions(q));
  }

  Future<void> _fetchSuggestions(String query) async {
    try {
      final uri = Uri.https('nominatim.openstreetmap.org', '/search', {
        'q': query,
        'format': 'json',
        'limit': '5',
        'addressdetails': '1',
        'countrycodes': 'gr',
      });
      final res = await http.get(uri, headers: {'User-Agent': 'NeatApp/1.0'});
      if (!mounted) return;
      if (res.statusCode == 200) {
        final raw = jsonDecode(res.body) as List<dynamic>;
        final items = raw.whereType<Map<String, dynamic>>().map((j) {
          final name = j['name']?.toString() ?? '';
          final display = j['display_name']?.toString() ?? '';
          final label = name.isNotEmpty ? name : display.split(',').first.trim();
          final parts = display.split(',').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
          final stored = parts.take(3).join(', ');
          final lat = double.tryParse(j['lat']?.toString() ?? '') ?? 0;
          final lon = double.tryParse(j['lon']?.toString() ?? '') ?? 0;
          return _PlaceSuggestion(
            label: label, sublabel: display,
            stored: stored.isNotEmpty ? stored : label,
            lat: lat, lon: lon,
          );
        }).toList();
        if (mounted) setState(() { _suggestions = items; _loadingSuggestions = false; });
      } else {
        if (mounted) setState(() { _suggestions = []; _loadingSuggestions = false; });
      }
    } catch (_) {
      if (mounted) setState(() { _suggestions = []; _loadingSuggestions = false; });
    }
  }

  void _selectSuggestion(_PlaceSuggestion s) {
    _location.text = s.stored;
    _location.selection = TextSelection.collapsed(offset: s.stored.length);
    _selectedLat = s.lat;
    _selectedLon = s.lon;
    _locationFocus.unfocus();
    setState(() { _suggestions = []; _loadingSuggestions = false; });
  }

  Future<void> _pickImage() async {
    final picked = await widget.picker.pickImage(
      source: ImageSource.gallery,
      imageQuality: 88,
      maxWidth: 1600,
    );
    if (picked == null) return;
    final bytes = await picked.readAsBytes();
    final mime = picked.name.toLowerCase().endsWith('.png') ? 'png' : 'jpeg';
    setState(() {
      _imageUrl = 'data:image/$mime;base64,${base64Encode(bytes)}';
      _showPhotoError = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    return SafeArea(
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          16,
          0,
          16,
          MediaQuery.viewInsetsOf(context).bottom + 16,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: Text(AppLocalizations.of(context).cancel),
                ),
                const Spacer(),
                Text(
                  'Create event',
                  style: TextStyle(
                    color: isLight ? Colors.black : Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const Spacer(),
                TextButton(
                  onPressed: () {
                    if (_title.text.trim().isEmpty) {
                      setState(() => _showTitleError = true);
                      return;
                    }
                    if (_desc.text.trim().isEmpty) {
                      setState(() => _showDescError = true);
                      return;
                    }
                    if (_date == null) {
                      setState(() => _showDateError = true);
                      return;
                    }
                    if (_time == null) {
                      setState(() => _showTimeError = true);
                      return;
                    }
                    if (_official && _imageUrl.isEmpty) {
                      setState(() => _showPhotoError = true);
                      return;
                    }
                    if (_official && _location.text.trim().isEmpty) {
                      setState(() => _showLocationError = true);
                      return;
                    }
                    if (_official && _tickets && _ticketsUrl.text.trim().isEmpty) {
                      setState(() => _showTicketsUrlError = true);
                      return;
                    }
                    Navigator.of(context).pop({
                      'title': _title.text.trim(),
                      'description': _desc.text.trim(),
                      'eventType': _official ? 'official' : 'community',
                      'hasTickets': _tickets,
                      'date': _dateTimeIso(_date!, _time),
                      if (_official) 'category': _category,
                      if (_location.text.trim().isNotEmpty)
                        'location': (_selectedLat != null && _selectedLon != null)
                            ? '$_selectedLat,$_selectedLon|${_location.text.trim()}'
                            : _location.text.trim(),
                      if (_official && _tickets) 'ticketsUrl': _ticketsUrl.text.trim(),
                      if (_imageUrl.isNotEmpty) 'imageUrl': _imageUrl,
                    });
                  },
                  child: Text(AppLocalizations.of(context).publish),
                ),
              ],
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _title,
              style: TextStyle(color: isLight ? Colors.black : Colors.white),
              decoration: _dec(AppLocalizations.of(context).fieldTitle, isLight, error: _showTitleError),
              onChanged: (_) { if (_showTitleError) setState(() => _showTitleError = false); },
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _desc,
              style: TextStyle(color: isLight ? Colors.black : Colors.white),
              maxLines: 4,
              maxLength: 500,
              decoration: _dec(AppLocalizations.of(context).fieldDescription, isLight, error: _showDescError),
              onChanged: (_) { if (_showDescError) setState(() => _showDescError = false); },
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: _CompactToggle(
                    label: AppLocalizations.of(context).officialEvent,
                    value: _official,
                    enabled: widget.canCreateOfficial,
                    onChanged: (v) => setState(() {
                      _official = v;
                      if (!v) _tickets = false;
                    }),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: _CompactToggle(
                    label: AppLocalizations.of(context).hasTicketsLabel,
                    value: _tickets,
                    enabled: _official,
                    onChanged: (v) => setState(() => _tickets = v),
                  ),
                ),
              ],
            ),
            if (_official) ...[
              const SizedBox(height: 10),
              Text(
                'Category',
                style: TextStyle(
                  color: isLight ? const Color(0xff616161) : const Color(0xff8f8f8f),
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 8),
              SizedBox(
                height: 38,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  padding: EdgeInsets.zero,
                  itemCount: _kEventCategories.length - 1,
                  separatorBuilder: (_, _) => const SizedBox(width: 8),
                  itemBuilder: (context, index) {
                    final cat = _kEventCategories[index + 1];
                    final sel = cat == _category;
                    return GestureDetector(
                      onTap: () => setState(() => _category = cat),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 160),
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                        decoration: BoxDecoration(
                          color: sel
                              ? (isLight ? Colors.black : Colors.white)
                              : (isLight ? Colors.white : const Color(0xff141414)),
                          borderRadius: BorderRadius.circular(20),
                          border: Border.all(
                            color: sel
                                ? Colors.transparent
                                : (isLight ? const Color(0xffd9dee6) : const Color(0xff2a2a2a)),
                          ),
                        ),
                        child: Text(
                          _categoryLabel(cat, AppLocalizations.of(context)),
                          style: TextStyle(
                            color: sel
                                ? (isLight ? Colors.white : Colors.black)
                                : (isLight ? Colors.black : Colors.white),
                            fontWeight: sel ? FontWeight.w700 : FontWeight.w500,
                            fontSize: 13,
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
            const SizedBox(height: 10),
            TextField(
              controller: _location,
              focusNode: _locationFocus,
              onChanged: (v) {
                if (_showLocationError && v.trim().isNotEmpty) setState(() => _showLocationError = false);
                _onLocationChanged(v);
              },
              style: TextStyle(color: isLight ? Colors.black : Colors.white),
              decoration: _dec(
                _official ? AppLocalizations.of(context).venueRequired : AppLocalizations.of(context).venueOptional,
                isLight,
                error: _showLocationError,
              ),
            ),
            if (_loadingSuggestions) ...[
                const SizedBox(height: 6),
                const Center(
                  child: SizedBox(
                    width: 18, height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                ),
              ] else if (_suggestions.isNotEmpty) ...[
                const SizedBox(height: 6),
                Container(
                  decoration: BoxDecoration(
                    color: isLight ? Colors.white : const Color(0xff141414),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                      color: isLight ? const Color(0xffd9dee6) : const Color(0xff2a2a2a),
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.08),
                        blurRadius: 12,
                        offset: const Offset(0, 4),
                      ),
                    ],
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: Column(
                    children: [
                      for (int i = 0; i < _suggestions.length; i++) ...[
                        if (i > 0)
                          Divider(
                            height: 1,
                            color: isLight ? const Color(0xffe8e8e8) : const Color(0xff2a2a2a),
                          ),
                        InkWell(
                          onTap: () => _selectSuggestion(_suggestions[i]),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                            child: Row(
                              children: [
                                const Icon(Icons.location_on_outlined, size: 15, color: Color(0xff8f8f8f)),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        _suggestions[i].label,
                                        style: TextStyle(
                                          color: isLight ? Colors.black : Colors.white,
                                          fontWeight: FontWeight.w600,
                                          fontSize: 14,
                                        ),
                                      ),
                                      if (_suggestions[i].sublabel != _suggestions[i].label)
                                        Text(
                                          _suggestions[i].sublabel,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            color: Color(0xff8f8f8f),
                                            fontSize: 12,
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            if (_official && _tickets) ...[
              const SizedBox(height: 10),
              TextField(
                controller: _ticketsUrl,
                style: TextStyle(color: isLight ? Colors.black : Colors.white),
                keyboardType: TextInputType.url,
                onChanged: (_) { if (_showTicketsUrlError) setState(() => _showTicketsUrlError = false); },
                decoration: _dec(AppLocalizations.of(context).ticketsUrlRequired, isLight, error: _showTicketsUrlError),
              ),
            ],
            const SizedBox(height: 12),
            GestureDetector(
              onTap: () async {
                final picked = await showDatePicker(
                  context: context,
                  initialDate: _date ?? DateTime.now(),
                  firstDate: DateTime.now(),
                  lastDate: DateTime.now().add(const Duration(days: 365 * 3)),
                );
                if (picked != null) setState(() { _date = picked; _showDateError = false; });
              },
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                decoration: BoxDecoration(
                  color: isLight ? Colors.white : const Color(0xff141414),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: _showDateError
                        ? const Color(0xfff66c6c)
                        : (isLight ? const Color(0xffd9dee6) : const Color(0xff2a2a2a)),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(Icons.calendar_today_outlined, size: 16,
                        color: isLight ? Colors.black : Colors.white),
                    const SizedBox(width: 10),
                    Text(
                      _date == null
                          ? AppLocalizations.of(context).chooseDate
                          : _formatEventDate(context, _date!.toIso8601String().substring(0, 10)),
                      style: TextStyle(
                        color: _date == null
                            ? (isLight ? const Color(0xff616161) : const Color(0xff8f8f8f))
                            : (isLight ? Colors.black : Colors.white),
                      ),
                    ),
                    if (_showDateError) ...[
                      const Spacer(),
                      Text(AppLocalizations.of(context).requiredLabel,
                          style: TextStyle(color: Color(0xfff66c6c), fontSize: 12, fontWeight: FontWeight.w600)),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 10),
            GestureDetector(
              onTap: () async {
                final picked = await showTimePicker(
                  context: context,
                  initialTime: _time ?? TimeOfDay.now(),
                );
                if (picked != null) setState(() { _time = picked; _showTimeError = false; });
              },
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                decoration: BoxDecoration(
                  color: isLight ? Colors.white : const Color(0xff141414),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: _showTimeError
                        ? const Color(0xfff66c6c)
                        : (isLight ? const Color(0xffd9dee6) : const Color(0xff2a2a2a)),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(Icons.access_time_rounded, size: 16,
                        color: isLight ? Colors.black : Colors.white),
                    const SizedBox(width: 10),
                    Text(
                      _time == null ? AppLocalizations.of(context).chooseTime : _formatTime(_time!),
                      style: TextStyle(
                        color: _time == null
                            ? (isLight ? const Color(0xff616161) : const Color(0xff8f8f8f))
                            : (isLight ? Colors.black : Colors.white),
                      ),
                    ),
                    if (_showTimeError) ...[
                      const Spacer(),
                      Text(AppLocalizations.of(context).requiredLabel,
                          style: TextStyle(color: Color(0xfff66c6c), fontSize: 12, fontWeight: FontWeight.w600)),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 10),
            if (_imageUrl.isNotEmpty)
              Stack(
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(18),
                    child: AspectRatio(
                      aspectRatio: 1.25,
                      child: _EventMedia(url: _imageUrl),
                    ),
                  ),
                  Positioned(
                    top: 8,
                    right: 8,
                    child: GestureDetector(
                      onTap: () => setState(() => _imageUrl = ''),
                      child: Container(
                        padding: const EdgeInsets.all(4),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.55),
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(Icons.close_rounded, color: Colors.white, size: 18),
                      ),
                    ),
                  ),
                ],
              ),
            const SizedBox(height: 10),
            if (_showPhotoError)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Row(
                  children: [
                    const Icon(Icons.error_outline_rounded, size: 15, color: Color(0xfff66c6c)),
                    const SizedBox(width: 6),
                    Text(
                      AppLocalizations.of(context).photoRequiredOfficial,
                      style: const TextStyle(color: Color(0xfff66c6c), fontSize: 12.5, fontWeight: FontWeight.w600),
                    ),
                  ],
                ),
              ),
            Row(
              children: [
                _ComposerAction(
                  icon: Icons.image_outlined,
                  onTap: _pickImage,
                ),
                const Spacer(),
                Text(
                  AppLocalizations.of(context).photosMakeReal,
                  style: TextStyle(color: isLight ? const Color(0xff616161) : const Color(0xff8f8f8f), fontSize: 12),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  InputDecoration _dec(String hint, bool isLight, {bool error = false}) => InputDecoration(
        hintText: hint,
        hintStyle: TextStyle(color: isLight ? const Color(0xff616161) : const Color(0xff8f8f8f)),
        filled: true,
        fillColor: isLight ? Colors.white : const Color(0xff141414),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(16),
          borderSide: BorderSide(
            color: error ? const Color(0xfff66c6c) : (isLight ? const Color(0xffd9dee6) : Colors.transparent),
          ),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(16),
          borderSide: BorderSide(
            color: error ? const Color(0xfff66c6c) : (isLight ? const Color(0xffd9dee6) : Colors.transparent),
          ),
        ),
      );
}

class _EditEventSheet extends StatefulWidget {
  const _EditEventSheet({required this.event, required this.picker});

  final EventItem event;
  final ImagePicker picker;

  @override
  State<_EditEventSheet> createState() => _EditEventSheetState();
}

class _EditEventSheetState extends State<_EditEventSheet> {
  late final TextEditingController _title;
  late final TextEditingController _desc;
  late final TextEditingController _location;
  late final TextEditingController _ticketsUrl;
  late bool _official;
  late bool _tickets;
  late String _category;
  late String _imageUrl;
  bool _imageChanged = false;
  DateTime? _date;
  TimeOfDay? _time;

  @override
  void initState() {
    super.initState();
    final e = widget.event;
    _title = TextEditingController(text: e.title);
    _desc = TextEditingController(text: e.description);
    _location = TextEditingController(text: _locationDisplay(e.location));
    _ticketsUrl = TextEditingController(text: e.ticketsUrl);
    _official = e.eventType == 'official';
    _tickets = e.hasTickets;
    _category = (_kEventCategories.contains(e.category) && e.category.isNotEmpty)
        ? e.category
        : _kEventCategories[1];
    _imageUrl = e.imageUrl;
    if (e.date.isNotEmpty) {
      final d = DateTime.tryParse(e.date);
      if (d != null) {
        _date = DateTime(d.year, d.month, d.day);
        if (d.hour != 0 || d.minute != 0) {
          _time = TimeOfDay(hour: d.hour, minute: d.minute);
        }
      }
    }
  }

  @override
  void dispose() {
    _title.dispose();
    _desc.dispose();
    _location.dispose();
    _ticketsUrl.dispose();
    super.dispose();
  }

  Future<void> _pickImage() async {
    final picked = await widget.picker.pickImage(
      source: ImageSource.gallery,
      imageQuality: 88,
      maxWidth: 1600,
    );
    if (picked == null) return;
    final bytes = await picked.readAsBytes();
    final mime = picked.name.toLowerCase().endsWith('.png') ? 'png' : 'jpeg';
    setState(() {
      _imageUrl = 'data:image/$mime;base64,${base64Encode(bytes)}';
      _imageChanged = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    return SafeArea(
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          16, 0, 16,
          MediaQuery.viewInsetsOf(context).bottom + 16,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: Text(AppLocalizations.of(context).cancel),
                ),
                const Spacer(),
                Text(
                  'Edit event',
                  style: TextStyle(
                    color: isLight ? Colors.black : Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const Spacer(),
                TextButton(
                  onPressed: () {
                    if (_desc.text.trim().isEmpty) return;
                    if (_date == null) return;
                    Navigator.of(context).pop({
                      'description': _desc.text.trim(),
                      'date': _dateTimeIso(_date!, _time),
                      if (_imageChanged) 'imageUrl': _imageUrl,
                    });
                  },
                  child: Text(AppLocalizations.of(context).save),
                ),
              ],
            ),
            const SizedBox(height: 12),
            // Title — read-only
            TextField(
              controller: _title,
              enabled: false,
              style: TextStyle(color: isLight ? Colors.black : Colors.white),
              decoration: _dec(AppLocalizations.of(context).fieldTitle, isLight),
            ),
            const SizedBox(height: 10),
            // Description — editable
            TextField(
              controller: _desc,
              style: TextStyle(color: isLight ? Colors.black : Colors.white),
              maxLines: 4,
              maxLength: 500,
              decoration: _dec(AppLocalizations.of(context).fieldDescription, isLight),
            ),
            const SizedBox(height: 10),
            // Toggles — read-only
            Opacity(
              opacity: 0.45,
              child: IgnorePointer(
                child: Row(
                  children: [
                    Expanded(
                      child: _CompactToggle(
                        label: AppLocalizations.of(context).officialEvent,
                        value: _official,
                        onChanged: (_) {},
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: _CompactToggle(
                        label: AppLocalizations.of(context).hasTicketsLabel,
                        value: _tickets,
                        onChanged: (_) {},
                      ),
                    ),
                  ],
                ),
              ),
            ),
            if (_official) ...[
              const SizedBox(height: 10),
              // Category — read-only
              Opacity(
                opacity: 0.45,
                child: IgnorePointer(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Category',
                        style: TextStyle(
                          color: isLight ? const Color(0xff616161) : const Color(0xff8f8f8f),
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 8),
                      SizedBox(
                        height: 38,
                        child: ListView.separated(
                          scrollDirection: Axis.horizontal,
                          padding: EdgeInsets.zero,
                          itemCount: _kEventCategories.length - 1,
                          separatorBuilder: (_, _) => const SizedBox(width: 8),
                          itemBuilder: (context, index) {
                            final cat = _kEventCategories[index + 1];
                            final sel = cat == _category;
                            return AnimatedContainer(
                              duration: const Duration(milliseconds: 160),
                              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                              decoration: BoxDecoration(
                                color: sel
                                    ? (isLight ? Colors.black : Colors.white)
                                    : (isLight ? Colors.white : const Color(0xff141414)),
                                borderRadius: BorderRadius.circular(20),
                                border: Border.all(
                                  color: sel
                                      ? Colors.transparent
                                      : (isLight ? const Color(0xffd9dee6) : const Color(0xff2a2a2a)),
                                ),
                              ),
                              child: Text(
                                _categoryLabel(cat, AppLocalizations.of(context)),
                                style: TextStyle(
                                  color: sel
                                      ? (isLight ? Colors.white : Colors.black)
                                      : (isLight ? Colors.black : Colors.white),
                                  fontWeight: sel ? FontWeight.w700 : FontWeight.w500,
                                  fontSize: 13,
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (_tickets) ...[
                const SizedBox(height: 10),
                // Tickets URL — read-only
                TextField(
                  controller: _ticketsUrl,
                  enabled: false,
                  style: TextStyle(color: isLight ? Colors.black : Colors.white),
                  keyboardType: TextInputType.url,
                  decoration: _dec(AppLocalizations.of(context).ticketsUrl, isLight),
                ),
              ],
            ],
            if (_location.text.trim().isNotEmpty) ...[
              const SizedBox(height: 10),
              // Location — read-only
              TextField(
                controller: _location,
                enabled: false,
                style: TextStyle(color: isLight ? Colors.black : Colors.white),
                decoration: _dec(AppLocalizations.of(context).venueAddress, isLight),
              ),
            ],
            const SizedBox(height: 12),
            GestureDetector(
              onTap: () async {
                final picked = await showDatePicker(
                  context: context,
                  initialDate: _date ?? DateTime.now(),
                  firstDate: DateTime.now().subtract(const Duration(days: 365)),
                  lastDate: DateTime.now().add(const Duration(days: 365 * 3)),
                );
                if (picked != null) setState(() => _date = picked);
              },
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                decoration: BoxDecoration(
                  color: isLight ? Colors.white : const Color(0xff141414),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: isLight ? const Color(0xffd9dee6) : const Color(0xff2a2a2a),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(Icons.calendar_today_outlined, size: 16,
                        color: isLight ? Colors.black : Colors.white),
                    const SizedBox(width: 10),
                    Text(
                      _date == null
                          ? AppLocalizations.of(context).chooseDate
                          : _formatEventDate(context, _date!.toIso8601String().substring(0, 10)),
                      style: TextStyle(
                        color: _date == null
                            ? (isLight ? const Color(0xff616161) : const Color(0xff8f8f8f))
                            : (isLight ? Colors.black : Colors.white),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 10),
            GestureDetector(
              onTap: () async {
                final picked = await showTimePicker(
                  context: context,
                  initialTime: _time ?? TimeOfDay.now(),
                );
                if (picked != null) setState(() => _time = picked);
              },
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                decoration: BoxDecoration(
                  color: isLight ? Colors.white : const Color(0xff141414),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: isLight ? const Color(0xffd9dee6) : const Color(0xff2a2a2a),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(Icons.access_time_rounded, size: 16,
                        color: isLight ? Colors.black : Colors.white),
                    const SizedBox(width: 10),
                    Text(
                      _time == null ? AppLocalizations.of(context).chooseTimeOptional : _formatTime(_time!),
                      style: TextStyle(
                        color: _time == null
                            ? (isLight ? const Color(0xff616161) : const Color(0xff8f8f8f))
                            : (isLight ? Colors.black : Colors.white),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 10),
            if (_imageUrl.isNotEmpty)
              Stack(
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(18),
                    child: AspectRatio(
                      aspectRatio: 1.25,
                      child: _EventMedia(url: _imageUrl),
                    ),
                  ),
                  Positioned(
                    top: 8,
                    right: 8,
                    child: GestureDetector(
                      onTap: () => setState(() {
                        _imageUrl = '';
                        _imageChanged = true;
                      }),
                      child: Container(
                        padding: const EdgeInsets.all(4),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.55),
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(Icons.close_rounded, color: Colors.white, size: 18),
                      ),
                    ),
                  ),
                ],
              ),
            const SizedBox(height: 10),
            Row(
              children: [
                _ComposerAction(
                  icon: Icons.image_outlined,
                  onTap: _pickImage,
                ),
                const Spacer(),
                Text(
                  _imageUrl.isNotEmpty ? AppLocalizations.of(context).tapPhotoReplace : AppLocalizations.of(context).photosMakeReal,
                  style: TextStyle(color: isLight ? const Color(0xff616161) : const Color(0xff8f8f8f), fontSize: 12),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  InputDecoration _dec(String hint, bool isLight, {bool error = false}) => InputDecoration(
        hintText: hint,
        hintStyle: TextStyle(color: isLight ? const Color(0xff616161) : const Color(0xff8f8f8f)),
        filled: true,
        fillColor: isLight ? Colors.white : const Color(0xff141414),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(16),
          borderSide: BorderSide(
            color: error ? const Color(0xfff66c6c) : (isLight ? const Color(0xffd9dee6) : Colors.transparent),
          ),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(16),
          borderSide: BorderSide(
            color: error ? const Color(0xfff66c6c) : (isLight ? const Color(0xffd9dee6) : Colors.transparent),
          ),
        ),
      );
}

class _CompactToggle extends StatelessWidget {
  const _CompactToggle({
    required this.label,
    required this.value,
    required this.onChanged,
    this.enabled = true,
  });

  final String label;
  final bool value;
  final ValueChanged<bool> onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: enabled ? () => onChanged(!value) : null,
      borderRadius: BorderRadius.circular(16),
      child: Opacity(
        opacity: enabled ? 1.0 : 0.38,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            color: value ? Colors.white : const Color(0xff141414),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color: value ? Colors.white : const Color(0xff2a2a2a),
            ),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                value ? Icons.check_circle : Icons.circle_outlined,
                size: 16,
                color: value ? Colors.black : Colors.white,
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  label,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: value ? Colors.black : Colors.white,
                    fontWeight: FontWeight.w700,
                    fontSize: 12.5,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ComposerAction extends StatelessWidget {
  const _ComposerAction({required this.icon, required this.onTap});

  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: const Color(0xff0a0a0a),
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(14),
        child: Padding(
          padding: const EdgeInsets.all(11),
          child: Icon(icon, color: Colors.white, size: 19),
        ),
      ),
    );
  }
}

class _EventMedia extends StatelessWidget {
  const _EventMedia({required this.url});

  final String url;

  @override
  Widget build(BuildContext context) {
    // Cap the decode to the display width in physical px (full-bleed card
    // image); avoids decoding a full-res photo into memory. Width-only keeps
    // the aspect ratio.
    final decodeWidth =
        (MediaQuery.sizeOf(context).width * MediaQuery.devicePixelRatioOf(context))
            .round();
    if (url.startsWith('data:')) {
      final comma = url.indexOf(',');
      if (comma > -1) {
        try {
          return Image.memory(
            base64Decode(url.substring(comma + 1)),
            fit: BoxFit.cover,
            cacheWidth: decodeWidth,
          );
        } catch (_) {}
      }
    }
    return CachedNetworkImage(
      imageUrl: url,
      cacheManager: imageCacheManager,
      fit: BoxFit.cover,
      memCacheWidth: decodeWidth,
      fadeInDuration: Duration.zero,
    );
  }
}

class _EventDetailSheet extends StatefulWidget {
  const _EventDetailSheet({
    required this.event,
    required this.token,
    required this.currentUsername,
    required this.currentUserAvatar,
    required this.onAttend,
    required this.onDelete,
    required this.onReport,
    required this.onEdit,
    required this.onOpenUserProfile,
    this.attendEnabled = true,
    this.isAdmin = false,
  });

  final EventItem event;
  final String token;
  final String currentUsername;
  final String currentUserAvatar;
  // Returns the real (isAttending, attendees) once the toggle has gone
  // through — see _EventsPageState._attend — so this sheet, which is built
  // once from a snapshot and never rebuilt by the parent while open, shows
  // the actual result of each tap instead of computing its own guess.
  final Future<(bool isAttending, int attendees)> Function() onAttend;
  final VoidCallback onDelete;
  final VoidCallback onReport;
  final VoidCallback onEdit;
  final ValueChanged<String> onOpenUserProfile;
  final bool attendEnabled;
  final bool isAdmin;

  @override
  State<_EventDetailSheet> createState() => _EventDetailSheetState();
}

class _EventDetailSheetState extends State<_EventDetailSheet> {
  late bool _isAttending = widget.event.isAttending;
  late int _attendees = widget.event.attendees;
  bool _togglingAttend = false;

  List<FeedComment> _comments = [];
  bool _loadingComments = true;
  final _liked = <int, bool>{};
  final _likes = <int, int>{};
  FeedComment? _replyingTo;
  // When replying to a reply, this holds the top-level comment's id so the
  // correct parentId reaches the backend (replies are one level deep) —
  // same as the feed's comment sheet.
  int? _effectiveParentId;
  String _imageUrl = '';
  String _gifUrl = '';
  bool _sending = false;
  bool _picking = false;
  bool _showInputBar = false;
  final _commentCtrl = TextEditingController();
  final _scrollCtrl = ScrollController();
  final _picker = ImagePicker();
  final _commentSectionKey = GlobalKey();
  final _scrollViewKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    _loadComments();
    _scrollCtrl.addListener(_onScroll);
    WidgetsBinding.instance.addPostFrameCallback((_) => _onScroll());
  }

  @override
  void dispose() {
    _scrollCtrl.removeListener(_onScroll);
    _commentCtrl.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  /// Applies the server-confirmed result of a toggle rather than guessing
  /// locally — see the Future type on widget.onAttend for why.
  Future<void> _toggleAttend() async {
    if (_togglingAttend) return;
    setState(() => _togglingAttend = true);
    final (isAttending, attendees) = await widget.onAttend();
    if (!mounted) return;
    setState(() {
      _isAttending = isAttending;
      _attendees = attendees;
      _togglingAttend = false;
    });
  }

  void _onScroll() {
    final commentBox = _commentSectionKey.currentContext?.findRenderObject() as RenderBox?;
    final scrollBox = _scrollViewKey.currentContext?.findRenderObject() as RenderBox?;
    if (commentBox == null || scrollBox == null) return;
    final commentY = commentBox.localToGlobal(Offset.zero).dy;
    final scrollBottom = scrollBox.localToGlobal(Offset.zero).dy + scrollBox.size.height;
    final show = commentY < scrollBottom;
    if (show != _showInputBar) setState(() => _showInputBar = show);
  }

  ImageProvider? _avatarImage(String url) {
    if (url.isEmpty) return null;
    final ImageProvider base;
    if (url.startsWith('data:')) {
      final bytes = decodeAvatarUrl(url);
      if (bytes == null) return null;
      base = MemoryImage(bytes);
    } else {
      String resolved = url;
      if (url.startsWith('/')) {
        resolved = kIsWeb ? '$webBaseUrl$url' : '$apiBaseUrl$url';
      } else if (kIsWeb && url.startsWith('http://')) {
        final uri = Uri.tryParse(url);
        if (uri != null) resolved = '$webBaseUrl${uri.path}';
      }
      base = CachedNetworkImageProvider(resolved);
    }
    // Avatars never render larger than a ~96px-logical circle; cap the decode
    // at 288 physical px (loss-free everywhere, tiny in memory).
    return ResizeImage(base, width: 288);
  }

  void _seedMaps(List<FeedComment> list) {
    for (final c in list) {
      _liked[c.id] = c.liked;
      _likes[c.id] = c.likes;
      _seedMaps(c.replies);
    }
  }

  Future<void> _loadComments() async {
    try {
      final res = await http.get(
        eventCommentsEndpoint(widget.event.id),
        headers: authGetHeaders(widget.token),
      );
      if (!mounted) return;
      if (res.statusCode == 200) {
        final body = jsonDecode(res.body);
        final rawList = body is List
            ? body.whereType<Map<String, dynamic>>().toList()
            : ((body['comments'] ?? body['results']) as List? ?? [])
                .whereType<Map<String, dynamic>>()
                .toList();
        // Same as the feed's comment sheet: the backend already returns only
        // top-level comments, each with its own replies nested inside, so
        // there is no flat-list-to-tree step to do here.
        final comments = rawList.map(FeedComment.fromJson).toList();
        setState(() { _comments = comments; _loadingComments = false; });
        _seedMaps(comments);
      } else {
        setState(() => _loadingComments = false);
      }
    } catch (_) {
      if (mounted) setState(() => _loadingComments = false);
    }
  }

  Future<void> _pickImage() async {
    setState(() => _picking = true);
    try {
      final picked = await _picker.pickImage(
        source: ImageSource.gallery,
        imageQuality: 85,
        maxWidth: 1200,
      );
      if (picked == null || !mounted) return;
      final bytes = await picked.readAsBytes();
      if (!mounted) return;
      final mime = picked.name.toLowerCase().endsWith('.png') ? 'png' : 'jpeg';
      setState(() { _imageUrl = 'data:image/$mime;base64,${base64Encode(bytes)}'; _gifUrl = ''; });
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  Future<void> _pickGif() async {
    final completer = Completer<String?>();
    final listener = _EvtGifListener(
      onSelect: (GiphyMedia media) {
        final url = media.images.fixedWidth?.gifUrl ?? media.images.original?.gifUrl ?? '';
        if (!completer.isCompleted) completer.complete(url.isNotEmpty ? url : null);
      },
      onDismissed: () { if (!completer.isCompleted) completer.complete(null); },
    );
    GiphyDialog.instance.addListener(listener);
    GiphyDialog.instance.configure(
      settings: GiphySettings(
        theme: GiphyTheme.automaticTheme,
        mediaTypeConfig: [GiphyContentType.gif, GiphyContentType.sticker],
        selectedContentType: GiphyContentType.gif,
        showSuggestionsBar: true,
        showConfirmationScreen: false,
      ),
    );
    GiphyDialog.instance.show();
    final url = await completer.future;
    GiphyDialog.instance.removeListener(listener);
    if (!mounted || url == null || url.isEmpty) return;
    setState(() { _gifUrl = url; _imageUrl = ''; });
  }

  Future<void> _send() async {
    final text = _commentCtrl.text.trim();
    if ((text.isEmpty && _imageUrl.isEmpty && _gifUrl.isEmpty) || _sending) return;
    setState(() => _sending = true);
    try {
      final res = await http.post(
        eventCommentsEndpoint(widget.event.id),
        headers: authJsonHeaders(widget.token),
        body: jsonEncode({
          'text': text,
          if (_gifUrl.isNotEmpty) 'imageUrl': _gifUrl,
          if (_imageUrl.isNotEmpty) 'imageUrl': _imageUrl,
          if (_replyingTo != null)
            'parentId': '${_effectiveParentId ?? _replyingTo!.id}',
          if (_effectiveParentId != null) 'replyToUsername': _replyingTo!.author,
        }),
      );
      if (!mounted) return;
      if (res.statusCode == 200 || res.statusCode == 201) {
        _commentCtrl.clear();
        setState(() { _replyingTo = null; _effectiveParentId = null; _imageUrl = ''; _gifUrl = ''; });
        await _loadComments();
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (_scrollCtrl.hasClients) {
            _scrollCtrl.animateTo(
              _scrollCtrl.position.maxScrollExtent,
              duration: const Duration(milliseconds: 300),
              curve: Curves.easeOut,
            );
          }
        });
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _toggleLike(FeedComment comment) async {
    final was = _liked[comment.id] ?? comment.liked;
    final next = (_likes[comment.id] ?? comment.likes) + (was ? -1 : 1);
    setState(() {
      _liked[comment.id] = !was;
      _likes[comment.id] = next;
    });
    try {
      await http.post(
        eventCommentLikeEndpoint(comment.id),
        headers: authJsonHeaders(widget.token),
        body: jsonEncode({'liked': !was}),
      );
      comment.liked = !was;
      comment.likes = next;
    } catch (_) {
      if (mounted) {
        setState(() {
          _liked[comment.id] = was;
          _likes[comment.id] = (_likes[comment.id] ?? comment.likes) + (was ? 1 : -1);
        });
      }
    }
  }

  Future<void> _deleteComment(FeedComment c) async {
    try {
      final res = await http.delete(
        eventCommentsEndpoint(widget.event.id),
        headers: authJsonHeaders(widget.token),
        body: jsonEncode({'commentId': c.id}),
      );
      if (!mounted) return;
      if (res.statusCode == 200) await _loadComments();
    } catch (_) {}
  }

  Future<void> _pinComment(FeedComment c) async {
    try {
      final res = await http.post(
        eventCommentPinEndpoint(c.id),
        headers: authJsonHeaders(widget.token),
        body: jsonEncode({'pinned': !c.pinned}),
      );
      if (!mounted) return;
      if (res.statusCode == 200) await _loadComments();
    } catch (_) {}
  }

  void _showCommentMenu(FeedComment c, bool isReply, bool isLight) {
    final isOwnComment = c.author == widget.currentUsername;
    final isOwner = widget.event.creator == widget.currentUsername;
    final isAdmin = widget.isAdmin;
    showModalBottomSheet(
      context: context,
      useRootNavigator: true,
      showDragHandle: true,
      backgroundColor: isLight ? Colors.white : const Color(0xff0a0a0a),
      builder: (sheetCtx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if ((isOwner || isAdmin) && !isReply)
              ListTile(
                leading: Icon(c.pinned ? Icons.push_pin_rounded : Icons.push_pin_outlined),
                title: Text(c.pinned ? AppLocalizations.of(context).unpinComment : AppLocalizations.of(context).pinComment),
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  _pinComment(c);
                },
              ),
            if (isOwnComment || isAdmin)
              ListTile(
                leading: const Icon(Icons.delete_outline, color: Color(0xfff66c6c)),
                title: Text(AppLocalizations.of(context).deleteComment),
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  _deleteComment(c);
                },
              ),
            if (!isOwnComment)
              ListTile(
                leading: const Icon(Icons.flag_outlined),
                title: Text(AppLocalizations.of(context).reportComment),
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  showReportCommentSheet(
                    context,
                    endpoint: eventCommentReportEndpoint(c.id),
                    token: widget.token,
                  );
                },
              ),
          ],
        ),
      ),
    );
  }

  Widget _tile(FeedComment c, bool isReply, bool isLight, {int? parentCommentId}) {
    final avatar = _avatarImage(c.avatarUrl);
    // Same as the feed's comment tile: a freshly-picked photo is still a
    // data: URL at this point and decodes to bytes; anything the server has
    // already stored (an uploaded photo under /media/..., or a GIF's own
    // giphy.com URL) is a real network image instead. Unconditionally trying
    // to base64-decode every imageUrl — the previous code here — silently
    // produced null for both of those and the picture just never rendered.
    final resolvedImgUrl = c.imageUrl.startsWith('/') ? '$apiBaseUrl${c.imageUrl}' : c.imageUrl;
    final isNetworkImg = resolvedImgUrl.startsWith('http');
    final imgBytes = (!isNetworkImg && resolvedImgUrl.isNotEmpty) ? decodeAvatarUrl(resolvedImgUrl) : null;
    final isLiked = _liked[c.id] ?? c.liked;
    final likeCount = _likes[c.id] ?? c.likes;
    DateTime? created;
    try { created = DateTime.parse(c.createdAt).toLocal(); } catch (_) {}
    return Padding(
      padding: EdgeInsets.fromLTRB(isReply ? 52 : 16, 10, 16, 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          CircleAvatar(
            radius: isReply ? 14 : 18,
            backgroundColor: isLight ? const Color(0xffe6e9ef) : const Color(0xff2a2a2a),
            foregroundImage: avatar,
            child: avatar == null
                ? Text(
                    initialFor(c.author),
                    style: TextStyle(
                      color: isLight ? const Color(0xff444444) : Colors.white,
                      fontSize: isReply ? 9 : 11,
                      fontWeight: FontWeight.w600,
                    ),
                  )
                : null,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (c.pinned) ...[
                  Row(
                    children: [
                      Icon(
                        Icons.push_pin_rounded,
                        size: 12,
                        color: isLight ? const Color(0xff8b95a3) : const Color(0xff7a7a7a),
                      ),
                      const SizedBox(width: 4),
                      Text(
                        AppLocalizations.of(context).pinnedByOrganizer,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: isLight ? const Color(0xff8b95a3) : const Color(0xff7a7a7a),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 2),
                ],
                RichText(
                  text: TextSpan(children: [
                    TextSpan(
                      text: c.author,
                      style: TextStyle(
                        color: isLight ? Colors.black : Colors.white,
                        fontWeight: FontWeight.w700,
                        fontSize: isReply ? 13.5 : 15,
                        height: 1.4,
                      ),
                      recognizer: TapGestureRecognizer()
                        ..onTap = () => widget.onOpenUserProfile(c.author),
                    ),
                    if (c.replyToUsername != null) ...[
                      TextSpan(
                        text: '  ▶  ',
                        style: TextStyle(
                          color: isLight ? const Color(0xffa0a0a8) : const Color(0xff888888),
                          fontSize: isReply ? 10 : 11,
                          height: 1.4,
                        ),
                      ),
                      TextSpan(
                        text: c.replyToUsername,
                        style: TextStyle(
                          color: isLight ? const Color(0xff555555) : const Color(0xffaaaaaa),
                          fontWeight: FontWeight.w400,
                          fontSize: isReply ? 13.5 : 15,
                          height: 1.4,
                        ),
                        recognizer: TapGestureRecognizer()
                          ..onTap = () => widget.onOpenUserProfile(c.replyToUsername!),
                      ),
                    ],
                    if (c.author == widget.event.creator) ...[
                      TextSpan(
                        text: ' · ',
                        style: TextStyle(
                          color: isLight ? const Color(0xff8b95a3) : const Color(0xff7a7a7a),
                          fontWeight: FontWeight.w400,
                          fontSize: isReply ? 12 : 13,
                          height: 1.4,
                        ),
                      ),
                      TextSpan(
                        text: AppLocalizations.of(context).creator,
                        style: TextStyle(
                          color: const Color(0xff3897f0),
                          fontWeight: FontWeight.w700,
                          fontSize: isReply ? 12 : 13,
                          height: 1.4,
                        ),
                      ),
                    ],
                  ]),
                ),
                if (c.text.isNotEmpty) ...[
                  RichText(
                    text: TextSpan(
                      children: buildMentionSpans(
                        c.text,
                        style: TextStyle(
                          color: isLight ? Colors.black : Colors.white,
                          fontWeight: FontWeight.w400,
                          fontSize: isReply ? 13.5 : 15,
                          height: 1.5,
                        ),
                        mentionStyle: TextStyle(
                          color: const Color(0xff3897f0),
                          fontWeight: FontWeight.w600,
                          fontSize: isReply ? 13.5 : 15,
                          height: 1.5,
                        ),
                        onTapMention: widget.onOpenUserProfile,
                      ),
                    ),
                  ),
                  if (firstUrl(c.text) case final link?)
                    LinkPreviewCard(
                      url: link,
                      token: widget.token,
                      isLight: isLight,
                      compact: isReply,
                    ),
                ],
                if (imgBytes != null) ...[
                  const SizedBox(height: 8),
                  CommentPhoto(bytes: imgBytes),
                ] else if (isNetworkImg) ...[
                  const SizedBox(height: 8),
                  CommentPhoto(url: resolvedImgUrl),
                ],
                const SizedBox(height: 6),
                Row(children: [
                  if (created != null)
                    Text(
                      _timeAgo(created),
                      style: TextStyle(
                        fontSize: 12,
                        color: isLight ? const Color(0xff8b95a3) : const Color(0xff7a7a7a),
                      ),
                    ),
                  const SizedBox(width: 14),
                  GestureDetector(
                    onTap: () => setState(() {
                      _replyingTo = c;
                      _effectiveParentId = isReply ? parentCommentId : null;
                    }),
                    child: Text(
                      AppLocalizations.of(context).reply,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: isLight ? const Color(0xff536471) : const Color(0xff71767b),
                      ),
                    ),
                  ),
                ]),
                if (c.likedByOwner && c.author != widget.event.creator) ...[
                  const SizedBox(height: 3),
                  Text(
                    AppLocalizations.of(context).likedByCreator,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: isLight ? const Color(0xff8b95a3) : const Color(0xff7a7a7a),
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 8),
          GestureDetector(
            onTap: () => _toggleLike(c),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  isLiked ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                  size: 18,
                  color: isLiked
                      ? const Color(0xfff66c6c)
                      : (isLight ? const Color(0xffa0a0a0) : const Color(0xff6a6a6a)),
                ),
                if (likeCount > 0)
                  Text(
                    '$likeCount',
                    style: TextStyle(
                      fontSize: 10,
                      color: isLight ? const Color(0xff8b95a3) : const Color(0xff7a7a7a),
                    ),
                  ),
              ],
            ),
          ),
          GestureDetector(
            onTap: () => _showCommentMenu(c, isReply, isLight),
            behavior: HitTestBehavior.opaque,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(6, 2, 0, 0),
              child: Icon(
                Icons.more_horiz_rounded,
                size: 16,
                color: isLight ? const Color(0xffa0a0a0) : const Color(0xff6a6a6a),
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    final event = widget.event;
    final official = event.eventType == 'official';
    final dividerColor = isLight ? const Color(0xfff0f0f0) : const Color(0xff141414);
    final mutedColor = isLight ? const Color(0xff8f8f8f) : const Color(0xff6f6f6f);
    final userAvatar = _avatarImage(widget.currentUserAvatar);
    final previewBytes = _imageUrl.isNotEmpty ? decodeAvatarUrl(_imageUrl) : null;

    return Column(
      children: [
        // ── drag handle ──────────────────────────────────────────────
        Container(
          margin: const EdgeInsets.symmetric(vertical: 12),
          width: 40,
          height: 4,
          decoration: BoxDecoration(
            color: isLight ? const Color(0xffd9dee6) : const Color(0xff2a2a2a),
            borderRadius: BorderRadius.circular(2),
          ),
        ),

        // ── scrollable content ───────────────────────────────────────
        Expanded(
          child: SingleChildScrollView(
            key: _scrollViewKey,
            controller: _scrollCtrl,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // hero
                SizedBox(
                  height: 300,
                  width: double.infinity,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      _EventThumb(event: event, emojiSize: 84),
                      const DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.bottomCenter,
                            end: Alignment.topCenter,
                            stops: [0, 0.55, 1],
                            colors: [Color(0xd9000000), Color(0x22000000), Color(0x00000000)],
                          ),
                        ),
                      ),
                      if (_eventStart(event) case final start?)
                        Positioned(
                          top: 16,
                          left: 16,
                          child: _DateBadge(date: start, accent: _styleFor(event).color),
                        ),
                      Positioned(top: 16, right: 16, child: _CategoryTag(event: event)),
                      Positioned(
                        left: 20,
                        right: 20,
                        bottom: 18,
                        child: Text(
                          event.title,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 26,
                            fontWeight: FontWeight.w800,
                            height: 1.15,
                            letterSpacing: -0.4,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),

                // event details
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 18, 20, 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (_eventStart(event) case final start?) ...[
                        _DetailRow(icon: Icons.calendar_today_outlined, text: _longWhen(context, start)),
                        const SizedBox(height: 10),
                      ],
                      if (event.location.isNotEmpty || event.city.isNotEmpty) ...[
                        if (official && event.location.isNotEmpty)
                          _MapCard(location: event.location)
                        else
                          _DetailRow(
                            icon: Icons.location_on_outlined,
                            text: event.location.isNotEmpty ? _locationDisplay(event.location) : event.city,
                          ),
                        const SizedBox(height: 10),
                      ],
                      _DetailRow(
                        icon: official ? Icons.verified_outlined : Icons.people_outline,
                        text: '${AppLocalizations.of(context).eventsOrganizedBy(event.organizer.isEmpty ? (official ? event.city : AppLocalizations.of(context).eventsCommunity) : event.organizer)} · ${official ? AppLocalizations.of(context).eventsOfficialBadge : AppLocalizations.of(context).eventsCommunityBadge}',
                      ),
                      if (event.ticketsUrl.isNotEmpty) ...[
                        const SizedBox(height: 10),
                        GestureDetector(
                          onTap: () => _openUrl(event.ticketsUrl),
                          child: Row(
                            children: [
                              const Icon(Icons.link_rounded, size: 16, color: Color(0xff0095f6)),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  _siteName(event.ticketsUrl),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Color(0xff0095f6),
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                      const SizedBox(height: 16),
                      Row(
                        children: [
                          Text(
                            AppLocalizations.of(context).eventsGoing(_attendees),
                            style: TextStyle(color: mutedColor, fontSize: 13),
                          ),
                          const Spacer(),
                          if (widget.attendEnabled)
                          GestureDetector(
                            onTap: () {
                              showModalBottomSheet(
                                context: context,
                                useRootNavigator: true,
                                isScrollControlled: true,
                                useSafeArea: true,
                                backgroundColor: isLight ? Colors.white : const Color(0xff0a0a0a),
                                shape: sheetShape(radius: 24, isLight: isLight),
                                builder: (_) => _FriendsAttendingSheet(
                                  eventId: event.id,
                                  token: widget.token,
                                  currentUsername: widget.currentUsername,
                                  isLight: isLight,
                                ),
                              );
                            },
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.people_outline_rounded, size: 14,
                                    color: isLight ? Colors.black : Colors.white),
                                const SizedBox(width: 5),
                                Text(
                                  AppLocalizations.of(context).seeIfFriendsGoing,
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: isLight ? Colors.black : Colors.white,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      if (event.description.isNotEmpty) ...[
                        const SizedBox(height: 16),
                        Text(
                          event.description,
                          style: TextStyle(
                            color: isLight ? Colors.black : Colors.white,
                            height: 1.5,
                            fontSize: 15,
                          ),
                        ),
                      ],
                      const SizedBox(height: 24),
                      // attend / tickets buttons
                      Row(
                        children: [
                          if (official && event.hasTickets) ...[
                            Expanded(
                              child: TextButton(
                                onPressed: event.ticketsUrl.isEmpty ? null : () => _openUrl(event.ticketsUrl),
                                style: TextButton.styleFrom(
                                  backgroundColor: isLight ? const Color(0xffeef1f5) : const Color(0xff141414),
                                  foregroundColor: isLight ? Colors.black : Colors.white,
                                  padding: const EdgeInsets.symmetric(vertical: 14),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(14),
                                    side: BorderSide(color: isLight ? const Color(0xffd9dee6) : const Color(0xff2a2a2a)),
                                  ),
                                ),
                                child: Row(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    const Icon(Icons.link_rounded, size: 18),
                                    const SizedBox(width: 6),
                                    Text(
                                      AppLocalizations.of(context).eventsTickets,
                                      style: const TextStyle(fontWeight: FontWeight.w800),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                          ],
                          Expanded(
                            child: _isAttending
                                ? OutlinedButton(
                                    onPressed: (widget.attendEnabled && !_togglingAttend) ? _toggleAttend : null,
                                    style: OutlinedButton.styleFrom(
                                      foregroundColor: const Color(0xff22c55e),
                                      backgroundColor: const Color(0xff22c55e).withValues(alpha: 0.12),
                                      side: const BorderSide(color: Color(0xff22c55e)),
                                      padding: const EdgeInsets.symmetric(vertical: 14),
                                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                                    ),
                                    child: Row(
                                      mainAxisAlignment: MainAxisAlignment.center,
                                      children: [
                                        const Icon(Icons.check_circle_rounded, size: 18),
                                        const SizedBox(width: 6),
                                        Text(
                                          AppLocalizations.of(context).eventsYoureGoing,
                                          style: const TextStyle(fontWeight: FontWeight.w800),
                                        ),
                                      ],
                                    ),
                                  )
                                : FilledButton(
                                    onPressed: (widget.attendEnabled && !_togglingAttend) ? _toggleAttend : null,
                                    style: FilledButton.styleFrom(
                                      backgroundColor: isLight ? Colors.black : Colors.white,
                                      foregroundColor: isLight ? Colors.white : Colors.black,
                                      padding: const EdgeInsets.symmetric(vertical: 14),
                                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                                    ),
                                    child: Row(
                                      mainAxisAlignment: MainAxisAlignment.center,
                                      children: [
                                        const Icon(Icons.event_available_rounded, size: 18),
                                        const SizedBox(width: 6),
                                        Text(
                                          AppLocalizations.of(context).attend,
                                          style: const TextStyle(fontWeight: FontWeight.w800),
                                        ),
                                      ],
                                    ),
                                  ),
                          ),
                        ],
                      ),
                      // edit / delete / report
                      if (event.creator == widget.currentUsername || widget.isAdmin) ...[
                        const SizedBox(height: 10),
                        SizedBox(
                          width: double.infinity,
                          child: OutlinedButton(
                            onPressed: widget.onEdit,
                            style: OutlinedButton.styleFrom(
                              foregroundColor: isLight ? Colors.black : Colors.white,
                              side: BorderSide(color: isLight ? const Color(0xffd9dee6) : const Color(0xff2a2a2a)),
                              padding: const EdgeInsets.symmetric(vertical: 12),
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                            ),
                            child: Text(AppLocalizations.of(context).editEvent),
                          ),
                        ),
                        const SizedBox(height: 6),
                        SizedBox(
                          width: double.infinity,
                          child: TextButton(
                            onPressed: widget.onDelete,
                            style: TextButton.styleFrom(
                              foregroundColor: const Color(0xfff66c6c),
                              padding: const EdgeInsets.symmetric(vertical: 12),
                            ),
                            child: Text(AppLocalizations.of(context).deleteEvent),
                          ),
                        ),
                      ] else ...[
                        const SizedBox(height: 10),
                        SizedBox(
                          width: double.infinity,
                          child: TextButton(
                            onPressed: widget.onReport,
                            style: TextButton.styleFrom(
                              foregroundColor: const Color(0xfff66c6c),
                              padding: const EdgeInsets.symmetric(vertical: 12),
                            ),
                            child: Text(AppLocalizations.of(context).reportEvent),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),

                // ── comments section ─────────────────────────────────
                Divider(key: _commentSectionKey, color: dividerColor, thickness: 1, height: 1),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
                  child: Text(
                    _loadingComments
                        ? AppLocalizations.of(context).commentsTitle
                        : (_comments.isEmpty
                            ? AppLocalizations.of(context).commentsTitle
                            : AppLocalizations.of(context).eventsCommentsCount(_comments.length)),
                    style: TextStyle(
                      color: isLight ? Colors.black : Colors.white,
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                if (_loadingComments)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 32),
                    child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
                  )
                else if (_comments.isEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
                    child: Text(
                      widget.attendEnabled ? AppLocalizations.of(context).noCommentsBeFirst : AppLocalizations.of(context).noCommentsYet,
                      style: TextStyle(
                        color: isLight ? const Color(0xff8b95a3) : const Color(0xffb3b3b3),
                        height: 1.6,
                      ),
                    ),
                  )
                else
                  Column(
                    children: [
                      for (final c in _comments) ...[
                        _tile(c, false, isLight),
                        for (final r in c.replies)
                          _tile(r, true, isLight, parentCommentId: c.id),
                        const SizedBox(height: 4),
                      ],
                      const SizedBox(height: 12),
                    ],
                  ),
              ],
            ),
          ),
        ),

        // ── comment input bar ────────────────────────────────────────
        if (_showInputBar && widget.attendEnabled)
        Padding(
          padding: EdgeInsets.only(
            bottom: MediaQuery.viewInsetsOf(context).bottom + MediaQuery.paddingOf(context).bottom,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Divider(height: 1, color: isLight ? const Color(0xffd9dee6) : const Color(0xff2a2a2a)),
              if (previewBytes != null)
                Align(
                  alignment: Alignment.centerLeft,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                    child: SizedBox(
                      width: 80,
                      height: 80,
                      child: Stack(
                        clipBehavior: Clip.none,
                        children: [
                          ClipRRect(
                            borderRadius: BorderRadius.circular(10),
                            child: Image.memory(
                              previewBytes,
                              width: 80,
                              height: 80,
                              fit: BoxFit.cover,
                            ),
                          ),
                          Positioned(
                            top: -8,
                            right: -8,
                            child: GestureDetector(
                              onTap: () => setState(() => _imageUrl = ''),
                              child: Container(
                                width: 22,
                                height: 22,
                                decoration: const BoxDecoration(
                                  color: Colors.black,
                                  shape: BoxShape.circle,
                                ),
                                child: const Icon(Icons.close, size: 14, color: Colors.white),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              if (_gifUrl.isNotEmpty)
                Align(
                  alignment: Alignment.centerLeft,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                    child: SizedBox(
                      width: 80,
                      height: 80,
                      child: Stack(
                        clipBehavior: Clip.none,
                        children: [
                          ClipRRect(
                            borderRadius: BorderRadius.circular(10),
                            child: Image.network(
                              _gifUrl,
                              width: 80,
                              height: 80,
                              fit: BoxFit.cover,
                            ),
                          ),
                          Positioned(
                            top: -8,
                            right: -8,
                            child: GestureDetector(
                              onTap: () => setState(() => _gifUrl = ''),
                              child: Container(
                                width: 22,
                                height: 22,
                                decoration: const BoxDecoration(
                                  color: Colors.black,
                                  shape: BoxShape.circle,
                                ),
                                child: const Icon(Icons.close, size: 14, color: Colors.white),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              if (_replyingTo != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                  child: Row(
                    children: [
                      Icon(Icons.reply_rounded, size: 16,
                          color: isLight ? const Color(0xff536471) : const Color(0xff71767b)),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          'Replying to @${_replyingTo!.author}',
                          style: TextStyle(
                            fontSize: 13,
                            color: isLight ? const Color(0xff536471) : const Color(0xff71767b),
                          ),
                        ),
                      ),
                      GestureDetector(
                        onTap: () => setState(() {
                          _replyingTo = null;
                          _effectiveParentId = null;
                        }),
                        child: Icon(Icons.close, size: 16,
                            color: isLight ? const Color(0xff536471) : const Color(0xff71767b)),
                      ),
                    ],
                  ),
                ),
              MentionSuggestions(
                controller: _commentCtrl,
                token: widget.token,
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                child: Row(
                  children: [
                    CircleAvatar(
                      radius: 16,
                      backgroundColor: isLight ? const Color(0xffe6e9ef) : const Color(0xff2a2a2a),
                      foregroundImage: userAvatar,
                      child: userAvatar == null
                          ? Text(
                              initialFor(widget.currentUsername),
                              style: TextStyle(
                                color: isLight ? const Color(0xff444444) : Colors.white,
                                fontSize: 10,
                                fontWeight: FontWeight.w600,
                              ),
                            )
                          : null,
                    ),
                    const SizedBox(width: 6),
                    GestureDetector(
                      onTap: _picking ? null : _pickImage,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: Icon(
                          Icons.photo_outlined,
                          size: 24,
                          color: _picking
                              ? (isLight ? const Color(0xffd0d0d0) : const Color(0xff444444))
                              : (isLight ? const Color(0xff536471) : const Color(0xff71767b)),
                        ),
                      ),
                    ),
                    GestureDetector(
                      onTap: _pickGif,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: Icon(
                          Icons.gif,
                          size: 28,
                          color: isLight ? const Color(0xff536471) : const Color(0xff71767b),
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: ValueListenableBuilder<TextEditingValue>(
                        valueListenable: _commentCtrl,
                        builder: (context, value, _) {
                          final canSend = value.text.trim().isNotEmpty || _imageUrl.isNotEmpty || _gifUrl.isNotEmpty;
                          return TextField(
                            controller: _commentCtrl,
                            style: TextStyle(
                              color: isLight ? Colors.black : Colors.white,
                              fontSize: 14,
                            ),
                            cursorColor: isLight ? Colors.black : Colors.white,
                            decoration: InputDecoration(
                              hintText: _replyingTo != null
                                  ? AppLocalizations.of(context).replyToHint(_replyingTo!.author)
                                  : AppLocalizations.of(context).addCommentHint,
                              hintStyle: TextStyle(
                                color: isLight ? const Color(0xff8b95a3) : const Color(0xff9a9a9a),
                                fontSize: 14,
                              ),
                              contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                              filled: true,
                              fillColor: isLight ? const Color(0xfff0f2f5) : const Color(0xff141414),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(24),
                                borderSide: BorderSide.none,
                              ),
                              enabledBorder: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(24),
                                borderSide: BorderSide.none,
                              ),
                              focusedBorder: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(24),
                                borderSide: BorderSide.none,
                              ),
                              suffixIcon: canSend
                                  ? _sending
                                      ? const Padding(
                                          padding: EdgeInsets.all(10),
                                          child: SizedBox(
                                            width: 18, height: 18,
                                            child: CircularProgressIndicator(strokeWidth: 2),
                                          ),
                                        )
                                      : GestureDetector(
                                          onTap: _send,
                                          child: Padding(
                                            padding: const EdgeInsets.all(8),
                                            child: Container(
                                              width: 34,
                                              height: 34,
                                              decoration: const BoxDecoration(
                                                color: Color(0xff3897f0),
                                                shape: BoxShape.circle,
                                              ),
                                              child: const Icon(Icons.arrow_upward_rounded, color: Colors.white, size: 20),
                                            ),
                                          ),
                                        )
                                  : null,
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _DetailRow extends StatelessWidget {
  const _DetailRow({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 14, color: const Color(0xff8f8f8f)),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            text,
            style: const TextStyle(color: Color(0xff8f8f8f), fontSize: 12),
          ),
        ),
      ],
    );
  }
}

class _MapCard extends StatelessWidget {
  const _MapCard({required this.location});

  final String location;

  @override
  Widget build(BuildContext context) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    final display = _locationDisplay(location);
    // If we have exact coordinates, use them for more accurate deep links.
    final (:lat, :lon) = _parseCoords(location);
    final encoded = Uri.encodeComponent(display);
    final appleMapsUri = (lat != null && lon != null)
        ? Uri.parse('https://maps.apple.com/?ll=$lat,$lon&q=$encoded')
        : Uri.parse('https://maps.apple.com/?q=$encoded');
    final googleMapsUri = (lat != null && lon != null)
        ? Uri.parse('https://www.google.com/maps/search/?api=1&query=$lat,$lon')
        : Uri.parse('https://www.google.com/maps/search/?api=1&query=$encoded');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(16),
          child: SizedBox(
            height: 160,
            child: IgnorePointer(
              child: _EventMapView(location: location, isLight: isLight),
            ),
          ),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            const Icon(Icons.location_on_outlined, size: 14, color: Color(0xff8f8f8f)),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                display,
                style: const TextStyle(color: Color(0xff8f8f8f), fontSize: 12),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: _MapButton(
                label: 'Apple Maps',
                icon: Icons.map_outlined,
                onTap: () => launchUrl(appleMapsUri, mode: LaunchMode.externalApplication),
                isLight: isLight,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _MapButton(
                label: 'Google Maps',
                icon: Icons.map_outlined,
                onTap: () => launchUrl(googleMapsUri, mode: LaunchMode.externalApplication),
                isLight: isLight,
              ),
            ),
          ],
        ),
      ],
    );
  }
}

class _EventMapView extends StatefulWidget {
  const _EventMapView({required this.location, required this.isLight});
  final String location;
  final bool isLight;

  @override
  State<_EventMapView> createState() => _EventMapViewState();
}

class _EventMapViewState extends State<_EventMapView> {
  WebViewController? _ctrl;

  @override
  void initState() {
    super.initState();
    if (kIsWeb) return;
    if (Platform.isAndroid) {
      _initAndroid();
    } else {
      _initIOS();
    }
  }

  Future<void> _initAndroid() async {
    final ctrl = await _ensureAndroidSharedMapController();
    if (!mounted) return;
    await _applyLocationToSharedMap(ctrl, widget.location, widget.isLight);
    if (mounted) setState(() => _ctrl = ctrl);
  }

  Future<void> _initIOS() async {
    // We inline mapkit.js so WKWebView parses it quickly with no network hit.
    if (_eventMapkitJs == null) {
      try {
        _eventMapkitJs = await rootBundle.loadString('assets/mapkit.js');
      } catch (_) {}
    }
    if (!mounted) return;
    final ctrl = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(widget.isLight ? const Color(0xfff0f2f5) : const Color(0xff141414))
      ..setNavigationDelegate(NavigationDelegate(
        onWebResourceError: (e) => debugPrint('[eventmap] ${e.description}'),
      ))
      ..loadHtmlString(
        _buildMapHtml(widget.location, inlineJs: _eventMapkitJs),
        baseUrl: 'https://netnest.net',
      );
    if (mounted) setState(() => _ctrl = ctrl);
  }

  @override
  Widget build(BuildContext context) {
    if (kIsWeb || _ctrl == null) {
      return ColoredBox(
        color: widget.isLight ? const Color(0xfff0f2f5) : const Color(0xff141414),
        child: const Center(child: CircularProgressIndicator(strokeWidth: 2)),
      );
    }
    return WebViewWidget(
      // The Android controller is a shared singleton reused across every
      // event's map view — keying on it keeps Flutter from tearing down and
      // recreating the underlying platform view when the widget rebuilds.
      key: Platform.isAndroid ? const ValueKey('android-shared-event-map') : null,
      controller: _ctrl!,
    );
  }
}

String _buildMapHtml(String address, {String? inlineJs}) {
  // Parse "lat,lon|Display Name" format written by _selectSuggestion.
  double? lat, lon;
  String displayAddr = address;
  final pipe = address.indexOf('|');
  if (pipe > 0) {
    displayAddr = address.substring(pipe + 1);
    final coords = address.substring(0, pipe).split(',');
    if (coords.length == 2) {
      lat = double.tryParse(coords[0]);
      lon = double.tryParse(coords[1]);
    }
  }

  final String pinJs;
  if (lat != null && lon != null) {
    pinJs = '''
      var coord = new mapkit.Coordinate($lat, $lon);
      var pin = new mapkit.MarkerAnnotation(coord, { color: '#ff3040', calloutEnabled: false });
      map.addAnnotation(pin);
      map.setRegionAnimated(new mapkit.CoordinateRegion(coord, new mapkit.CoordinateSpan(0.008, 0.008)));''';
  } else {
    final escaped = displayAddr.replaceAll("'", "\\'");
    pinJs = '''
      var geocoder = new mapkit.Geocoder({ language: 'en-GB' });
      geocoder.lookup('$escaped', function(err, data) {
        if (err || !data.results || !data.results.length) return;
        var coord = data.results[0].coordinate;
        var pin = new mapkit.MarkerAnnotation(coord, { color: '#ff3040', calloutEnabled: false });
        map.addAnnotation(pin);
        map.setRegionAnimated(new mapkit.CoordinateRegion(coord, new mapkit.CoordinateSpan(0.008, 0.008)));
      });''';
  }

  final buf = StringBuffer();
  buf.write('''<!DOCTYPE html>
<html>
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="initial-scale=1.0,width=device-width">
  <style>
    html,body,#map{margin:0;padding:0;width:100%;height:100%;overflow:hidden;}
    * { -webkit-tap-highlight-color: transparent; -webkit-user-select: none; user-select: none; }
  </style>
</head>
<body>
  <div id="map"></div>
  <script>
    function initMap() {
      mapkit.init({ authorizationCallback: function(done) { done('$_kMapToken'); } });
      var map = new mapkit.Map('map', {
        colorScheme: mapkit.Map.ColorSchemes.Dark,
        showsCompass: mapkit.FeatureVisibility.Hidden,
        showsScale: mapkit.FeatureVisibility.Hidden,
        showsMapTypeControl: false,
        showsZoomControl: false,
        showsUserLocationControl: false,
      });
      map.isScrollEnabled = false;
      map.isZoomEnabled = false;
      map.isRotationEnabled = false;
      map.isPitchEnabled = false;
      try { map.pointOfInterestFilter = mapkit.PointOfInterestFilter.excludingAllCategories; } catch(_) {}
      $pinJs
    }
  </script>
''');

  if (inlineJs != null) {
    buf.write('<script>$inlineJs</script>\n<script>initMap();</script>\n');
  } else {
    buf.write('''<script>
(function(){
  var s=document.createElement('script');
  s.src='$_kMapKitCdn';
  s.onload=initMap;
  document.head.appendChild(s);
})();
</script>
''');
  }

  buf.write('</body></html>');
  return buf.toString();
}

class _MapButton extends StatelessWidget {
  const _MapButton({required this.label, required this.icon, required this.onTap, required this.isLight});

  final String label;
  final IconData icon;
  final VoidCallback onTap;
  final bool isLight;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 10),
        decoration: BoxDecoration(
          color: isLight ? const Color(0xfff0f2f5) : const Color(0xff141414),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: isLight ? const Color(0xffd9dee6) : const Color(0xff2a2a2a),
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 15, color: isLight ? Colors.black : Colors.white),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                color: isLight ? Colors.black : Colors.white,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ── Friends Attending Sheet ───────────────────────────────────────────────────

class _FriendsAttendingSheet extends StatefulWidget {
  const _FriendsAttendingSheet({
    required this.eventId,
    required this.token,
    required this.currentUsername,
    required this.isLight,
  });
  final int eventId;
  final String token;
  final String currentUsername;
  final bool isLight;

  @override
  State<_FriendsAttendingSheet> createState() => _FriendsAttendingSheetState();
}

class _FriendsAttendingSheetState extends State<_FriendsAttendingSheet> {
  List<UserProfile>? _friends;
  bool _error = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final results = await Future.wait([
        http.get(eventAttendeesEndpoint(widget.eventId),
            headers: authGetHeaders(widget.token)),
        http.get(followingEndpoint(widget.currentUsername),
            headers: authGetHeaders(widget.token)),
        http.get(followersEndpoint(widget.currentUsername),
            headers: authGetHeaders(widget.token)),
      ]);

      if (!mounted) return;

      final attendeesRes = results[0];
      final followingRes = results[1];
      final followersRes = results[2];

      Set<String> attendeeNames = {};
      if (attendeesRes.statusCode == 200) {
        final body = jsonDecode(attendeesRes.body);
        final list = body is List
            ? body
            : ((body['attendees'] ?? body['users'] ?? body['results'] ?? const []) as List);
        attendeeNames = list
            .whereType<Map<String, dynamic>>()
            .map((j) => j['username']?.toString() ?? '')
            .where((u) => u.isNotEmpty)
            .toSet();
      }

      List<UserProfile> parseUsers(http.Response res, List<String> keys) {
        if (res.statusCode != 200) return [];
        final body = jsonDecode(res.body);
        final list = body is List ? body : (() {
          for (final k in keys) {
            if (body[k] != null) return body[k] as List;
          }
          return const [];
        })();
        return list.whereType<Map<String, dynamic>>().map(UserProfile.fromJson).toList();
      }

      final following = parseUsers(followingRes, ['following', 'users', 'results']);
      final followers = parseUsers(followersRes, ['followers', 'users', 'results']);

      // Mutual only: a "friend" is someone you follow who also follows you back
      final followerNames = followers.map((u) => u.username).toSet();
      final mutualFriends = following
          .where((u) => u.username != widget.currentUsername && followerNames.contains(u.username))
          .toList();

      final friends = mutualFriends
          .where((u) => attendeeNames.contains(u.username))
          .toList();

      if (mounted) setState(() => _friends = friends);
    } catch (_) {
      if (mounted) setState(() => _error = true);
    }
  }

  Uint8List? _decodeAvatar(String url) {
    if (!url.startsWith('data:')) return null;
    final comma = url.indexOf(',');
    if (comma < 0) return null;
    try { return base64Decode(url.substring(comma + 1)); } catch (_) { return null; }
  }

  @override
  Widget build(BuildContext context) {
    final isLight = widget.isLight;
    final textColor = isLight ? Colors.black : Colors.white;

    Widget body;
    if (_error) {
      body = Center(child: Text(AppLocalizations.of(context).couldNotLoad, style: const TextStyle(color: Color(0xffb3b3b3))));
    } else if (_friends == null) {
      body = const Center(child: CircularProgressIndicator());
    } else if (_friends!.isEmpty) {
      body = Center(
        child: Text(AppLocalizations.of(context).noFriendsGoing,
            style: const TextStyle(color: Color(0xffb3b3b3))),
      );
    } else {
      body = ListView.builder(
        padding: const EdgeInsets.only(top: 8, bottom: 32),
        itemCount: _friends!.length,
        itemBuilder: (_, i) {
          final u = _friends![i];
          final bytes = _decodeAvatar(u.avatarUrl);
          return ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 4),
            leading: CircleAvatar(
              radius: 22,
              backgroundColor: isLight ? const Color(0xffe6e9ef) : const Color(0xff2a2a2a),
              foregroundImage: bytes != null ? MemoryImage(bytes) : null,
              child: bytes == null
                  ? Text(
                      u.username.isNotEmpty ? u.username[0].toUpperCase() : '?',
                      style: TextStyle(fontWeight: FontWeight.w600, color: textColor),
                    )
                  : null,
            ),
            title: Text(
              u.fullName.isNotEmpty ? u.fullName : u.username,
              style: TextStyle(fontWeight: FontWeight.w600, color: textColor),
            ),
            subtitle: u.fullName.isNotEmpty
                ? Text('@${u.username}', style: const TextStyle(color: Color(0xffb3b3b3), fontSize: 13))
                : null,
          );
        },
      );
    }

    return Column(
      children: [
        Container(
          margin: const EdgeInsets.symmetric(vertical: 12),
          width: 40, height: 4,
          decoration: BoxDecoration(
            color: isLight ? const Color(0xffd9dee6) : const Color(0xff2a2a2a),
            borderRadius: BorderRadius.circular(2),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
          child: Text(
            AppLocalizations.of(context).friendsGoing,
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: textColor),
          ),
        ),
        Divider(height: 1, color: isLight ? const Color(0xffe0e0e0) : const Color(0xff242424)),
        Expanded(child: body),
      ],
    );
  }
}

class _EvtGifListener implements GiphyMediaSelectionListener {
  _EvtGifListener({required this.onSelect, required this.onDismissed});
  final void Function(GiphyMedia media) onSelect;
  final VoidCallback onDismissed;

  @override
  void onMediaSelect(GiphyMedia media) => onSelect(media);

  @override
  void onDismiss() => onDismissed();
}
