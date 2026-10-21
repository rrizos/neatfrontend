import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'package:audioplayers/audioplayers.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:gal/gal.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:giphy_flutter_sdk/dto/giphy_content_type.dart';
import 'package:giphy_flutter_sdk/dto/giphy_media.dart';
import 'package:giphy_flutter_sdk/dto/giphy_settings.dart';
import 'package:giphy_flutter_sdk/dto/giphy_theme.dart';
import 'package:giphy_flutter_sdk/giphy_dialog.dart';
import '../core/http_client.dart' as http;
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:record/record.dart';

import '../../l10n/app_localizations.dart';
import '../core/api.dart';
import '../core/deleted_posts.dart';
import '../core/avatar_store.dart';
import '../core/link_preview.dart';
import '../core/locale_state.dart';
import '../core/media_cache.dart';
import '../core/models.dart';
import '../core/neat_loader.dart';
import 'dm_media.dart';
import '../core/post_card.dart';
import '../core/realtime_service.dart';
import '../core/report_post_sheet.dart';
import '../core/sheet_style.dart';

// ─── Colour tokens ────────────────────────────────────────────────────────────

const _kBlue      = Color(0xff3897f0);
const _kOtherDark = Color(0xff262626);
const _kOtherLgt  = Color(0xffefefef);
const _kBgDark    = Color(0xff000000);
const _kBgLgt     = Color(0xffffffff);
const _kInputDark = Color(0xff1c1c1e);
const _kInputLgt  = Color(0xfff0f0f0);
const _kSubDark   = Color(0xff8e8e8e);
const _kSubLgt    = Color(0xff737373);
const _kDivDark   = Color(0xff1c1c1e);
const _kDivLgt    = Color(0xffe0e0e0);

// ─── Message-type prefixes ────────────────────────────────────────────────────

const _kPostPrefix        = '__neat_post__:';
const _kImagePrefix       = '__neat_image__:';
// A Giphy GIF sent as a direct URL — no bytes uploaded, no backend re-encoding.
// Carrying the URL in the message text preserves animation; uploading the bytes
// would cause the server to JPEG-convert them and strip every frame but the first.
const _kGifUrlPrefix      = '__neat_gif_url__:';

/// How long a sent photo lives, in the recipient's hands.
///
/// The wire values are the server's (`Message.PHOTO_MODES`); [keep] sends
/// nothing at all, which is what an ordinary photo has always been.
enum _PhotoMode {
  keep(''),
  once('once'),
  replay('replay');

  const _PhotoMode(this.wire);
  final String wire;

  /// How many times each person may open one — mirrors `Message.OPEN_BUDGET`
  /// on the server, and is what the sender's own bubble starts with before
  /// the server's copy of the message arrives.
  int get budget => switch (this) {
        _PhotoMode.keep => 0,
        _PhotoMode.once => 1,
        _PhotoMode.replay => 2,
      };

  static _PhotoMode fromWire(String value) => switch (value) {
        'once' => _PhotoMode.once,
        'replay' => _PhotoMode.replay,
        _ => _PhotoMode.keep,
      };
}

const _kVoicePrefix       = '__neat_voice__:';
const _kReplyPrefix = '__neat_reply__:';

/// Photos sent by a build that offered "view once" / "allow replay".
///
/// Those two modes were only ever a prefix: nothing on either side ever read
/// them back, so a photo sent that way reached the other person as a wall of
/// base64 text instead of a picture — and stayed that way in the history.
/// They are no longer sent (see [_PhotoPreviewPage]), but the messages are
/// still in people's conversations, so they are still read here and shown as
/// what they always were: an ordinary photo.
const _kLegacyImagePrefixes = [
  '__neat_imgreplay__:',
  '__neat_imgonce__:',
];

// ─── Image helpers ────────────────────────────────────────────────────────────

Uint8List? _dataUrlBytes(String v) {
  if (!v.startsWith('data:')) return null;
  final c = v.indexOf(',');
  if (c < 0) return null;
  try { return base64Decode(v.substring(c + 1)); } catch (_) { return null; }
}

ImageProvider? _imgProvider(String url) {
  if (url.isEmpty) return null;
  final b = _dataUrlBytes(url);
  if (b != null) return MemoryImage(b);
  return CachedNetworkImageProvider(url, cacheManager: imageCacheManager);
}

Widget _avatar({
  required String username,
  required String url,
  required double radius,
  bool isLight = false,
  bool ring = false,
}) {
  // Decode avatars at the circle's physical size instead of full resolution.
  // radius*2 logical px × a 3.0 max device-pixel-ratio cap covers all phones;
  // over-decoding on the rare DPR>3 screen is harmless.
  final base = _imgProvider(AvatarStore.resolve(username, url));
  final avatarImage = base == null
      ? null
      : ResizeImage(base, width: (radius * 2 * 3).round());
  Widget w = CircleAvatar(
    radius: radius,
    backgroundColor: isLight ? const Color(0xffd8d8d8) : const Color(0xff3a3a3a),
    foregroundImage: avatarImage,
    // always provide child as letter fallback in case foregroundImage fails
    child: Text(
      initialFor(username),
      style: TextStyle(
        color: isLight ? Colors.black87 : Colors.white,
        fontWeight: FontWeight.w700,
        fontSize: radius * 0.72,
      ),
    ),
  );
  if (!ring) return w;
  return Container(
    padding: const EdgeInsets.all(2),
    decoration: const BoxDecoration(color: _kBlue, shape: BoxShape.circle),
    child: Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(color: const Color(0xff000000), width: 2),
      ),
      child: w,
    ),
  );
}

// ─── Bubble radius ────────────────────────────────────────────────────────────

BorderRadius _bubbleRadius(bool mine, bool isLast) {
  const big  = Radius.circular(20);
  const tail = Radius.circular(4);
  if (!isLast) return const BorderRadius.all(big);
  return mine
      ? const BorderRadius.only(topLeft: big, topRight: big, bottomLeft: big, bottomRight: tail)
      : const BorderRadius.only(topLeft: big, topRight: big, bottomLeft: tail, bottomRight: big);
}

// ─── Time helpers ─────────────────────────────────────────────────────────────

String _inboxTime(BuildContext context, DateTime t) {
  final l10n = AppLocalizations.of(context);
  final d = DateTime.now().difference(t);
  if (d.inMinutes < 1) return l10n.timeNowShort;
  if (d.inHours   < 1) return l10n.timeMinutesShortSuffix(d.inMinutes);
  if (d.inDays    < 1) return l10n.timeHoursShortSuffix(d.inHours);
  if (d.inDays    < 7) return l10n.timeDaysShortSuffix(d.inDays);
  return '${t.day}/${t.month}';
}

// ─── Presence helpers ─────────────────────────────────────────────────────────

const _kGreen = Color(0xff3fc95a);
const _kActiveNowThreshold = Duration(minutes: 5);

/// Returns "Active now", "Active 3m ago", "Active 2h ago", "Active 3d ago",
/// or null when last_active is unknown / too old (>7 days).
String? _presenceLabel(BuildContext context, DateTime? lastActive) {
  if (lastActive == null) return null;
  final l10n = AppLocalizations.of(context);
  final d = DateTime.now().toUtc().difference(lastActive.toUtc());
  if (d < _kActiveNowThreshold) return l10n.activeNowLabel;
  if (d.inMinutes < 60) return l10n.activeMinutesAgo(d.inMinutes);
  if (d.inHours   < 24) return l10n.activeHoursAgo(d.inHours);
  if (d.inDays    < 7)  return l10n.activeDaysAgo(d.inDays);
  return null;
}

bool _isActiveNow(DateTime? lastActive) {
  if (lastActive == null) return false;
  return DateTime.now().toUtc().difference(lastActive.toUtc()) < _kActiveNowThreshold;
}

const _kEnWeekdaysShort = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
const _kElWeekdaysShort = ['Δευ', 'Τρί', 'Τετ', 'Πέμ', 'Παρ', 'Σάβ', 'Κυρ'];

String _chatTime(BuildContext context, DateTime t) {
  final d  = DateTime.now().difference(t);
  final hh = t.hour.toString().padLeft(2, '0');
  final mm = t.minute.toString().padLeft(2, '0');
  if (d.inDays == 0) return '$hh:$mm';
  final days = isEnglishLocale ? _kEnWeekdaysShort : _kElWeekdaysShort;
  if (d.inDays < 7) return '${days[t.weekday - 1]} $hh:$mm';
  return '${t.day}/${t.month}/${t.year}';
}

bool _showDivider(List<MessageItem> msgs, int i) =>
    i == 0 || msgs[i].created.difference(msgs[i - 1].created).inMinutes >= 5;

bool _isLastInGroup(List<MessageItem> msgs, int i) =>
    i == msgs.length - 1 || msgs[i].sender != msgs[i + 1].sender;

String? _extractError(String body) {
  try {
    final d = jsonDecode(body);
    if (d is Map<String, dynamic>) return d['error']?.toString();
  } catch (_) {}
  return null;
}

// ─── Message-type parsers ─────────────────────────────────────────────────────

Map<String, dynamic>? _parsePost(String t) {
  if (!t.startsWith(_kPostPrefix)) return null;
  try {
    final d = jsonDecode(t.substring(_kPostPrefix.length));
    return d is Map<String, dynamic> ? d : null;
  } catch (_) { return null; }
}

/// The prefix [t] carries if it is a photo message at all, legacy ones
/// included. Everything that has to recognise a photo — the bubble, the
/// inbox preview, the reply quote — goes through this.
String? _imagePrefixOf(String t) {
  if (t.startsWith(_kImagePrefix)) return _kImagePrefix;
  for (final prefix in _kLegacyImagePrefixes) {
    if (t.startsWith(prefix)) return prefix;
  }
  return null;
}

Uint8List? _parseImage(String t) {
  final prefix = _imagePrefixOf(t);
  if (prefix == null) return null;
  try { return base64Decode(t.substring(prefix.length)); }
  catch (_) { return null; }
}

/// Returns the Giphy URL if this message carries a GIF sent via [_kGifUrlPrefix].
String? _parseGifUrl(String t) {
  if (!t.startsWith(_kGifUrlPrefix)) return null;
  final url = t.substring(_kGifUrlPrefix.length);
  return url.isNotEmpty ? url : null;
}

({Uint8List bytes, int secs})? _parseVoice(String t) {
  if (!t.startsWith(_kVoicePrefix)) return null;
  final data = t.substring(_kVoicePrefix.length);
  final sep  = data.lastIndexOf('|');
  if (sep < 0) return null;
  try {
    final bytes = base64Decode(data.substring(0, sep));
    final secs  = int.tryParse(data.substring(sep + 1)) ?? 0;
    return (bytes: bytes, secs: secs);
  } catch (_) { return null; }
}

({String sender, String preview, String text, int? id})? _parseReply(String t) {
  if (!t.startsWith(_kReplyPrefix)) return null;
  try {
    final d = jsonDecode(t.substring(_kReplyPrefix.length)) as Map<String, dynamic>;
    return (
      sender: d['sender']?.toString() ?? '',
      preview: d['preview']?.toString() ?? '',
      text: d['text']?.toString() ?? '',
      id: d['id'] != null ? int.tryParse(d['id'].toString()) : null,
    );
  } catch (_) { return null; }
}

// ─────────────────────────────────────────────────────────────────────────────
// MessagesPage  (inbox)
// ─────────────────────────────────────────────────────────────────────────────

class MessagesPage extends StatefulWidget {
  const MessagesPage({
    super.key,
    required this.token,
    required this.currentUsername,
    required this.currentAvatarUrl,
    required this.suggestedUsers,
    required this.onLogout,
    this.onOpenPost,
    this.onOpenUserProfile,
    this.realtime,
  });

  final String token;
  final String currentUsername;
  final String currentAvatarUrl;
  final List<UserProfile> suggestedUsers;
  final Future<void> Function() onLogout;
  final void Function(String author, int postId)? onOpenPost;
  final ValueChanged<String>? onOpenUserProfile;
  // Native only — see realtime_service.dart. Null on web, where this screen
  // keeps its original polling behavior untouched.
  final RealtimeService? realtime;

  @override
  State<MessagesPage> createState() => _MessagesPageState();
}

class _MessagesPageState extends State<MessagesPage>
    with SingleTickerProviderStateMixin {
  List<ConversationSummary> _convs = [];
  bool _loading = true;
  bool _isOffline = false;
  final _search = TextEditingController();
  final ValueNotifier<int?> _openSwipeId = ValueNotifier(null);
  Timer? _presenceTimer;
  Timer? _inboxPollTimer;
  Timer? _inboxRefreshDebounce;
  StreamSubscription<RealtimeEvent>? _realtimeSub;
  // Full-screen swipe-back gesture state
  /// How far the inbox has been dragged, as a notifier rather than state:
  /// it changes every frame of a drag and only the Transform cares.
  final ValueNotifier<double> _swipeOffset = ValueNotifier<double>(0);
  late Animation<double> _swipeAnimInbox;
  late final AnimationController _swipeCtrlInbox;

  @override
  void initState() {
    super.initState();
    _swipeCtrlInbox = AnimationController(vsync: this, duration: const Duration(milliseconds: 220));
    _swipeAnimInbox = AlwaysStoppedAnimation(0);
    _loadInboxCache();
    _load();
    if (kIsWeb) {
      _pingPresence();
      _presenceTimer  = Timer.periodic(const Duration(seconds: 30), (_) => _pingPresence());
      _inboxPollTimer = Timer.periodic(const Duration(seconds: 3),  (_) => _load());
    } else {
      // Presence is connection-driven over the socket now (see
      // RealtimeService/consumers.py) — no heartbeat needed. Any relevant
      // push event just triggers an immediate refetch of the inbox; the
      // slow timer below is purely a safety net in case an event is ever
      // missed (a dropped connection during the reconnect window, etc).
      _realtimeSub = widget.realtime?.events.listen(_onRealtimeEvent);
      _inboxPollTimer = Timer.periodic(const Duration(seconds: 25), (_) => _load());
    }
  }

  @override
  void dispose() {
    _swipeCtrlInbox.dispose();
    _presenceTimer?.cancel();
    _inboxPollTimer?.cancel();
    _inboxRefreshDebounce?.cancel();
    _realtimeSub?.cancel();
    _search.dispose();
    _openSwipeId.dispose();
    _swipeOffset.dispose();
    super.dispose();
  }

  void _snapBackInbox() {
    _swipeAnimInbox = Tween<double>(begin: _swipeOffset.value, end: 0)
        .animate(CurvedAnimation(parent: _swipeCtrlInbox, curve: Curves.easeOut));
    _swipeCtrlInbox.duration = const Duration(milliseconds: 220);
    _swipeCtrlInbox.reset();
    _swipeCtrlInbox.forward().whenComplete(() {
      if (mounted) _swipeOffset.value = 0;
    });
  }

  /// Returns to the feed.
  ///
  /// Deliberately does *not* animate the page out itself. The route already
  /// has an exit transition — it slid in from the right, so popping slides it
  /// back that way — and hand-animating on top of that played the whole thing
  /// twice: once under the finger, then again as the route left. Snapping the
  /// drag offset back to zero hands over cleanly, and the route's own
  /// transition is the single animation the user sees.
  /// Returns to the feed.
  ///
  /// The offset is deliberately left exactly where the finger released it. The
  /// route has its own exit transition, and that transition *adds* to this
  /// offset — so the page carries on from where it was instead of snapping to
  /// centre first. Resetting it to zero here is what produced the visible
  /// stutter: one frame at the dragged position, the next back at centre, then
  /// the route sliding out from there.
  void _leaveInbox() {
    _swipeCtrlInbox.stop();
    Navigator.of(context).pop();
  }

  Future<void> _pingPresence() async {
    try {
      await http.post(presenceEndpoint, headers: authJsonHeaders(widget.token));
    } catch (_) {}
  }

  Future<void> _load() async {
    try {
      final res = await http.get(inboxEndpoint, headers: authGetHeaders(widget.token));
      if (res.statusCode == 401) return widget.onLogout();
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      final rawList = (body['conversations'] as List? ?? [])
          .whereType<Map<String, dynamic>>()
          .toList();
      final items = rawList.map(ConversationSummary.fromJson).toList();
      unawaited(_saveInboxCache(rawList));
      if (mounted) setState(() { _convs = items; _loading = false; _isOffline = false; });
    } catch (_) {
      if (mounted) setState(() { _loading = false; _isOffline = true; });
    }
  }

  static const _secureStorage = FlutterSecureStorage();

  Future<void> _saveInboxCache(List<dynamic> raw) async {
    try {
      await _secureStorage.write(key: 'neat_inbox_cache', value: jsonEncode(raw));
    } catch (_) {}
  }

  /// Refetches the inbox when something in it actually changed.
  ///
  /// Every event used to trigger a reload, and "someone is typing" fires
  /// repeatedly while a person types — so one chatty conversation could keep
  /// the inbox fetching continuously for a dot that the next refresh would
  /// have carried anyway. Everything else still refreshes, coalesced so a
  /// burst (a message plus its read receipt, say) costs one request.
  void _onRealtimeEvent(RealtimeEvent event) {
    if (event.type == 'typing') return;
    _inboxRefreshDebounce?.cancel();
    _inboxRefreshDebounce = Timer(const Duration(milliseconds: 250), () {
      if (mounted) _load();
    });
  }

  Future<void> _loadInboxCache() async {
    try {
      final raw = await _secureStorage.read(key: 'neat_inbox_cache');
      if (raw == null || !mounted) return;
      final list = (jsonDecode(raw) as List).whereType<Map<String, dynamic>>().toList();
      final items = list.map(ConversationSummary.fromJson).toList();
      if (!mounted || items.isEmpty) return;
      setState(() { _convs = items; _loading = false; });
    } catch (_) {}
  }

  Future<void> _open(ConversationSummary s) async {
    // Close any open trash reveal before navigating into a conversation.
    if (_openSwipeId.value != null) _openSwipeId.value = null;
    await Navigator.of(context).push(PageRouteBuilder<void>(
      opaque: false, // allows previous route to show through during swipe-back
      pageBuilder: (ctx, anim, secAnim) => ConversationPage(
        token: widget.token,
        currentUsername: widget.currentUsername,
        currentAvatarUrl: widget.currentAvatarUrl,
        conversationId: s.id,
        otherUsername: s.otherUser,
        otherFullName: s.otherFullName,
        otherAvatarUrl: s.otherAvatarUrl,
        otherLastActive: s.otherLastActive,
        onLogout: widget.onLogout,
        onOpenPost: widget.onOpenPost,
        onOpenUserProfile: widget.onOpenUserProfile,
        realtime: widget.realtime,
      ),
      transitionsBuilder: (ctx, animation, secAnim, child) => SlideTransition(
        position: Tween(begin: const Offset(1, 0), end: Offset.zero)
            .animate(CurvedAnimation(parent: animation, curve: Curves.easeInOut)),
        child: child,
      ),
    ));
    if (mounted) _load();
  }

  Future<void> _deleteConversation(ConversationSummary conv) async {
    setState(() => _convs.removeWhere((c) => c.id == conv.id));
    try {
      final res = await http.delete(
        conversationDeleteEndpoint(conv.id),
        headers: authGetHeaders(widget.token),
      );
      if (res.statusCode != 200 && mounted) _load();
    } catch (_) {
      if (mounted) _load();
    }
  }

  Future<void> _startChatWith(String username) async {
    final u = username.trim().replaceFirst(RegExp(r'^@'), '');
    if (u.isEmpty) return;
    final res = await http.post(
      startConversationEndpoint,
      headers: authJsonHeaders(widget.token),
      body: jsonEncode({'username': u}),
    );
    if (res.statusCode == 401) return widget.onLogout();
    if (res.statusCode != 200 && res.statusCode != 201) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(_extractError(res.body) ?? AppLocalizations.of(context).couldNotStartChat)),
      );
      return;
    }
    final conv = ConversationSummary.fromJson(
      (jsonDecode(res.body) as Map<String, dynamic>)['conversation'] as Map<String, dynamic>,
    );
    if (mounted) await _open(conv);
  }

  Future<void> _compose() async {
    final isLight = Theme.of(context).brightness == Brightness.light;
    final username = await showModalBottomSheet<String>(
      context: context,
      useRootNavigator: true,
      backgroundColor: isLight ? _kBgLgt : _kBgDark,
      isScrollControlled: true,
      shape: sheetShape(radius: 14, isLight: isLight),
      builder: (_) => FractionallySizedBox(
        heightFactor: 0.92,
        child: _NewMessageSheet(
          suggestedUsers: widget.suggestedUsers,
          token: widget.token,
          currentUsername: widget.currentUsername,
        ),
      ),
    );
    if (username == null || username.isEmpty) return;
    await _startChatWith(username);
  }

  @override
  Widget build(BuildContext context) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    final bg = isLight ? _kBgLgt : _kBgDark;
    final q  = _search.text.toLowerCase().trim();
    final nonSelf = _convs.where((c) => c.otherUser != widget.currentUsername).toList();
    final filtered = q.isEmpty
        ? nonSelf
        : nonSelf.where((c) =>
            c.otherUser.toLowerCase().contains(q) ||
            c.otherFullName.toLowerCase().contains(q)).toList();

    return AnimatedBuilder(
      // Both: the controller drives the snap-back, the notifier the drag.
      animation: Listenable.merge([_swipeCtrlInbox, _swipeOffset]),
      builder: (context, child) => Transform.translate(
        offset: Offset(
          _swipeCtrlInbox.isAnimating ? _swipeAnimInbox.value : _swipeOffset.value,
          0,
        ),
        child: child!,
      ),
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        // Right-drag only: left-drags are handled inside each row (trash reveal).
        // This fires for drags starting on non-row areas (search bar, header).
        onHorizontalDragUpdate: (d) {
          if (_swipeCtrlInbox.isAnimating) _swipeCtrlInbox.stop();
          // Clamp to [0, ∞]: leftward drags do nothing at the page level.
          if (d.delta.dx > 0 || _swipeOffset.value > 0) {
            // Close any open trash reveal the moment the page starts sliding.
            if (_openSwipeId.value != null) _openSwipeId.value = null;
            _swipeOffset.value =
                (_swipeOffset.value + d.delta.dx).clamp(0, double.infinity);
          }
        },
        onHorizontalDragEnd: (d) {
          final sw = MediaQuery.sizeOf(context).width;
          final velocity = d.primaryVelocity ?? 0;
          if (_swipeOffset.value > sw * 0.35 || velocity > 400) {
            _leaveInbox();
          } else {
            _snapBackInbox();
          }
        },
        onHorizontalDragCancel: _snapBackInbox,
        child: Scaffold(
      backgroundColor: bg,
      appBar: AppBar(
        backgroundColor: bg,
        elevation: 0,
        scrolledUnderElevation: 0,
        leadingWidth: 44,
        leading: IconButton(
          icon: Icon(
            Icons.arrow_back_ios_new_rounded,
            size: 20,
            color: isLight ? Colors.black : Colors.white,
          ),
          onPressed: () => Navigator.of(context).pop(),
        ),
        titleSpacing: 4,
        title: Text(
          widget.currentUsername,
          style: TextStyle(
            fontWeight: FontWeight.w800,
            fontSize: 22,
            color: isLight ? Colors.black : Colors.white,
          ),
        ),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: IconButton(
              tooltip: AppLocalizations.of(context).newMessage,
              icon: Icon(Icons.edit_square, color: isLight ? Colors.black : Colors.white, size: 26),
              onPressed: _compose,
            ),
          ),
        ],
      ),
      body: RefreshIndicator(
        color: _kBlue,
        onRefresh: _load,
        child: CustomScrollView(
          slivers: [
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
                child: _SearchField(
                  controller: _search,
                  isLight: isLight,
                  onChanged: (_) => setState(() {}),
                ),
              ),
            ),
            if (_isOffline)
              const SliverToBoxAdapter(child: _InboxOfflineBanner()),
            if (q.isEmpty) ...() {
                final activeConvs = _convs
                    .where((c) => c.otherUser != widget.currentUsername && _isActiveNow(c.otherLastActive))
                    .toList();
                if (activeConvs.isEmpty) return const <Widget>[];
                return [
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 10, 0, 6),
                      child: Text(
                        AppLocalizations.of(context).activeNowHeader,
                        style: TextStyle(
                          color: isLight ? Colors.black : Colors.white,
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                  SliverToBoxAdapter(
                    child: SizedBox(
                      height: 90,
                      child: ListView.separated(
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        itemCount: activeConvs.length,
                        separatorBuilder: (_, _) => const SizedBox(width: 18),
                        itemBuilder: (_, i) {
                          final c = activeConvs[i];
                          return _ActiveChip(
                            username: c.otherUser,
                            avatarUrl: c.otherAvatarUrl,
                            isLight: isLight,
                            onTap: () => _open(c),
                          );
                        },
                      ),
                    ),
                  ),
                  SliverToBoxAdapter(
                    child: Divider(height: 1, color: isLight ? _kDivLgt : _kDivDark),
                  ),
                ];
              }(),
            if (_loading)
              const SliverFillRemaining(
                child: Center(child: CircularProgressIndicator(color: _kBlue)),
              )
            else if (filtered.isEmpty)
              SliverFillRemaining(
                child: _EmptyInbox(isLight: isLight, hasSearch: q.isNotEmpty, isOffline: _isOffline),
              )
            else
              SliverList.separated(
                separatorBuilder: (_, i) => Divider(
                  height: 1, indent: 76, color: isLight ? _kDivLgt : _kDivDark,
                ),
                itemCount: filtered.length,
                itemBuilder: (_, i) {
                  final conv = filtered[i];
                  return _SwipeableInboxRow(
                    key: ValueKey(conv.id),
                    summary: conv,
                    currentUsername: widget.currentUsername,
                    isLight: isLight,
                    openSwipeId: _openSwipeId,
                    onTap: () => _open(conv),
                    onDelete: () => _deleteConversation(conv),
                  );
                },
              ),
          ],
        ),
      ),
        ), // Scaffold
      ), // GestureDetector
    ); // AnimatedBuilder
  }
}

// ─── Inbox row ────────────────────────────────────────────────────────────────

class _InboxRow extends StatelessWidget {
  const _InboxRow({
    required this.summary,
    required this.currentUsername,
    required this.isLight,
    required this.onTap,
  });

  final ConversationSummary summary;
  final String currentUsername;
  final bool isLight;
  final VoidCallback onTap;

  String _preview(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final msg = summary.lastMessage;
    final me  = summary.lastSender == currentUsername;
    if (msg.isEmpty) return l10n.tapToStartChat;
    if (msg.startsWith(_kPostPrefix))   return me ? l10n.sentAPostYou  : l10n.sentAPostThem;
    if (_imagePrefixOf(msg) != null)    return me ? l10n.sentAPhotoYou : l10n.sentAPhotoThem;
    if (msg.startsWith(_kGifUrlPrefix)) return me ? l10n.sentAGifYou   : l10n.sentAGifThem;
    if (msg.startsWith(_kVoicePrefix))  return me ? l10n.sentVoiceYou  : l10n.sentVoiceThem;
    if (msg.startsWith(_kReplyPrefix))  return me ? l10n.repliedYou    : l10n.repliedThem;
    return me ? l10n.youPrefix(msg) : msg;
  }

  // Instagram-style "Sent Xh"/"Read Xh" — only meaningful for the last message
  // *you* sent, comparing its time (conversation.updated is bumped exactly
  // when it's created) against the other person's read cursor.
  String _statusLabel(BuildContext context) {
    if (summary.lastSender != currentUsername) return '';
    if (summary.lastMessage.isEmpty) return '';
    final otherRead = summary.otherLastReadAt != null &&
        !summary.otherLastReadAt!.isBefore(summary.updated);
    final l10n = AppLocalizations.of(context);
    return otherRead ? l10n.readLabel : l10n.sentLabel;
  }

  @override
  Widget build(BuildContext context) {
    final l10n      = AppLocalizations.of(context);
    final unread    = summary.unreadCount > 0;
    final name      = summary.otherFullName.isNotEmpty ? summary.otherFullName : summary.otherUser;
    final activeNow = _isActiveNow(summary.otherLastActive);
    final count     = summary.unreadCount;
    final timeStr   = _inboxTime(context, summary.updated);
    final status    = _statusLabel(context);
    final timeLabel = status.isEmpty ? timeStr : '$status $timeStr';

    // Typing takes priority; then 2+ unread → count; else preview · time
    final previewText = summary.isTyping
        ? l10n.typingLabel
        : (unread && count >= 2)
            ? l10n.newMessagesCount(count, timeStr)
            : '${_preview(context)} · $timeLabel';
    final previewColor = summary.isTyping
        ? (isLight ? const Color(0xff3880f4) : const Color(0xff5b9cf6))
        : unread
            ? (isLight ? Colors.black87 : Colors.white)
            : (isLight ? _kSubLgt : _kSubDark);

    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
        child: Row(
          children: [
            // Avatar — active-now dot only, no ring/badge
            Stack(
              clipBehavior: Clip.none,
              children: [
                _avatar(
                  username: summary.otherUser,
                  url: summary.otherAvatarUrl,
                  radius: 28,
                  isLight: isLight,
                  ring: false,
                ),
                if (activeNow)
                  Positioned(
                    right: 0,
                    bottom: 0,
                    child: Container(
                      width: 14,
                      height: 14,
                      decoration: BoxDecoration(
                        color: _kGreen,
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: isLight ? _kBgLgt : _kBgDark,
                          width: 2,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(width: 12),
            // Name + inline-time preview
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    name,
                    style: TextStyle(
                      color: isLight ? Colors.black : Colors.white,
                      fontWeight: unread ? FontWeight.w700 : FontWeight.w500,
                      fontSize: 15,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    previewText,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: previewColor,
                      fontWeight: unread ? FontWeight.w600 : FontWeight.w400,
                      fontSize: 13.5,
                    ),
                  ),
                ],
              ),
            ),
            // Blue dot for unread
            if (unread) ...[
              const SizedBox(width: 10),
              Container(
                width: 10,
                height: 10,
                decoration: const BoxDecoration(
                  color: _kBlue,
                  shape: BoxShape.circle,
                ),
              ),
            ] else
              const SizedBox(width: 20),
          ],
        ),
      ),
    );
  }
}

// ─── Swipeable inbox row ──────────────────────────────────────────────────────
//
// The delete-reveal gesture uses a Listener (raw pointer events, outside the
// gesture arena) so it never competes with the page-level back-swipe
// GestureDetector. The page-level GD is the only arena participant for
// horizontal drags, so rightward swipes are claimed by it from anywhere on
// screen — exactly the same mechanism as the DM page.
//
// Listener tracks leftward-only motion independently:
//   • right swipe → page GD wins arena, inbox slides back to home ✓
//   • left swipe  → Listener updates _ctrl; arena is irrelevant          ✓
//   • vertical    → _isHorizontal guard ignores it                        ✓

class _SwipeableInboxRow extends StatefulWidget {
  const _SwipeableInboxRow({
    super.key,
    required this.summary,
    required this.currentUsername,
    required this.isLight,
    required this.openSwipeId,
    required this.onTap,
    required this.onDelete,
  });

  final ConversationSummary summary;
  final String currentUsername;
  final bool isLight;
  final ValueNotifier<int?> openSwipeId;
  final VoidCallback onTap;
  final VoidCallback onDelete;

  @override
  State<_SwipeableInboxRow> createState() => _SwipeableInboxRowState();
}

class _SwipeableInboxRowState extends State<_SwipeableInboxRow>
    with SingleTickerProviderStateMixin {
  static const double _actionWidth = 72.0;

  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 200),
  );

  bool _open = false;

  // Raw-pointer drag state for the delete-reveal gesture.
  int?      _ptr;           // active pointer id
  double    _startX = 0;
  double    _startY = 0;
  bool?     _isHorizontal;  // null = undecided
  bool      _isBackSwipe = false; // true once pointer has moved right ≥ 10 px
  int       _lastMs  = 0;
  double    _velPxMs = 0;   // leftward velocity (negative = leftward)

  @override
  void initState() {
    super.initState();
    widget.openSwipeId.addListener(_onGlobalSwipeChange);
  }

  @override
  void dispose() {
    widget.openSwipeId.removeListener(_onGlobalSwipeChange);
    _ctrl.dispose();
    super.dispose();
  }

  void _onGlobalSwipeChange() {
    if (_open && widget.openSwipeId.value != widget.summary.id) {
      _ctrl.animateTo(0.0, curve: Curves.easeOut);
      if (mounted) setState(() => _open = false);
    }
  }

  void _revealDelete() {
    _ctrl.animateTo(1.0, curve: Curves.easeOut);
    widget.openSwipeId.value = widget.summary.id;
    if (!_open) setState(() => _open = true);
  }

  void _closeDelete() {
    _ctrl.animateTo(0.0, curve: Curves.easeOut);
    if (widget.openSwipeId.value == widget.summary.id) {
      widget.openSwipeId.value = null;
    }
    setState(() => _open = false);
  }

  // ── Listener callbacks ──────────────────────────────────────────────────────

  void _onPtrDown(PointerDownEvent e) {
    if (_ptr != null) return; // single-touch only
    _ptr          = e.pointer;
    _startX       = e.localPosition.dx;
    _startY       = e.localPosition.dy;
    _isHorizontal = null;
    _isBackSwipe  = false;
    _lastMs       = e.timeStamp.inMilliseconds;
    _velPxMs      = 0;
    if (_ctrl.isAnimating) _ctrl.stop();
  }

  void _onPtrMove(PointerMoveEvent e) {
    if (e.pointer != _ptr) return;
    // Once the pointer has moved rightward enough to be a back-swipe (the
    // page-level GD is handling it), lock out delete for the rest of this
    // gesture — including if the user reverses direction back left.
    if (_isBackSwipe) return;

    final totalDx = e.localPosition.dx - _startX;
    final totalDy = e.localPosition.dy - _startY;

    // If the net displacement is rightward by ≥ 10 px, this is a back-swipe.
    // Mark it and stop processing so a direction-reversal can't open delete.
    if (totalDx > 10) {
      _isBackSwipe = true;
      return;
    }

    // Direction not yet committed: wait for ≥ 6 px of movement.
    if (_isHorizontal == null) {
      if (totalDx.abs() < 6 && totalDy.abs() < 6) return;
      _isHorizontal = totalDx.abs() > totalDy.abs();
    }

    // Only leftward horizontal motion triggers delete reveal.
    if (!_isHorizontal! || e.delta.dx >= 0) return;

    // Velocity tracking (px/ms, negative = leftward).
    final ms = e.timeStamp.inMilliseconds;
    final dt = ms - _lastMs;
    if (dt > 0) _velPxMs = e.delta.dx / dt;
    _lastMs = ms;

    // Drive the animation directly — no setState needed.
    _ctrl.value = (_ctrl.value + (-e.delta.dx / _actionWidth)).clamp(0.0, 1.0);
  }

  void _onPtrUp(PointerUpEvent e) {
    if (e.pointer != _ptr) return;
    _ptr         = null;
    _isBackSwipe = false;
    if (_isHorizontal != true) return; // tap, vertical scroll, or back-swipe
    // Snap open if dragged past 40 % or flicked leftward fast enough.
    if (_ctrl.value > 0.4 || _velPxMs < -0.3) {
      _revealDelete();
    } else {
      _closeDelete();
    }
    _isHorizontal = null;
  }

  void _onPtrCancel(PointerCancelEvent e) {
    if (e.pointer != _ptr) return;
    _ptr          = null;
    _isHorizontal = null;
    _isBackSwipe  = false;
    if (_ctrl.value > 0) _closeDelete();
  }

  @override
  Widget build(BuildContext context) {
    final bg = widget.isLight ? _kBgLgt : _kBgDark;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      // Long-press closes an open trash action without tapping the red button.
      onLongPress: _open ? _closeDelete : null,
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown:   _onPtrDown,
        onPointerMove:   _onPtrMove,
        onPointerUp:     _onPtrUp,
        onPointerCancel: _onPtrCancel,
        child: Stack(
          clipBehavior: Clip.hardEdge,
          children: [
            Positioned(
              top: 0, bottom: 0, right: 0, width: _actionWidth,
              child: GestureDetector(
                onTap: widget.onDelete,
                child: Container(
                  color: Colors.red,
                  alignment: Alignment.center,
                  child: const Icon(Icons.delete_outline, color: Colors.white, size: 26),
                ),
              ),
            ),
            AnimatedBuilder(
              animation: _ctrl,
              builder: (ctx, child) => Transform.translate(
                offset: Offset(-_ctrl.value * _actionWidth, 0),
                child: ColoredBox(
                  color: bg,
                  child: _InboxRow(
                    summary: widget.summary,
                    currentUsername: widget.currentUsername,
                    isLight: widget.isLight,
                    onTap: _open ? _closeDelete : widget.onTap,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ─── Quick-start chip ─────────────────────────────────────────────────────────

class _ActiveChip extends StatelessWidget {
  const _ActiveChip({required this.username, required this.avatarUrl, required this.isLight, required this.onTap});
  final String username;
  final String avatarUrl;
  final bool isLight;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: SizedBox(
        width: 62,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Stack(
              clipBehavior: Clip.none,
              children: [
                _avatar(username: username, url: avatarUrl, radius: 26, isLight: isLight),
                Positioned(
                  right: 1,
                  bottom: 1,
                  child: Container(
                    width: 13,
                    height: 13,
                    decoration: BoxDecoration(
                      color: const Color(0xff4cd964),
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: isLight ? Colors.white : Colors.black,
                        width: 2,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 5),
            Text(
              username,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                color: isLight ? Colors.black : Colors.white,
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _QuickChip extends StatelessWidget {
  const _QuickChip({required this.user, required this.isLight, required this.onTap});
  final UserProfile user;
  final bool isLight;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: SizedBox(
        width: 62,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            _avatar(username: user.username, url: user.avatarUrl, radius: 26, isLight: isLight),
            const SizedBox(height: 5),
            Text(
              user.username,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                color: isLight ? Colors.black : Colors.white,
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ─── Search field ─────────────────────────────────────────────────────────────

class _SearchField extends StatelessWidget {
  const _SearchField({required this.controller, required this.isLight, required this.onChanged});
  final TextEditingController controller;
  final bool isLight;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 40,
      decoration: BoxDecoration(
        color: isLight ? const Color(0xfff4f6f8) : const Color(0xff141414),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: isLight ? const Color(0xffe8eaed) : const Color(0xff2a2a2a)),
      ),
      child: TextField(
        controller: controller,
        onChanged: onChanged,
        style: TextStyle(color: isLight ? Colors.black : Colors.white, fontSize: 15),
        cursorColor: _kBlue,
        decoration: InputDecoration(
          hintText: AppLocalizations.of(context).navSearch,
          hintStyle: TextStyle(color: isLight ? _kSubLgt : _kSubDark, fontSize: 15),
          prefixIcon: Icon(Icons.search_rounded, color: isLight ? _kSubLgt : _kSubDark, size: 19),
          contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 10),
          border: InputBorder.none,
        ),
      ),
    );
  }
}

// ─── New message sheet ────────────────────────────────────────────────────────

class _NewMessageSheet extends StatefulWidget {
  const _NewMessageSheet({
    required this.suggestedUsers,
    required this.token,
    required this.currentUsername,
  });
  final List<UserProfile> suggestedUsers;
  final String token;
  final String currentUsername;

  @override
  State<_NewMessageSheet> createState() => _NewMessageSheetState();
}

class _NewMessageSheetState extends State<_NewMessageSheet> {
  final _ctrl = TextEditingController();
  Timer? _debounce;
  String _query = '';
  List<UserProfile> _remote = [];
  bool _loading = false;

  @override
  void dispose() {
    _debounce?.cancel();
    _ctrl.dispose();
    super.dispose();
  }

  void _onChanged(String value) {
    final query = value.trim();
    _debounce?.cancel();
    setState(() {
      _query = query;
      if (query.isEmpty) {
        _remote = [];
        _loading = false;
      } else {
        _loading = true;
      }
    });
    if (query.isEmpty) return;
    // Short enough to feel live, long enough not to fire a request per
    // keystroke. Matches already-known people show instantly meanwhile.
    _debounce = Timer(const Duration(milliseconds: 250), () => _search(query));
  }

  Future<void> _search(String query) async {
    try {
      final res = await http.get(
        searchUsersEndpoint(query),
        headers: authGetHeaders(widget.token),
      );
      // A slower earlier request must not overwrite a newer query's results.
      if (!mounted || _query != query) return;
      if (res.statusCode != 200) {
        setState(() => _loading = false);
        return;
      }
      final decoded = jsonDecode(res.body) as Map<String, dynamic>;
      final users = (decoded['users'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(UserProfile.fromJson)
          .toList();
      setState(() {
        _remote = users;
        _loading = false;
      });
    } catch (_) {
      if (mounted && _query == query) setState(() => _loading = false);
    }
  }

  /// People already known to the client first — they appear the instant a
  /// character is typed — then whatever the server turns up, minus duplicates
  /// and minus yourself.
  List<UserProfile> get _results {
    if (_query.isEmpty) return widget.suggestedUsers;
    final query = _query.toLowerCase();
    final me = widget.currentUsername.toLowerCase();
    final local = widget.suggestedUsers.where((u) {
      // Yourself is never a search result — you can't message yourself, and
      // the exclusion has to happen here too, not only on the remote leg.
      if (u.username.toLowerCase() == me) return false;
      return u.username.toLowerCase().contains(query) ||
          u.fullName.toLowerCase().contains(query);
    }).toList();
    final seen = {me, ...local.map((u) => u.username.toLowerCase())};
    return [
      ...local,
      ..._remote.where((u) => seen.add(u.username.toLowerCase())),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final isLight  = Theme.of(context).brightness == Brightness.light;
    final textClr  = isLight ? Colors.black : Colors.white;
    final subClr   = isLight ? _kSubLgt : _kSubDark;
    final divClr   = isLight ? _kDivLgt : _kDivDark;
    final results  = _results;

    return SafeArea(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Center(
            child: Container(
              margin: const EdgeInsets.only(top: 10, bottom: 14),
              width: 36, height: 4,
              decoration: BoxDecoration(
                color: isLight ? const Color(0xffd0d0d0) : const Color(0xff444444),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Stack(
              alignment: Alignment.center,
              children: [
                Text(AppLocalizations.of(context).newMessage, style: TextStyle(color: textClr, fontWeight: FontWeight.w700, fontSize: 16)),
                Align(
                  alignment: Alignment.centerRight,
                  child: GestureDetector(
                    onTap: () => Navigator.of(context).pop(),
                    child: Icon(Icons.close_rounded, color: textClr, size: 24),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          Divider(height: 1, color: divClr),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
            child: Row(
              children: [
                Text(AppLocalizations.of(context).toLabel, style: TextStyle(color: textClr, fontWeight: FontWeight.w700, fontSize: 16)),
                Expanded(
                  child: TextField(
                    controller: _ctrl,
                    autofocus: true,
                    onSubmitted: (_) {
                      final u = _ctrl.text.trim();
                      if (u.isNotEmpty) Navigator.of(context).pop(u);
                    },
                    onChanged: _onChanged,
                    style: TextStyle(color: textClr, fontSize: 16),
                    cursorColor: _kBlue,
                    decoration: InputDecoration(
                      hintText: '${AppLocalizations.of(context).navSearch}...',
                      hintStyle: TextStyle(color: subClr, fontSize: 16),
                      border: InputBorder.none,
                      contentPadding: EdgeInsets.zero,
                      isDense: true,
                    ),
                  ),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: divClr),
          if (_query.isEmpty && widget.suggestedUsers.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
              child: Text(AppLocalizations.of(context).suggested, style: TextStyle(color: textClr, fontWeight: FontWeight.w700, fontSize: 15)),
            ),
          if (_query.isNotEmpty && results.isEmpty)
            Expanded(
              child: Center(
                child: _loading
                    ? const CircularProgressIndicator(strokeWidth: 2)
                    : Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 32),
                        child: Text(
                          AppLocalizations.of(context).noResultsFor(_query),
                          textAlign: TextAlign.center,
                          style: TextStyle(color: subClr, fontSize: 15, height: 1.4),
                        ),
                      ),
              ),
            )
          else
          Expanded(
            child: ListView.builder(
              itemCount: results.length,
              itemBuilder: (_, i) {
                final u = results[i];
                return ListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
                  leading: _avatar(username: u.username, url: u.avatarUrl, radius: 22, isLight: isLight),
                  title: Text(
                    u.fullName.isNotEmpty ? u.fullName : u.username,
                    style: TextStyle(color: textClr, fontWeight: FontWeight.w600, fontSize: 15),
                  ),
                  subtitle: Text('@${u.username}', style: TextStyle(color: subClr, fontSize: 13)),
                  onTap: () => Navigator.of(context).pop(u.username),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

// ─── Empty inbox ──────────────────────────────────────────────────────────────

class _EmptyInbox extends StatelessWidget {
  const _EmptyInbox({required this.isLight, required this.hasSearch, this.isOffline = false});
  final bool isLight;
  final bool hasSearch;
  final bool isOffline;

  @override
  Widget build(BuildContext context) {
    final IconData icon;
    final String title;
    final String subtitle;

    final l10n = AppLocalizations.of(context);
    if (isOffline && !hasSearch) {
      icon = Icons.wifi_off_rounded;
      title = l10n.noConnectionTitle;
      subtitle = l10n.noConnectionSubtitle;
    } else if (hasSearch) {
      icon = Icons.search_off_rounded;
      title = l10n.noResultsTitle;
      subtitle = l10n.noResultsSubtitle;
    } else {
      icon = Icons.chat_bubble_outline_rounded;
      title = l10n.yourMessagesTitle;
      subtitle = l10n.yourMessagesSubtitle;
    }

    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 40),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              icon,
              size: 60,
              color: isLight ? const Color(0xffbdbdbd) : const Color(0xff444444),
            ),
            const SizedBox(height: 14),
            Text(
              title,
              style: TextStyle(
                color: isLight ? Colors.black : Colors.white,
                fontSize: 20,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              subtitle,
              textAlign: TextAlign.center,
              style: TextStyle(color: isLight ? _kSubLgt : _kSubDark, fontSize: 14),
            ),
          ],
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// ConversationPage
// ─────────────────────────────────────────────────────────────────────────────

class ConversationPage extends StatefulWidget {
  const ConversationPage({
    super.key,
    required this.token,
    required this.currentUsername,
    required this.currentAvatarUrl,
    required this.conversationId,
    required this.otherUsername,
    required this.otherFullName,
    required this.otherAvatarUrl,
    required this.onLogout,
    this.otherLastActive,
    this.onOpenPost,
    this.onOpenUserProfile,
    this.realtime,
  });

  final String token;
  final String currentUsername;
  final String currentAvatarUrl;
  final int conversationId;
  final String otherUsername;
  final String otherFullName;
  final String otherAvatarUrl;
  final DateTime? otherLastActive;
  final Future<void> Function() onLogout;
  final void Function(String author, int postId)? onOpenPost;
  final ValueChanged<String>? onOpenUserProfile;
  // Native only — see realtime_service.dart. Null on web, where this screen
  // keeps its original polling behavior untouched.
  final RealtimeService? realtime;

  @override
  State<ConversationPage> createState() => _ConversationPageState();
}

class _ConversationPageState extends State<ConversationPage>
    with TickerProviderStateMixin {
  final _composer = TextEditingController();
  final _scroll   = ScrollController();
  /// Whether the server said there are messages before the ones we hold.
  bool _hasOlder = false;
  bool _loadingOlder = false;
  List<MessageItem> _messages = [];
  bool _loading = true;
  bool _sending = false;
  MessageItem? _replyTo;
  Timer? _presenceTimer;
  Timer? _typingPollTimer;
  Timer? _typingSignalDebounce;
  bool _iTyping = false;
  DateTime? _otherLastActive;
  bool _otherTyping = false;
  bool _blocked = false;
  bool _unavailable = false;
  bool _isOffline = false;
  DateTime? _otherLastReadAt;
  final _messageKeys = <int, GlobalKey>{};
  MessageItem? _editingMessage;
  // Stamped on every optimistic local edit (react/edit/delete) so an in-flight
  // _poll() that started before the mutation can tell its response is stale
  // and skip clobbering the fresher local state — without this, a poll that
  // raced a reaction/edit/delete could revert it until the next cycle.
  DateTime? _lastLocalMutationAt;
  // Tracks message edits that have been applied locally but whose PATCH hasn't
  // completed yet. The poll substitutes the pending version for any message id
  // found here, so a slow PATCH can't be clobbered by a concurrent poll.
  final _pendingEdits = <int, MessageItem>{};
  StreamSubscription<RealtimeEvent>? _realtimeSub;
  // Scroll-to-bottom button — shown when scrolled more than 200 px up from the
  // newest message. Incoming messages from the other person increment the badge
  // instead of auto-scrolling.
  bool _showScrollDown   = false;
  int  _unreadScrollCount = 0;

  // Slide-to-reveal timestamps
  double _slideOffset = 0;
  double _slideAnimStart = 0;
  double _ptrStartX = 0;
  double _ptrStartY = 0;
  bool _hTracking = false;
  bool _vTracking = false;
  late final AnimationController _slideCtrl;
  // Full-screen swipe-back gesture state
  /// See _MessagesPageState._swipeOffset — same reasoning, same gesture.
  final ValueNotifier<double> _swipeOffset = ValueNotifier<double>(0);
  late Animation<double> _swipeAnim;
  late final AnimationController _swipeCtrl;

  Future<void> _react(int msgId, String emoji) async {
    final index = _messages.indexWhere((m) => m.id == msgId);
    if (index == -1) return;
    final previous = _messages[index];
    final wasSet = previous.reactionFor(widget.currentUsername) == emoji;
    final optimisticReactions = {
      for (final entry in previous.reactions.entries)
        entry.key: entry.value.where((u) => u != widget.currentUsername).toList(),
    }..removeWhere((_, users) => users.isEmpty);
    if (!wasSet) {
      optimisticReactions.putIfAbsent(emoji, () => []).add(widget.currentUsername);
    }
    _lastLocalMutationAt = DateTime.now();
    setState(() {
      _messages[index] = MessageItem(
        id: previous.id, sender: previous.sender, text: previous.text,
        created: previous.created, reactions: optimisticReactions,
      );
    });
    try {
      final res = await http.post(
        messageReactEndpoint(widget.conversationId, msgId),
        headers: authJsonHeaders(widget.token),
        body: jsonEncode({'emoji': emoji}),
      );
      if (res.statusCode == 200 && mounted) {
        final body = jsonDecode(res.body) as Map<String, dynamic>;
        final updated = MessageItem.fromJson(body['message'] as Map<String, dynamic>);
        final idx = _messages.indexWhere((m) => m.id == msgId);
        if (idx != -1) setState(() => _messages[idx] = updated);
      } else if (mounted) {
        final idx = _messages.indexWhere((m) => m.id == msgId);
        if (idx != -1) setState(() => _messages[idx] = previous);
      }
    } catch (_) {
      if (!mounted) return;
      final idx = _messages.indexWhere((m) => m.id == msgId);
      if (idx != -1) setState(() => _messages[idx] = previous);
    }
  }

  void _showLongPressSheet(MessageItem msg) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    final mine    = msg.sender == widget.currentUsername;
    final bg      = isLight ? Colors.white : const Color(0xff1c1c1e);
    final divClr  = isLight ? const Color(0xffe5e5ea) : const Color(0xff2c2c2e);
    final fgClr   = isLight ? Colors.black87 : Colors.white;

    showModalBottomSheet(
      context: context,
      useRootNavigator: true,
      backgroundColor: bg,
      shape: sheetShape(radius: 20, isLight: isLight),
      builder: (sheetCtx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              margin: const EdgeInsets.only(top: 10, bottom: 4),
              width: 36, height: 4,
              decoration: BoxDecoration(
                color: isLight ? const Color(0xffC7C7CC) : const Color(0xff48484A),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            // ── Emoji reactions ──────────────────────────────────────
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  for (final emoji in _kQuickEmojis)
                    GestureDetector(
                      onTap: () { Navigator.of(sheetCtx).pop(); _react(msg.id, emoji); },
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 120),
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: msg.reactionFor(widget.currentUsername) == emoji
                              ? const Color(0xff3880f4).withValues(alpha: 0.15)
                              : Colors.transparent,
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: Text(emoji, style: const TextStyle(fontSize: 28)),
                      ),
                    ),
                  // + button → full emoji picker
                  GestureDetector(
                    onTap: () {
                      Navigator.of(sheetCtx).pop();
                      showModalBottomSheet(
                        context: context,
                        useRootNavigator: true,
                        backgroundColor: const Color(0xff1c1c1e),
                        // Always dark regardless of theme, so the border is
                        // unconditional too — no isLight to check here.
                        shape: sheetShape(radius: 20, isLight: false),
                        isScrollControlled: true,
                        builder: (_) => DraggableScrollableSheet(
                          expand: false,
                          initialChildSize: 0.5,
                          minChildSize: 0.3,
                          maxChildSize: 0.85,
                          builder: (_, ctrl) => _FullEmojiPicker(
                            scrollController: ctrl,
                            onSelect: (emoji) { Navigator.of(context).pop(); _react(msg.id, emoji); },
                          ),
                        ),
                      );
                    },
                    child: Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: isLight ? const Color(0xfff2f2f7) : const Color(0xff2c2c2e),
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Icon(Icons.add_rounded, size: 28,
                          color: isLight ? const Color(0xff3c3c43) : const Color(0xffaeaeb2)),
                    ),
                  ),
                ],
              ),
            ),
            Divider(color: divClr, height: 1),
            // ── Actions ───────────────────────────────────────────────
            ListTile(
              leading: Icon(Icons.reply_rounded, color: fgClr),
              title: Text(AppLocalizations.of(context).reply, style: TextStyle(color: fgClr)),
              onTap: () { Navigator.of(sheetCtx).pop(); _setReplyTo(msg); },
            ),
            if (!msg.isTemporaryPhoto &&
                (msg.mediaUrl.isNotEmpty || _imagePrefixOf(msg.text) != null))
              ListTile(
                leading: Icon(Icons.download_rounded, color: fgClr),
                title: Text(AppLocalizations.of(context).saveLabel, style: TextStyle(color: fgClr)),
                onTap: () { Navigator.of(sheetCtx).pop(); _saveMessageImage(msg); },
              ),
            if (_copyableText(msg) != null)
              ListTile(
                leading: Icon(Icons.copy_rounded, color: fgClr),
                title: Text(AppLocalizations.of(context).copy, style: TextStyle(color: fgClr)),
                onTap: () { Navigator.of(sheetCtx).pop(); _copyMessage(msg); },
              ),
            // A temporary photo has no text to edit — its bubble is empty by
            // design — so "Edit" there would turn the picture into a sentence.
            if (mine && !msg.isTemporaryPhoto && _isPlainText(msg.text))
              ListTile(
                leading: Icon(Icons.edit_outlined, color: fgClr),
                title: Text(AppLocalizations.of(context).edit, style: TextStyle(color: fgClr)),
                onTap: () { Navigator.of(sheetCtx).pop(); _startEdit(msg); },
              ),
            if (mine)
              ListTile(
                leading: const Icon(Icons.delete_outline, color: Color(0xfff66c6c)),
                title: Text(AppLocalizations.of(context).deleteMessage, style: const TextStyle(color: Color(0xfff66c6c))),
                onTap: () async { Navigator.of(sheetCtx).pop(); await _deleteMessage(msg); },
              ),
            ListTile(
              leading: Icon(Icons.flag_outlined, color: fgClr),
              title: Text(AppLocalizations.of(context).report, style: TextStyle(color: fgClr)),
              onTap: () {
                Navigator.of(sheetCtx).pop();
                showReportMessageSheet(
                  context,
                  conversationId: widget.conversationId,
                  messageId: msg.id,
                  token: widget.token,
                );
              },
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  void _showReactionSheet(MessageItem msg) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    final bg      = isLight ? Colors.white : const Color(0xff1c1c1e);
    final textClr = isLight ? Colors.black87 : Colors.white;
    final subClr  = isLight ? const Color(0xff8e8e93) : const Color(0xff8e8e93);
    final l10n    = AppLocalizations.of(context);

    // Flatten to (emoji, username) pairs in emoji-group order.
    final rows = <(String emoji, String username)>[
      for (final entry in msg.reactions.entries)
        for (final u in entry.value) (entry.key, u),
    ];
    if (rows.isEmpty) return;

    showModalBottomSheet(
      context: context,
      useRootNavigator: true,
      backgroundColor: bg,
      shape: sheetShape(radius: 20, isLight: isLight),
      builder: (sheetCtx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              margin: const EdgeInsets.only(top: 10, bottom: 8),
              width: 36, height: 4,
              decoration: BoxDecoration(
                color: isLight ? const Color(0xffC7C7CC) : const Color(0xff48484A),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            Text(l10n.reactionsTitle,
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: textClr)),
            const SizedBox(height: 6),
            for (final row in rows)
              ListTile(
                contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                leading: _avatar(
                  username: row.$2,
                  url: row.$2 == widget.otherUsername
                      ? widget.otherAvatarUrl
                      : widget.currentAvatarUrl,
                  radius: 20,
                  isLight: isLight,
                ),
                title: Text(row.$2,
                    style: TextStyle(fontWeight: FontWeight.w600, color: textClr)),
                subtitle: row.$2 == widget.currentUsername
                    ? Text(l10n.tapToRemoveReaction,
                        style: TextStyle(fontSize: 12, color: subClr))
                    : null,
                trailing: Text(row.$1, style: const TextStyle(fontSize: 22)),
                onTap: row.$2 == widget.currentUsername
                    ? () { Navigator.of(sheetCtx).pop(); _react(msg.id, row.$1); }
                    : null,
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  Future<void> _deleteMessage(MessageItem msg) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(AppLocalizations.of(context).deleteMessageTitle),
        content: Text(AppLocalizations.of(context).cantBeUndone),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(AppLocalizations.of(context).cancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(AppLocalizations.of(context).delete, style: const TextStyle(color: Color(0xfff66c6c))),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    final previous = _messages;
    _lastLocalMutationAt = DateTime.now();
    setState(() => _messages = _messages.where((m) => m.id != msg.id).toList());
    try {
      final res = await http.delete(
        messageDeleteEndpoint(widget.conversationId, msg.id),
        headers: authJsonHeaders(widget.token),
      );
      if (res.statusCode != 200) {
        if (mounted) setState(() => _messages = previous);
        return;
      }
      _saveCache(_messages);
    } catch (_) {
      if (mounted) setState(() => _messages = previous);
    }
  }

  // ── Local message cache ───────────────────────────────────────────────────

  Future<File> get _cacheFile async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}/neat_conv_${widget.conversationId}.json');
  }

  Future<void> _saveCache(List<MessageItem> msgs) async {
    try {
      final file = await _cacheFile;
      final data = msgs.map((m) => {
        'id': m.id,
        'sender': m.sender,
        'text': m.text,
        'created': m.created.toIso8601String(),
        'reactions': m.reactions,
      }).toList();
      await file.writeAsString(jsonEncode(data));
    } catch (_) {}
  }

  /// Starts downloading the photos in [msgs] before their bubbles ask for them.
  ///
  /// Newest first, because that is where a chat opens and what the reader sees
  /// while scrolling up. Temporary photos are excluded on purpose: fetching one
  /// spends a viewing, and prefetching would burn it before anybody looked.
  /// Finds out which shared posts in [msgs] have since been deleted.
  ///
  /// The card holds a snapshot, so it cannot tell on its own — one request
  /// covers the whole thread, and the answer never changes back.
  void _checkSharedPosts(List<MessageItem> msgs) {
    final ids = <int>[];
    for (final m in msgs) {
      if (!m.text.startsWith(_kPostPrefix)) continue;
      final data = _parsePost(m.text);
      final id = (data?['id'] as num?)?.toInt() ?? 0;
      if (id > 0) ids.add(id);
    }
    if (ids.isEmpty) return;
    unawaited(DeletedPosts.check(token: widget.token, postIds: ids));
  }

  void _prefetchMedia(List<MessageItem> msgs) {
    final ids = msgs.reversed
        .where((m) => m.id > 0 && !m.isTemporaryPhoto)
        .where((m) => m.text.startsWith(_kImagePrefix))
        .map((m) => m.id);
    DmMedia.prefetch(
      token: widget.token,
      conversationId: widget.conversationId,
      messageIds: ids,
    );
  }

  Future<void> _loadCache() async {
    try {
      final file = await _cacheFile;
      if (!await file.exists()) return;
      final data = jsonDecode(await file.readAsString()) as List;
      final msgs = data.whereType<Map<String, dynamic>>().map(MessageItem.fromJson).toList();
      if (!mounted || msgs.isEmpty) return;
      setState(() { _messages = msgs; _loading = false; });
      _prefetchMedia(msgs);
      _checkSharedPosts(msgs);
      _scrollToBottom(jump: true);
    } catch (_) {}
  }

  static String _msgTime(DateTime t) =>
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  void _animateSlideBack() {
    if (_slideOffset == 0) return;
    _slideAnimStart = _slideOffset;
    _slideCtrl.reset();
    _slideCtrl.forward();
  }

  void _onSlideAnim() {
    if (!mounted) return;
    final t = CurvedAnimation(parent: _slideCtrl, curve: Curves.easeOut).value;
    setState(() => _slideOffset = _slideAnimStart * (1 - t));
  }

  @override
  void initState() {
    super.initState();
    _slideCtrl = AnimationController(vsync: this, duration: const Duration(milliseconds: 200));
    _slideCtrl.addListener(_onSlideAnim);
    _swipeCtrl = AnimationController(vsync: this, duration: const Duration(milliseconds: 220));
    _swipeAnim = AlwaysStoppedAnimation(0);
    _otherLastActive = widget.otherLastActive;
    _loadCache();
    _load(initial: true);
    _scroll.addListener(_onScroll);
    if (kIsWeb) {
      _pingPresence();
      _presenceTimer   = Timer.periodic(const Duration(seconds: 30), (_) => _pingPresence());
      // Polls messages/reactions/typing/read-receipts while this conversation
      // is open. There's no push channel on web, so this interval is the
      // whole "how fast does the other person's reaction/edit/delete show
      // up" budget — kept short (not 3s) so reactions feel closer to instant.
      _typingPollTimer = Timer.periodic(const Duration(seconds: 2),  (_) => _poll());
    } else {
      // Native: messages/reactions/edits/deletes/typing/read-receipts/presence
      // all arrive live over RealtimeService instead. Presence is
      // connection-driven (no heartbeat needed). The slow timer below is
      // purely a safety net in case a push event is ever missed.
      _realtimeSub = widget.realtime?.events.listen(_handleRealtimeEvent);
      _typingPollTimer = Timer.periodic(const Duration(seconds: 25), (_) => _poll());
    }
    _composer.addListener(_onComposerChanged);
  }

  @override
  void dispose() {
    _swipeCtrl.dispose();
    _swipeOffset.dispose();
    _slideCtrl.dispose();
    _presenceTimer?.cancel();
    _typingPollTimer?.cancel();
    _typingSignalDebounce?.cancel();
    _realtimeSub?.cancel();
    _composer.removeListener(_onComposerChanged);
    if (_iTyping) _sendTypingSignal(false);
    _composer.dispose();
    _scroll.removeListener(_onScroll);
    _scroll.dispose();
    super.dispose();
  }

  void _snapBack() {
    _swipeAnim = Tween<double>(begin: _swipeOffset.value, end: 0)
        .animate(CurvedAnimation(parent: _swipeCtrl, curve: Curves.easeOut));
    _swipeCtrl.duration = const Duration(milliseconds: 220);
    _swipeCtrl.reset();
    _swipeCtrl.forward().whenComplete(() {
      if (mounted) _swipeOffset.value = 0;
    });
  }

  /// Leaves the conversation. See _leaveInbox — same reasoning: the route
  /// already animates itself out, so animating the page here as well played
  /// the exit twice.
  void _flyOut() {
    // Offset left where the finger released it; the route transition adds to
    // it, so the page keeps moving instead of snapping back to centre first.
    _swipeCtrl.stop();
    Navigator.of(context).pop();
  }

  void _handleRealtimeEvent(RealtimeEvent e) {
    if (!mounted) return;
    final payload = e.payload;
    switch (e.type) {
      case 'resynced':
        _poll();
        return;
      case 'message.new':
      case 'message.edited':
      case 'message.reaction':
        if (payload['conversation_id'] != widget.conversationId) return;
        final raw = payload['message'];
        if (raw is! Map) return;
        final msg = MessageItem.fromJson(raw.cast<String, dynamic>());
        setState(() {
          final idx = _messages.indexWhere((m) => m.id == msg.id);
          if (idx != -1) {
            _messages[idx] = msg;
          } else {
            // _sendRaw() never rewrites its optimistic (negative-id) entry's
            // id once the REST send confirms — it relies on this event (or
            // the safety-net poll) to reconcile it, matched by sender+text,
            // same as _poll()'s merge. Without this, our own just-sent
            // message would show up twice until the next safety-net poll.
            final optimisticIdx = _messages.indexWhere(
              (m) => m.id < 0 && m.sender == msg.sender && m.text == msg.text,
            );
            if (optimisticIdx != -1) {
              _messages[optimisticIdx] = msg;
            } else {
              _messages = [..._messages, msg]..sort((a, b) => a.created.compareTo(b.created));
            }
          }
        });
        _saveCache(_messages);
        if (e.type == 'message.new' && msg.sender != widget.currentUsername) {
          widget.realtime?.send({'action': 'mark_read', 'conversation_id': widget.conversationId});
          // Don't auto-scroll — show the badge on the scroll-down button instead.
          if (_showScrollDown) setState(() => _unreadScrollCount++);
        }
        return;
      case 'message.deleted':
        if (payload['conversation_id'] != widget.conversationId) return;
        final id = int.tryParse(payload['message_id']?.toString() ?? '');
        if (id == null) return;
        setState(() => _messages = _messages.where((m) => m.id != id).toList());
        _saveCache(_messages);
        return;
      case 'typing':
        if (payload['conversation_id'] != widget.conversationId) return;
        final typing = payload['typing'] == true;
        if (typing != _otherTyping) {
          setState(() => _otherTyping = typing);
        }
        return;
      case 'read_receipt':
        if (payload['conversation_id'] != widget.conversationId) return;
        if (payload['reader']?.toString() != widget.otherUsername) return;
        final readAt = DateTime.tryParse(payload['read_at']?.toString() ?? '')?.toLocal();
        if (readAt != null) setState(() => _otherLastReadAt = readAt);
        return;
      case 'presence':
        if (payload['username']?.toString() != widget.otherUsername) return;
        final lastActive = DateTime.tryParse(payload['last_active']?.toString() ?? '')?.toLocal();
        if (lastActive != null) setState(() => _otherLastActive = lastActive);
        return;
      case 'block':
      case 'unblock':
        if (payload['username']?.toString() != widget.otherUsername) return;
        setState(() => _blocked = e.type == 'block');
        return;
    }
  }

  void _onComposerChanged() {
    final hasText = _composer.text.isNotEmpty;
    if (hasText && !_iTyping) {
      _iTyping = true;
      _sendTypingSignal(true);
    }
    _typingSignalDebounce?.cancel();
    if (hasText) {
      _typingSignalDebounce = Timer(const Duration(seconds: 4), () {
        _iTyping = false;
        _sendTypingSignal(false);
      });
    } else {
      _iTyping = false;
      _sendTypingSignal(false);
    }
  }

  Future<void> _sendTypingSignal(bool typing) async {
    if (!kIsWeb) {
      widget.realtime?.send({
        'action': 'typing',
        'conversation_id': widget.conversationId,
        'typing': typing,
      });
      return;
    }
    try {
      await http.post(
        typingEndpoint(widget.conversationId),
        headers: authJsonHeaders(widget.token),
        body: jsonEncode({'typing': typing}),
      );
    } catch (_) {}
  }

  // Fetches new messages + typing state every 2 seconds.
  Future<void> _poll() async {
    // Snapshot before dispatching — if a react/edit/delete lands locally while
    // this request is in flight, its response reflects a moment before that
    // mutation and must not be allowed to clobber it.
    final requestStartedAt = DateTime.now();
    // Run both requests in parallel.
    final results = await Future.wait([
      http.get(messageConversationEndpoint(widget.conversationId),
          headers: authGetHeaders(widget.token)).catchError((_) => http.Response('', 0)),
      http.get(typingEndpoint(widget.conversationId),
          headers: authGetHeaders(widget.token)).catchError((_) => http.Response('', 0)),
    ]);
    if (!mounted) return;
    final staleAgainstLocalEdit = _lastLocalMutationAt != null &&
        _lastLocalMutationAt!.isAfter(requestStartedAt);

    // ── messages ──────────────────────────────────────────────────────
    final convRes = results[0];
    if (convRes.statusCode == 200 && !staleAgainstLocalEdit) {
      final body = jsonDecode(convRes.body) as Map<String, dynamic>;
      final conv = body['conversation'] as Map<String, dynamic>?;
      final msgs = (body['messages'] as List? ?? [])
          .whereType<Map<String, dynamic>>()
          .map(MessageItem.fromJson)
          .toList();
      final serverIds  = msgs.map((m) => m.id).toSet();
      final serverKeys = msgs.map((m) => '${m.sender}\x00${m.text}').toSet();
      // Unconfirmed optimistic sends (negative ids).
      final localOnly  = _messages
          .where((m) => m.id < 0)
          .where((m) => !serverIds.contains(m.id))
          .where((m) => !serverKeys.contains('${m.sender}\x00${m.text}'))
          .where((m) => DateTime.now().difference(m.created) < const Duration(seconds: 20))
          .toList();
      // Older messages the user loaded by scrolling up (via _loadOlder). The
      // server's latest page doesn't include these — dropping them causes the
      // list to shrink and the scroll position to jump while the user is
      // reading history. Keep them unless the server explicitly returned a
      // delete event for that id (which would show up as absent from serverIds
      // AND absent from _messages at that id on the next deleteEvent handling).
      final olderLoaded = _messages
          .where((m) => m.id > 0 && !serverIds.contains(m.id))
          .toList();
      final merged = _dedup([...olderLoaded, ...msgs, ...localOnly]..sort((a, b) => a.created.compareTo(b.created)));
      // If a PATCH is still in-flight, don't let the stale server text overwrite
      // the optimistic edit — substitute the local version for those messages.
      if (_pendingEdits.isNotEmpty) {
        for (int i = 0; i < merged.length; i++) {
          final pending = _pendingEdits[merged[i].id];
          if (pending != null) merged[i] = pending;
        }
      }
      final lastActive  = DateTime.tryParse(conv?['otherLastActive']?.toString() ?? '')?.toLocal();
      final otherReadAt = DateTime.tryParse(conv?['otherLastReadAt']?.toString() ?? '')?.toLocal();
      setState(() {
        _messages = merged;
        if (lastActive != null)  _otherLastActive  = lastActive;
        if (otherReadAt != null) _otherLastReadAt  = otherReadAt;
        if (conv != null) _blocked = conv['viewerBlockedOther'] == true;
      });
      _saveCache(merged);
      _prefetchMedia(merged);
      _checkSharedPosts(merged);
    }

    // ── typing ────────────────────────────────────────────────────────
    final typRes = results[1];
    if (typRes.statusCode == 200 && mounted) {
      final isTyping = (jsonDecode(typRes.body) as Map<String, dynamic>)['otherIsTyping'] == true;
      if (isTyping != _otherTyping) {
        setState(() => _otherTyping = isTyping);
      }
    }
  }

  Future<void> _pingPresence() async {
    try {
      await http.post(presenceEndpoint, headers: authJsonHeaders(widget.token));
    } catch (_) {}
  }

  void _scrollToBottom({bool jump = false}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scroll.hasClients) return;
      // reverse:true — pixels=0 is the visual bottom (newest messages).
      // Don't auto-scroll if the user has scrolled up to read older messages
      // (more than 400px away from the bottom), unless this is a hard jump
      // (e.g. first load or user sent a message).
      if (!jump && _scroll.position.pixels > 400) return;
      if (jump) {
        _scroll.jumpTo(0);
      } else {
        _scroll.animateTo(0, duration: const Duration(milliseconds: 180), curve: Curves.easeOut);
      }
    });
  }

  Future<void> _load({bool initial = false}) async {
    try {
      final res = await http.get(
        messageConversationEndpoint(widget.conversationId),
        headers: authGetHeaders(widget.token),
      );
      if (res.statusCode == 401) return widget.onLogout();
      if (res.statusCode == 404) {
        if (mounted) setState(() { _loading = false; _unavailable = true; });
        return;
      }
      if (res.statusCode != 200) {
        if (mounted) setState(() => _loading = false);
        return;
      }
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      final conv = body['conversation'] as Map<String, dynamic>?;
      final msgs = (body['messages'] as List? ?? [])
          .whereType<Map<String, dynamic>>()
          .map(MessageItem.fromJson)
          .toList();
      if (!mounted) return;
      // The response is the newest page, not the whole history (a thread of
      // photos was megabytes, and that download was the delay between tapping
      // a notification and seeing what someone said). So "missing from the
      // response" only means "deleted" for messages inside the page: anything
      // older than its first message is simply on a page we didn't ask for,
      // and stays.
      final oldestInPage = msgs.isEmpty ? null : msgs.first.id;
      final serverIds   = msgs.map((m) => m.id).toSet();
      final serverKeys  = msgs.map((m) => '${m.sender}\x00${m.text}').toSet();
      final olderPages  = oldestInPage == null
          ? const <MessageItem>[]
          : _messages.where((m) => m.id > 0 && m.id < oldestInPage).toList();
      // Optimistic (negative-ID) messages the server hasn't echoed back yet.
      // Dropped once it returns a matching sender+text — the send is confirmed
      // and the real message has a positive id — and dropped anyway after a
      // while, since one that never arrives clearly failed to send and would
      // otherwise linger forever as an undeletable phantom.
      final pending = _messages
          .where((m) => m.id < 0)
          .where((m) => !serverIds.contains(m.id))
          .where((m) => !serverKeys.contains('${m.sender}\x00${m.text}'))
          .where((m) => DateTime.now().difference(m.created) < const Duration(seconds: 20))
          .toList();
      final merged = _dedup([...olderPages, ...msgs, ...pending]
        ..sort((a, b) => a.created.compareTo(b.created)));
      final otherReadAt = DateTime.tryParse(conv?['otherLastReadAt']?.toString() ?? '')?.toLocal();
      setState(() {
        _messages = merged;
        _loading = false;
        // Only the freshest page reports this; loading older pages updates it
        // separately (see _loadOlder).
        if (olderPages.isEmpty) _hasOlder = body['has_more'] == true;
        if (conv != null) _blocked = conv['viewerBlockedOther'] == true;
        if (otherReadAt != null) _otherLastReadAt = otherReadAt;
      });
      _saveCache(merged);
      _prefetchMedia(merged);
      _checkSharedPosts(merged);
      if (initial) _scrollToBottom(jump: true);
    } catch (_) {
      // keep whatever messages are already loaded rather than blanking the screen
      if (mounted) setState(() { _loading = false; _isOffline = true; });
    }
  }

  /// Removes duplicate message IDs from a sorted list.
  ///
  /// GlobalKeys are keyed by message ID — two items with the same ID would map
  /// to the same GlobalKey and crash Flutter with "Multiple widgets used the
  /// same GlobalKey." Call this after every merge+sort to make that impossible.
  List<MessageItem> _dedup(List<MessageItem> list) {
    final seen = <int>{};
    return list.where((m) => seen.add(m.id)).toList();
  }

  /// Fetches the page before the oldest message on screen.
  ///
  /// Free of scroll gymnastics: the list is `reverse: true`, so older messages
  /// are appended at its far end and nothing already visible moves.
  Future<void> _loadOlder() async {
    if (_loadingOlder || !_hasOlder) return;
    final oldest = _messages.where((m) => m.id > 0).fold<int?>(
      null,
      (lowest, m) => lowest == null || m.id < lowest ? m.id : lowest,
    );
    if (oldest == null) return;

    setState(() => _loadingOlder = true);
    try {
      final res = await http.get(
        messageConversationEndpoint(widget.conversationId, before: oldest),
        headers: authGetHeaders(widget.token),
      );
      if (!mounted) return;
      if (res.statusCode != 200) return;
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      final older = (body['messages'] as List? ?? [])
          .whereType<Map<String, dynamic>>()
          .map(MessageItem.fromJson)
          .toList();
      setState(() {
        _messages = _dedup([...older, ..._messages]
          ..sort((a, b) => a.created.compareTo(b.created)));
        _hasOlder = body['has_more'] == true;
      });
      _prefetchMedia(older);
      _checkSharedPosts(older);
    } catch (_) {
      // Leave _hasOlder alone: the page is still there, the network wasn't.
    } finally {
      if (mounted) setState(() => _loadingOlder = false);
    }
  }

  /// Pulls the next page in as the oldest message on screen comes into view,
  /// so scrolling back through a conversation never stops at a wall.
  void _onScroll() {
    if (!_scroll.hasClients) return;
    final position = _scroll.position;
    // Show/hide scroll-down button (reverse:true — pixels=0 is newest/bottom).
    final scrolledUp = position.pixels > 200;
    if (scrolledUp != _showScrollDown || (!scrolledUp && _unreadScrollCount > 0)) {
      setState(() {
        _showScrollDown = scrolledUp;
        if (!scrolledUp) _unreadScrollCount = 0;
      });
    }
    // Load older messages when approaching the top.
    // reverse: true — maxScrollExtent is the far end, which is the top.
    if (_hasOlder && !_loadingOlder && position.pixels > position.maxScrollExtent - 600) {
      _loadOlder();
    }
  }

  Future<void> _sendRaw(
    String text, {
    bool clearInput = false,
    _PhotoMode photoMode = _PhotoMode.keep,
    Uint8List? mediaBytes,
    String mediaKind = 'image',
    String mediaSuffix = '',
  }) async {
    if (text.isEmpty || _sending) return;
    if (clearInput) _composer.clear();

    final temporary = photoMode != _PhotoMode.keep;
    final opt = MessageItem(
      id: -DateTime.now().millisecondsSinceEpoch,
      sender: widget.currentUsername,
      // A temporary photo shows the sender the same thing the server will
      // send back a moment later — the state of the photo, not the photo.
      // Holding the bytes locally would make their own copy outlive it.
      text: temporary ? '' : text,
      created: DateTime.now(),
      photoMode: photoMode.wire,
      opensLeft: photoMode.budget,
    );
    final newList = [..._messages, opt];
    setState(() { _messages = newList; _sending = true; });
    _saveCache(newList);
    _scrollToBottom();

    try {
      // A picture or voice note goes as a binary file part; base64 inside the
      // JSON costs a third more bytes, over the connection least able to carry
      // them. Anything else is still an ordinary JSON body.
      final res = mediaBytes != null
          ? await _sendMediaMultipart(
              bytes: mediaBytes,
              kind: mediaKind,
              suffix: mediaSuffix,
              photoMode: temporary ? photoMode.wire : '',
            )
          : await http.post(
        messageConversationEndpoint(widget.conversationId),
        headers: authJsonHeaders(widget.token),
        body: jsonEncode({
          'text': text,
          // Harmless on a server that predates temporary photos: it ignores
          // the field and the photo is simply kept in the chat.
          if (temporary) 'photo_mode': photoMode.wire,
        }),
      );
      if (res.statusCode == 401) return widget.onLogout();
      if (res.statusCode == 201) {
        // Swap the optimistic entry for the real one, by id.
        //
        // This used to be left to the next poll, which dropped the optimistic
        // copy by matching sender+text against the server's. That match broke
        // the moment media stopped travelling inside `text`: the server now
        // stores the picture as a file and echoes back a bare
        // `__neat_image__:`, which never equals the base64 the optimistic copy
        // holds — so both survived and the photo appeared twice, the second
        // one loading forever because no such message exists on the server.
        try {
          final saved = MessageItem.fromJson(
            jsonDecode(res.body) as Map<String, dynamic>,
          );
          if (mounted) {
            // The bytes are in hand; the server has just named them. Without
            // this the sender downloads their own recording back before they
            // can play it, which is the one fetch nobody should ever need.
            if (mediaBytes != null) DmMedia.remember(saved.id, mediaBytes);
            setState(() {
              final at = _messages.indexWhere((m) => m.id == opt.id);
              if (at >= 0) {
                _messages[at] = saved;
              } else if (!_messages.any((m) => m.id == saved.id)) {
                _messages.add(saved);
              }
            });
            _saveCache(_messages);
          }
        } catch (_) {
          // Unparseable success: drop the placeholder and let the poll bring
          // the real message in, rather than leaving a permanent ghost.
          if (mounted) {
            setState(() => _messages.removeWhere((m) => m.id == opt.id));
          }
        }
      } else {
        if (mounted) {
          setState(() => _messages.removeWhere((m) => m.id == opt.id));
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(AppLocalizations.of(context).messageFailedToSend)),
          );
        }
      }
    } catch (_) {
      if (mounted) setState(() => _messages.removeWhere((m) => m.id == opt.id));
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _sendText() {
    if (_editingMessage != null) {
      _typingSignalDebounce?.cancel();
      _iTyping = false;
      _sendTypingSignal(false);
      return _editMessageSave();
    }
    final text = _composer.text.trim();
    if (text.isEmpty) return Future.value();
    _typingSignalDebounce?.cancel();
    _iTyping = false;
    _sendTypingSignal(false);
    if (_replyTo != null) {
      final msg = _replyTo!;
      _clearReply();
      return _sendRaw(
        '$_kReplyPrefix${jsonEncode({'sender': msg.sender, 'preview': _replyPreview(msg), 'text': text, 'id': msg.id})}',
        clearInput: true,
      );
    }
    return _sendRaw(text, clearInput: true);
  }

  /// Posts a photo or voice note as a binary part rather than base64.
  Future<http.Response> _sendMediaMultipart({
    required Uint8List bytes,
    required String kind,
    required String suffix,
    required String photoMode,
  }) async {
    final request = http.MultipartRequest(
      'POST', messageConversationEndpoint(widget.conversationId),
    )..headers.addAll(authGetHeaders(widget.token));
    request.fields['text'] = '';
    request.fields['media_kind'] = kind;
    if (suffix.isNotEmpty) request.fields['media_suffix'] = suffix;
    if (photoMode.isNotEmpty) request.fields['photo_mode'] = photoMode;
    request.files.add(http.MultipartFile.fromBytes(
      'media', bytes,
      filename: kind == 'voice' ? 'voice.m4a' : 'photo.jpg',
    ));
    final streamed =
        await request.send().timeout(const Duration(seconds: 180));
    return http.Response.fromStream(streamed);
  }

  Future<void> _sendImage(Uint8List bytes, [_PhotoMode mode = _PhotoMode.keep]) =>
      _sendRaw(
        '$_kImagePrefix${base64Encode(bytes)}',
        photoMode: mode,
        mediaBytes: bytes,
      );

  /// Spends one of the recipient's viewings and shows them the picture.
  ///
  /// The bytes exist nowhere on this device until now — this call is what
  /// fetches them, and on the last allowed viewing the server drops them, so
  /// there is nothing to come back to.
  Future<void> _openTemporaryPhoto(MessageItem message) async {
    final l10n = AppLocalizations.of(context);
    try {
      final res = await http.post(
        messageOpenEndpoint(widget.conversationId, message.id),
        headers: authJsonHeaders(widget.token),
      );
      if (res.statusCode == 401) return widget.onLogout();
      if (!mounted) return;
      if (res.statusCode != 200) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(l10n.photoUnavailable)),
        );
        // A refusal is nearly always "already opened", so bring the bubble
        // in line with the server rather than leaving it inviting a tap.
        _replaceMessage(message.copyWith(opensLeft: 0));
        return;
      }
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      final bytes = _parseImage(body['photo']?.toString() ?? '');
      final updated = body['message'];
      if (updated is Map<String, dynamic>) {
        _replaceMessage(MessageItem.fromJson(updated));
      }
      if (bytes == null || bytes.isEmpty) return;
      await openPhotoViewer(context, bytes);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(l10n.photoUnavailable)),
        );
      }
    }
  }

  void _replaceMessage(MessageItem message) {
    if (!mounted) return;
    final index = _messages.indexWhere((m) => m.id == message.id);
    if (index < 0) return;
    setState(() => _messages[index] = message);
  }

  Future<void> _sendVoice(Uint8List bytes, int durationSecs) => _sendRaw(
        '$_kVoicePrefix${base64Encode(bytes)}|$durationSecs',
        mediaBytes: bytes,
        mediaKind: 'voice',
        mediaSuffix: '|$durationSecs',
      );

  Future<void> _saveMessageImage(MessageItem msg) async {
    try {
      final hasAccess = await Gal.hasAccess(toAlbum: false);
      if (!hasAccess) {
        final granted = await Gal.requestAccess(toAlbum: false);
        if (!granted) return;
      }
      if (msg.mediaUrl.isNotEmpty) {
        final absUrl = msg.mediaUrl.startsWith('/')
            ? '${apiBaseUrl}${msg.mediaUrl}'
            : msg.mediaUrl;
        final res = await http.get(Uri.parse(absUrl));
        await Gal.putImageBytes(res.bodyBytes);
      } else {
        final prefix = _imagePrefixOf(msg.text);
        if (prefix != null) {
          final b64 = msg.text.substring(prefix.length);
          final bytes = base64Decode(b64.contains(',') ? b64.split(',').last : b64);
          await Gal.putImageBytes(bytes);
        }
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(AppLocalizations.of(context).savedLabel), duration: const Duration(seconds: 2)),
        );
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(AppLocalizations.of(context).saveFailedLabel), duration: const Duration(seconds: 2)),
        );
      }
    }
  }

  void _setReplyTo(MessageItem msg) => setState(() => _replyTo = msg);
  void _clearReply() => setState(() => _replyTo = null);

  bool _isPlainText(String text) =>
      !text.startsWith(_kPostPrefix) &&
      _imagePrefixOf(text) == null &&
      !text.startsWith(_kGifUrlPrefix) &&
      !text.startsWith(_kVoicePrefix) &&
      !text.startsWith(_kReplyPrefix);

  /// What "Copy" should put on the clipboard, or null when there is nothing
  /// worth copying.
  ///
  /// A reply carries its own text alongside the quoted message, so copy the
  /// reply itself rather than the sentinel-prefixed blob. Photos, voice notes
  /// and shared posts have no text at all — the option is hidden for those
  /// rather than silently copying base64 or JSON.
  String? _copyableText(MessageItem msg) {
    if (_isPlainText(msg.text)) {
      return msg.text.trim().isEmpty ? null : msg.text;
    }
    final reply = _parseReply(msg.text);
    if (reply != null && reply.text.trim().isNotEmpty) return reply.text;
    return null;
  }

  Future<void> _copyMessage(MessageItem msg) async {
    final text = _copyableText(msg);
    if (text == null) return;
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(AppLocalizations.of(context).messageCopied),
        duration: const Duration(seconds: 2),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  void _startEdit(MessageItem msg) {
    if (_replyTo != null) setState(() => _replyTo = null);
    setState(() => _editingMessage = msg);
    _composer.text = msg.text;
    _composer.selection = TextSelection.collapsed(offset: msg.text.length);
  }

  void _cancelEdit() {
    setState(() => _editingMessage = null);
    _composer.clear();
  }

  Future<void> _editMessageSave() async {
    final msg = _editingMessage;
    if (msg == null) return;
    final newText = _composer.text.trim();
    if (newText.isEmpty) return;
    _composer.clear();
    if (mounted) setState(() => _editingMessage = null);
    if (newText == msg.text) return;
    final idx = _messages.indexWhere((m) => m.id == msg.id);
    if (idx == -1) return;
    final previous = _messages[idx];
    final updated = MessageItem(
      id: msg.id, sender: msg.sender, text: newText,
      created: msg.created, reactions: msg.reactions, edited: true,
    );
    _pendingEdits[msg.id] = updated;
    _lastLocalMutationAt = DateTime.now();
    setState(() => _messages[idx] = updated);
    _saveCache(_messages);
    try {
      final res = await http.patch(
        messageEditEndpoint(widget.conversationId, msg.id),
        headers: authJsonHeaders(widget.token),
        body: jsonEncode({'text': newText}),
      );
      if (res.statusCode == 401) { widget.onLogout(); return; }
      if (res.statusCode != 200 && mounted) {
        _pendingEdits.remove(msg.id);
        final i = _messages.indexWhere((m) => m.id == msg.id);
        if (i != -1) setState(() => _messages[i] = previous);
      }
    } catch (_) {
      if (mounted) {
        _pendingEdits.remove(msg.id);
        final i = _messages.indexWhere((m) => m.id == msg.id);
        if (i != -1) setState(() => _messages[i] = previous);
      }
    } finally {
      _pendingEdits.remove(msg.id);
    }
  }

  int? _findReplyTarget({required String sender, required String preview, required int? id}) {
    if (id != null && _messageKeys.containsKey(id)) return id;
    for (final m in _messages.reversed) {
      if (m.sender != sender) continue;
      if (_replyPreview(m) == preview) return m.id;
    }
    return null;
  }

  Future<void> _scrollToMessage(int msgId) async {
    final idx = _messages.indexWhere((m) => m.id == msgId);
    if (idx == -1) return;

    // Step 1: animate to approx position so ListView builds the target item.
    // With reverse: true, pixels=0 is the visual bottom (newest). Older messages
    // (lower idx) are at higher pixel offsets, so invert the ratio.
    if (_scroll.hasClients) {
      final max = _scroll.position.maxScrollExtent;
      final rough = ((1 - idx / _messages.length) * max).clamp(0.0, max);
      await _scroll.animateTo(
        rough,
        duration: const Duration(milliseconds: 350),
        curve: Curves.easeOut,
      );
    }

    // Step 2: fine-tune now that the item is in the tree.
    await Future.delayed(const Duration(milliseconds: 32));
    final key = _messageKeys[msgId];
    if (!mounted || key?.currentContext == null) return;
    Scrollable.ensureVisible(
      key!.currentContext!,
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeOut,
      alignment: 0.15,
    );
  }

  String _replyPreview(MessageItem msg) {
    if (msg.isTemporaryPhoto) return '📷 Photo';
    if (_parseImage(msg.text) != null) return '📷 Photo';
    if (_parseGifUrl(msg.text) != null) return '🎞 GIF';
    if (_parseVoice(msg.text) != null) return '🎤 Voice message';
    if (_parsePost(msg.text) != null) return '📎 Post';
    // Unwrap nested reply so we never store raw JSON as preview.
    final inner = _parseReply(msg.text);
    final t = inner != null ? inner.text : msg.text;
    return t.length > 80 ? '${t.substring(0, 80)}…' : t;
  }

  Future<void> _showOptionsSheet() async {
    final isLight = Theme.of(context).brightness == Brightness.light;
    await showModalBottomSheet<void>(
      context: context,
      useRootNavigator: true,
      backgroundColor: isLight ? _kBgLgt : _kBgDark,
      shape: sheetShape(radius: 14, isLight: isLight),
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: Icon(
                _blocked ? Icons.check_circle_outline : Icons.block,
                color: _blocked ? (isLight ? Colors.black : Colors.white) : const Color(0xfff66c6c),
              ),
              title: Text(
                _blocked ? AppLocalizations.of(context).unblockUser : AppLocalizations.of(context).blockUser,
                style: TextStyle(
                  color: _blocked ? (isLight ? Colors.black : Colors.white) : const Color(0xfff66c6c),
                  fontWeight: FontWeight.w600,
                ),
              ),
              onTap: () {
                Navigator.of(sheetContext).pop();
                _blocked ? _confirmUnblock() : _confirmBlock();
              },
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _confirmBlock() async {
    final name = widget.otherUsername;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(AppLocalizations.of(context).blockUser),
        content: Text(
          AppLocalizations.of(context).blockUserConfirmMsg(name),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(AppLocalizations.of(context).cancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(AppLocalizations.of(context).block, style: const TextStyle(color: Color(0xfff66c6c))),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _toggleBlock(blockedMessage: AppLocalizations.of(context).userBlocked);
  }

  Future<void> _confirmUnblock() async {
    await _toggleBlock(blockedMessage: AppLocalizations.of(context).userUnblocked);
  }

  Future<void> _toggleBlock({required String blockedMessage}) async {
    try {
      final res = await http.post(
        userBlockEndpoint(widget.otherUsername),
        headers: authJsonHeaders(widget.token),
      );
      if (!mounted) return;
      if (res.statusCode != 200) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(_extractError(res.body) ?? AppLocalizations.of(context).somethingWentWrong)),
        );
        return;
      }
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      final target = body['user'] as Map<String, dynamic>?;
      setState(() => _blocked = target?['isBlocked'] == true);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(blockedMessage)));
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(AppLocalizations.of(context).somethingWentWrong)),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    final bg      = isLight ? _kBgLgt : _kBgDark;
    final name    = widget.otherFullName.isNotEmpty ? widget.otherFullName : widget.otherUsername;

    return AnimatedBuilder(
      // Both: the controller drives snap-back, the notifier drives live drag.
      animation: Listenable.merge([_swipeCtrl, _swipeOffset]),
      builder: (context, child) => Transform.translate(
        offset: Offset(
          _swipeCtrl.isAnimating ? _swipeAnim.value : _swipeOffset.value, 0),
        child: child!,
      ),
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onHorizontalDragUpdate: (d) {
          if (_swipeCtrl.isAnimating) _swipeCtrl.stop();
          if (d.delta.dx > 0 || _swipeOffset.value > 0) {
            _swipeOffset.value =
                (_swipeOffset.value + d.delta.dx).clamp(0, double.infinity);
          }
        },
        onHorizontalDragEnd: (d) {
          final sw = MediaQuery.sizeOf(context).width;
          if (_swipeOffset.value > sw * 0.35 || (d.primaryVelocity ?? 0) > 400) {
            _flyOut();
          } else {
            _snapBack();
          }
        },
        onHorizontalDragCancel: _snapBack,
        child: Scaffold(
      backgroundColor: bg,
      appBar: AppBar(
        backgroundColor: bg,
        elevation: 0,
        scrolledUnderElevation: 0,
        leadingWidth: 44,
        leading: IconButton(
          icon: Icon(Icons.arrow_back_ios_new_rounded, size: 20, color: isLight ? Colors.black : Colors.white),
          onPressed: () => Navigator.of(context).pop(),
        ),
        title: GestureDetector(
          onTap: widget.onOpenUserProfile != null
              ? () => widget.onOpenUserProfile!(widget.otherUsername)
              : null,
          child: Row(
            children: [
              _avatar(
                username: widget.otherUsername,
                url: widget.otherAvatarUrl,
                radius: 20,
                isLight: isLight,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      name,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: isLight ? Colors.black : Colors.white,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                    Builder(builder: (_) {
                      final label = _presenceLabel(context, _otherLastActive);
                      final activeNow = _isActiveNow(_otherLastActive);
                      return Text(
                        label ?? '@${widget.otherUsername}',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: activeNow
                              ? _kGreen
                              : label != null
                                  ? (isLight ? _kSubLgt : _kSubDark)
                                  : (isLight ? _kSubLgt : _kSubDark),
                        ),
                      );
                    }),
                  ],
                ),
              ),
            ],
          ),
        ),
        actions: [
          IconButton(
            icon: Icon(Icons.more_vert, color: isLight ? Colors.black : Colors.white),
            onPressed: _showOptionsSheet,
          ),
        ],
      ),
      body: Stack(
        children: [
          Column(
            children: [
          Expanded(
            child: Listener(
              onPointerDown: (e) {
                _ptrStartX = e.localPosition.dx;
                _ptrStartY = e.localPosition.dy;
                _hTracking = false;
                _vTracking = false;
                _slideCtrl.stop();
              },
              onPointerMove: (e) {
                if (_vTracking) return;
                final dx = e.localPosition.dx - _ptrStartX;
                final dy = e.localPosition.dy - _ptrStartY;
                if (!_hTracking) {
                  if (dx.abs() < 6 && dy.abs() < 6) return;
                  if (dy.abs() >= dx.abs() || dx > 0) { _vTracking = true; return; }
                  _hTracking = true;
                }
                final next = (_slideOffset + e.delta.dx).clamp(-60.0, 0.0);
                if (next != _slideOffset) setState(() => _slideOffset = next);
              },
              onPointerUp: (_) {
                if (_hTracking) _animateSlideBack();
                _hTracking = false;
                _vTracking = false;
              },
              onPointerCancel: (_) {
                if (_hTracking) _animateSlideBack();
                _hTracking = false;
                _vTracking = false;
              },
              child: _loading
                  ? const Center(child: CircularProgressIndicator(color: _kBlue))
                  : _messages.isEmpty
                      ? _EmptyConversation(
                          username: widget.otherUsername,
                          avatarUrl: widget.otherAvatarUrl,
                          fullName: widget.otherFullName,
                          isLight: isLight,
                        )
                      : ListView.builder(
                          controller: _scroll,
                          reverse: true,
                          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                          padding: const EdgeInsets.fromLTRB(8, 8, 8, 4),
                          itemCount: _messages.length + (_otherTyping ? 1 : 0),
                          itemBuilder: (_, i) {
                            if (_otherTyping && i == 0) {
                              return Padding(
                                padding: const EdgeInsets.fromLTRB(4, 4, 4, 4),
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.end,
                                  children: [
                                    _avatar(
                                      username: widget.otherUsername,
                                      url: widget.otherAvatarUrl,
                                      radius: 14,
                                      isLight: isLight,
                                    ),
                                    const SizedBox(width: 6),
                                    _TypingBubble(isLight: isLight),
                                  ],
                                ),
                              );
                            }
                            final msgI      = _otherTyping ? i - 1 : i;
                            final actualIdx = _messages.length - 1 - msgI;
                            final msg    = _messages[actualIdx];
                            final mine   = msg.sender == widget.currentUsername;
                            final isLast = _isLastInGroup(_messages, actualIdx);
                            bool showRead = false;
                            if (mine && _otherLastReadAt != null) {
                              final isRead = !msg.created.isAfter(_otherLastReadAt!);
                              if (isRead) {
                                showRead = !_messages.skip(actualIdx + 1).any((m) =>
                                    m.sender == widget.currentUsername &&
                                    !m.created.isAfter(_otherLastReadAt!));
                              }
                            }
                            final msgKey    = _messageKeys.putIfAbsent(msg.id, () => GlobalKey());
                            final replyData = _parseReply(msg.text);
                            final timeStr   = _msgTime(msg.created);
                            final progress  = (-_slideOffset / 60).clamp(0.0, 1.0);
                            return Stack(
                              clipBehavior: Clip.none,
                              children: [
                                Positioned(
                                  right: -56.0 - _slideOffset,
                                  top: 0, bottom: 0,
                                  width: 52,
                                  child: Opacity(
                                    opacity: progress,
                                    child: Center(
                                      child: Text(
                                        timeStr,
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: isLight
                                              ? const Color(0xff737373)
                                              : const Color(0xff8e8e8e),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                Transform.translate(
                                  offset: Offset(_slideOffset, 0),
                                  child: Column(
                                    key: msgKey,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      if (_showDivider(_messages, actualIdx))
                                        _TimeDivider(time: msg.created, isLight: isLight),
                                      _MessageRow(
                                        message: msg,
                                        conversationId: widget.conversationId,
                                        mine: mine,
                                        isLast: isLast,
                                        showRead: showRead,
                                        token: widget.token,
                                        otherUsername: widget.otherUsername,
                                        otherAvatarUrl: widget.otherAvatarUrl,
                                        currentUsername: widget.currentUsername,
                                        currentAvatarUrl: widget.currentAvatarUrl,
                                        isLight: isLight,
                                        onOpenPost: widget.onOpenPost,
                                        onOpenUserProfile: widget.onOpenUserProfile != null
                                            ? () => widget.onOpenUserProfile!(widget.otherUsername)
                                            : null,
                                        reactions: msg.activeEmojis,
                                        onReply: () => _setReplyTo(msg),
                                        onDoubleTap: () => _react(msg.id, '❤️'),
                                        onLongPress: msg.id >= 0 ? () => _showLongPressSheet(msg) : null,
                                        onTapQuote: replyData != null ? () {
                                          final targetId = _findReplyTarget(
                                            sender: replyData.sender,
                                            preview: replyData.preview,
                                            id: replyData.id,
                                          );
                                          if (targetId != null) _scrollToMessage(targetId);
                                        } : null,
                                        onTapReactions: msg.reactions.values.any((l) => l.isNotEmpty)
                                            ? () => _showReactionSheet(msg)
                                            : null,
                                        // Both sides have their own
                                        // viewings, so both can spend them —
                                        // what greys the bubble out is your
                                        // own allowance running out, not
                                        // theirs.
                                        // id > 0: a photo you have just sent
                                        // has no server-side id yet, and
                                        // there is nothing to open until the
                                        // send comes back.
                                        onOpenTemporaryPhoto: msg.isTemporaryPhoto &&
                                                msg.opensLeft > 0 &&
                                                msg.id > 0
                                            ? () => _openTemporaryPhoto(msg)
                                            : null,
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            );
                          },
                        ),
            ),
          ),
          if (_isOffline) _ConvOfflineBanner(isLight: isLight),
          if (_unavailable)
            _BlockedBanner(isLight: isLight, message: AppLocalizations.of(context).conversationUnavailable)
          else if (_blocked)
            _BlockedBanner(isLight: isLight, message: AppLocalizations.of(context).userBlocked)
          else
            _Composer(
              controller: _composer,
              isLight: isLight,
              sending: _sending,
              onSendText: _sendText,
              onSendImage: _sendImage,
              onSendVoice: _sendVoice,
              onSendGifUrl: (url) => _sendRaw('$_kGifUrlPrefix$url'),
              replyTo: _replyTo,
              onClearReply: _clearReply,
              editingMessage: _editingMessage,
              onCancelEdit: _cancelEdit,
            ),
          ],
        ), // Column
          // ── Scroll-to-bottom button (Instagram-style) ──────────────────────
          if (_showScrollDown)
            Positioned(
              right: 14,
              bottom: 104,
              child: GestureDetector(
                onTap: () {
                  setState(() { _showScrollDown = false; _unreadScrollCount = 0; });
                  _scrollToBottom(jump: true);
                },
                child: Stack(
                  clipBehavior: Clip.none,
                  alignment: Alignment.topRight,
                  children: [
                    Container(
                      width: 40, height: 40,
                      decoration: BoxDecoration(
                        color: isLight ? Colors.white : const Color(0xff2c2c2e),
                        shape: BoxShape.circle,
                        boxShadow: const [
                          BoxShadow(color: Color(0x44000000), blurRadius: 8, offset: Offset(0, 2)),
                        ],
                      ),
                      child: Icon(
                        Icons.keyboard_arrow_down_rounded,
                        color: isLight ? Colors.black87 : Colors.white,
                        size: 26,
                      ),
                    ),
                    if (_unreadScrollCount > 0)
                      Positioned(
                        top: -4, right: -4,
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                          decoration: BoxDecoration(
                            color: _kBlue,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Text(
                            _unreadScrollCount > 9 ? '9+' : '$_unreadScrollCount',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 9,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
        ], // Stack children
      ), // Stack
        ), // Scaffold
      ), // GestureDetector
    ); // AnimatedBuilder
  }
}

// ─── Message row ──────────────────────────────────────────────────────────────

class _MessageRow extends StatelessWidget {
  const _MessageRow({
    required this.message,
    required this.mine,
    required this.isLast,
    required this.otherUsername,
    required this.otherAvatarUrl,
    required this.currentUsername,
    required this.currentAvatarUrl,
    required this.isLight,
    required this.onOpenPost,
    required this.token,
    this.onOpenUserProfile,
    this.onReply,
    this.reactions = const [],
    this.onDoubleTap,
    this.onLongPress,
    this.showRead = false,
    this.onTapQuote,
    this.onTapReactions,
    this.onOpenTemporaryPhoto,
    required this.conversationId,
  });

  final MessageItem message;
  final int conversationId;
  final bool mine;
  final bool isLast;
  final bool showRead;
  final String otherUsername;
  final String otherAvatarUrl;
  final String currentUsername;
  final String currentAvatarUrl;
  final bool isLight;
  final String token;
  final void Function(String, int)? onOpenPost;
  final VoidCallback? onOpenUserProfile;
  final VoidCallback? onReply;
  final List<String> reactions;
  final VoidCallback? onDoubleTap;
  final VoidCallback? onLongPress;
  final VoidCallback? onTapQuote;
  final VoidCallback? onTapReactions;
  final VoidCallback? onOpenTemporaryPhoto;

  Widget _content() {
    // Checked before anything else: a temporary photo has no payload to
    // parse, so every branch below would fall through to an empty bubble.
    if (message.isTemporaryPhoto) {
      return _TemporaryPhotoBubble(
        message: message,
        mine: mine,
        isLight: isLight,
        onOpen: onOpenTemporaryPhoto,
      );
    }

    final replyData = _parseReply(message.text);
    if (replyData != null) {
      return _ReplyMessageBubble(replyData: replyData, mine: mine, isLast: isLast, isLight: isLight, token: token, onTapQuote: onTapQuote);
    }

    // A Giphy GIF sent as a direct URL — check before the __neat_image__ path
    // so that the URL is used as-is rather than being treated as a broken image.
    final gifUrl = _parseGifUrl(message.text);
    if (gifUrl != null) {
      return _ImageBubble(
        bytes: null,
        mediaUrl: gifUrl,
        messageId: message.id,
        conversationId: conversationId,
        token: token,
      );
    }

    final imgBytes = _parseImage(message.text);
    if (imgBytes != null) {
      // Empty means the server kept the bytes back for this build to fetch;
      // non-empty is an older server, or the copy that came over the socket.
      return _ImageBubble(
        bytes: imgBytes.isEmpty ? null : imgBytes,
        mediaUrl: message.mediaUrl,
        messageId: message.id,
        conversationId: conversationId,
        token: token,
      );
    }

    final voiceData = _parseVoice(message.text);
    if (voiceData != null) {
      return _VoiceBubble(
        bytes: voiceData.bytes.isEmpty ? null : voiceData.bytes,
        mediaUrl: message.mediaUrl,
        messageId: message.id,
        conversationId: conversationId,
        token: token,
        durationSecs: voiceData.secs,
        mine: mine,
        isLast: isLast,
        isLight: isLight,
      );
    }

    final postData = _parsePost(message.text);
    if (postData != null) {
      return _SharedPostCard(
        data: postData,
        isLight: isLight,
        token: token,
        onTap: onOpenPost != null
            ? () => onOpenPost!(
                  postData['author']?.toString() ?? '',
                  (postData['id'] as num?)?.toInt() ?? 0,
                )
            : null,
      );
    }

    return _Bubble(text: message.text, mine: mine, isLast: isLast, isLight: isLight, edited: message.edited, token: token);
  }

  Widget _wrapGesture(Widget child) => GestureDetector(
        behavior: HitTestBehavior.opaque,
        onDoubleTap: onDoubleTap,
        onLongPress: onLongPress,
        child: child,
      );

  Widget _reactionBadge() {
    final groups = message.reactions.entries.where((e) => e.value.isNotEmpty).toList();
    if (groups.isEmpty) return const SizedBox.shrink();
    final bgColor     = isLight ? Colors.white : const Color(0xff2a2a2a);
    final borderColor = isLight ? const Color(0xffe0e0e0) : const Color(0xff141414);
    // Only show avatars when everyone used the same emoji — mixed reactions
    // just show the emoji set without avatars to keep the badge uncluttered.
    final singleEmoji = groups.length == 1;
    // Sort so the other person always appears left and the current user right,
    // keeping the display stable even when someone cancels and re-adds their
    // reaction (which would otherwise move them to the end of the server list).
    final reactors = singleEmoji
        ? (groups.first.value.toList()
            ..sort((a, b) {
              if (a == currentUsername) return 1;
              if (b == currentUsername) return -1;
              return 0;
            }))
            .take(3)
            .toList()
        : const <String>[];
    return GestureDetector(
      onTap: onTapReactions,
      child: Container(
        margin: EdgeInsets.only(top: 2, left: mine ? 0 : 38, right: mine ? 4 : 0),
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
        decoration: BoxDecoration(
          color: bgColor,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: borderColor, width: 1),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: isLight ? 0.07 : 0.18),
              blurRadius: 4,
              offset: const Offset(0, 1),
            ),
          ],
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (int gi = 0; gi < groups.length; gi++) ...[
              if (gi > 0) const SizedBox(width: 3),
              Text(groups[gi].key, style: const TextStyle(fontSize: 14)),
            ],
            for (int ri = 0; ri < reactors.length; ri++) ...[
              const SizedBox(width: 3),
              _avatar(
                username: reactors[ri],
                url: reactors[ri] == otherUsername ? otherAvatarUrl : currentAvatarUrl,
                radius: 8,
                isLight: isLight,
              ),
            ],
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final maxW      = MediaQuery.sizeOf(context).width * 0.70;
    final bottomPad = reactions.isNotEmpty ? 2.0 : (isLast ? 6.0 : 2.0);
    final readColor = isLight ? const Color(0xff8e8e93) : const Color(0xff636366);

    if (mine) {
      return Padding(
        padding: EdgeInsets.only(bottom: bottomPad),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                _wrapGesture(
                  onReply != null
                      ? _SwipeToReply(
                          onReply: onReply!, isLight: isLight, reverse: true,
                          child: ConstrainedBox(constraints: BoxConstraints(maxWidth: maxW), child: _content()))
                      : ConstrainedBox(constraints: BoxConstraints(maxWidth: maxW), child: _content()),
                ),
              ],
            ),
            if (reactions.isNotEmpty) _reactionBadge(),
            if (reactions.isNotEmpty) SizedBox(height: isLast ? 4 : 2),
            if (showRead)
              Padding(
                padding: const EdgeInsets.only(right: 6, top: 2),
                child: Text(AppLocalizations.of(context).readLabel, style: TextStyle(fontSize: 11, color: readColor)),
              ),
          ],
        ),
      );
    }

    return Padding(
      padding: EdgeInsets.only(bottom: bottomPad),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.start,
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              if (isLast)
                GestureDetector(
                  onTap: onOpenUserProfile,
                  child: _avatar(username: otherUsername, url: otherAvatarUrl, radius: 16, isLight: isLight),
                )
              else
                const SizedBox(width: 32),
              const SizedBox(width: 6),
              _wrapGesture(
                onReply != null
                    ? _SwipeToReply(onReply: onReply!, isLight: isLight,
                        child: ConstrainedBox(constraints: BoxConstraints(maxWidth: maxW), child: _content()))
                    : ConstrainedBox(constraints: BoxConstraints(maxWidth: maxW), child: _content()),
              ),
            ],
          ),
          if (reactions.isNotEmpty) _reactionBadge(),
          if (reactions.isNotEmpty) SizedBox(height: isLast ? 4 : 2),
        ],
      ),
    );
  }
}

// ─── Text bubble ──────────────────────────────────────────────────────────────

class _Bubble extends StatelessWidget {
  const _Bubble({required this.text, required this.mine, required this.isLast, required this.isLight, required this.token, this.edited = false});
  final String text;
  final bool mine;
  final bool isLast;
  final bool isLight;
  final String token;
  final bool edited;

  @override
  Widget build(BuildContext context) {
    final bg        = mine ? _kBlue : (isLight ? _kOtherLgt : _kOtherDark);
    final textColor = mine ? Colors.white : (isLight ? Colors.black : Colors.white);
    final editedColor = mine
        ? Colors.white.withValues(alpha: 0.55)
        : (isLight ? _kSubLgt : _kSubDark);
    final baseStyle = TextStyle(color: textColor, fontSize: 15, height: 1.35);
    // On a sent (blue) bubble the usual link blue would vanish into the
    // background, so links there are underlined white instead.
    final linkStyle = mine
        ? baseStyle.copyWith(
            decoration: TextDecoration.underline,
            decorationColor: Colors.white.withValues(alpha: 0.7),
            fontWeight: FontWeight.w600,
          )
        : baseStyle.copyWith(
            color: const Color(0xff3897f0),
            fontWeight: FontWeight.w600,
          );
    final link = firstUrl(text);

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(color: bg, borderRadius: _bubbleRadius(mine, isLast)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          RichText(
            text: TextSpan(
              children: buildLinkSpans(text, style: baseStyle, linkStyle: linkStyle),
            ),
          ),
          if (link != null)
            LinkPreviewCard(
              url: link,
              token: token,
              isLight: isLight,
              compact: true,
              onSurface: mine,
              maxWidth: 260,
            ),
          if (edited) ...[
            const SizedBox(height: 3),
            Text(AppLocalizations.of(context).editedLabel, style: TextStyle(fontSize: 10, color: editedColor)),
          ],
        ],
      ),
    );
  }
}

// ─── Image bubble ─────────────────────────────────────────────────────────────

/// A photo in a conversation, drawn the way the feed draws one.
///
/// Same square frame, same 18px corners, same decode cap — and tapping it
/// opens the app's photo page rather than a viewer of its own, so a picture
/// looks and behaves identically wherever it turns up.
///
/// The bytes usually aren't in the message: threads are fetched without their
/// media so a chat opens at once, and the picture is downloaded here, once,
/// the first time this bubble is built. [DmMedia] keeps it after that, so
/// scrolling past it again — or reopening the conversation tomorrow — costs
/// nothing.
class _ImageBubble extends StatefulWidget {
  const _ImageBubble({
    required this.bytes,
    required this.messageId,
    required this.conversationId,
    required this.token,
    this.mediaUrl = '',
  });

  /// The picture, when the message happened to carry it. Null means "fetch".
  final Uint8List? bytes;

  /// Where the picture is, when the server said so on the message itself.
  ///
  /// Rendering straight from this skips asking the server where the file is —
  /// a round trip per photo that the thread payload had already answered.
  final String mediaUrl;
  final int messageId;
  final int conversationId;
  final String token;

  @override
  State<_ImageBubble> createState() => _ImageBubbleState();
}

class _ImageBubbleState extends State<_ImageBubble> {
  /// As wide as a chat photo can be without crowding the row's avatar and
  /// margins, and never wider than the picture would be in the feed.
  static const double _maxWidth = 260;

  Uint8List? _bytes;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _bytes = widget.bytes ?? DmMedia.cached(widget.messageId);
    // Nothing to fetch when the message told us where the picture is.
    if (_bytes == null && widget.mediaUrl.isEmpty) _fetch();
  }

  @override
  void didUpdateWidget(_ImageBubble old) {
    super.didUpdateWidget(old);
    // A poll or socket update can hand the same bubble a different message.
    if (old.messageId != widget.messageId) {
      _bytes = widget.bytes ?? DmMedia.cached(widget.messageId);
      _failed = false;
      if (_bytes == null && widget.mediaUrl.isEmpty) _fetch();
    }
  }

  Future<void> _fetch() async {
    // Optimistic messages have no server-side id to fetch from; their bytes
    // are always inline.
    if (widget.messageId < 0) return;
    final bytes = await DmMedia.load(
      token: widget.token,
      conversationId: widget.conversationId,
      messageId: widget.messageId,
    );
    if (!mounted) return;
    setState(() {
      _bytes = bytes;
      _failed = bytes == null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    final width = math.min(MediaQuery.sizeOf(context).width * 0.62, _maxWidth);
    // Decoding a full-size photo to draw it at bubble size is what makes a
    // conversation full of pictures expensive; the feed caps it the same way.
    final decodeWidth = (width * MediaQuery.devicePixelRatioOf(context)).round();
    final bytes = _bytes;

    // GIF magic: 'GIF' (0x47 0x49 0x46). When cacheWidth/memCacheWidth is set
    // the native codec decodes only the first frame — skip it for animated GIFs.
    final isGifBytes = bytes != null && bytes.length >= 3 &&
        bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46;
    final isGifUrl = widget.mediaUrl.toLowerCase().contains('.gif');

    return GestureDetector(
      onTap: () {
        if (bytes != null) {
          openPhotoViewer(context, bytes);
        } else if (widget.mediaUrl.isNotEmpty) {
          openPhotoUrlViewer(context, widget.mediaUrl);
        } else if (_failed) {
          _retry();
        }
      },
      child: ClipRRect(
        borderRadius: BorderRadius.circular(18),
        child: SizedBox.square(
          dimension: width,
          child: bytes != null
              ? Image.memory(
                  bytes,
                  fit: BoxFit.cover,
                  // Don't constrain GIFs — the codec would only decode frame 1.
                  cacheWidth: isGifBytes ? null : decodeWidth,
                  gaplessPlayback: true,
                )
              : widget.mediaUrl.isNotEmpty
              ? CachedNetworkImage(
                  imageUrl: widget.mediaUrl,
                  cacheManager: imageCacheManager,
                  fit: BoxFit.cover,
                  memCacheWidth: isGifUrl ? null : decodeWidth,
                  fadeInDuration: Duration.zero,
                  errorWidget: (_, _, _) => ColoredBox(
                    color: isLight
                        ? const Color(0xffe6e9ef)
                        : const Color(0xff2a2a2a),
                    child: Center(
                      child: Icon(Icons.refresh_rounded,
                          size: 22,
                          color: isLight ? Colors.black54 : Colors.white54),
                    ),
                  ),
                )
              // The frame is the same size either way, so the bubble never
              // resizes under the reader when the picture lands.
              : ColoredBox(
                  color: isLight ? const Color(0xffe6e9ef) : const Color(0xff2a2a2a),
                  child: Center(
                    child: _failed
                        ? Icon(Icons.refresh_rounded,
                            color: isLight ? _kSubLgt : _kSubDark, size: 26)
                        : const NeatLoader(size: 34, color: Color(0xff8e8e8e)),
                  ),
                ),
        ),
      ),
    );
  }

  void _retry() {
    setState(() => _failed = false);
    _fetch();
  }
}

// ─── Temporary photo bubble ───────────────────────────────────────────────────

/// A "view once" / "allow replay" photo, which is a state rather than a
/// picture: the bytes are on the server until the recipient opens it, and
/// gone from there afterwards.
///
/// So the bubble says what there is to know — whose it is, how it was sent,
/// and whether it has been seen — and, for the recipient with a viewing left,
/// invites the tap that spends it.
class _TemporaryPhotoBubble extends StatelessWidget {
  const _TemporaryPhotoBubble({
    required this.message,
    required this.mine,
    required this.isLight,
    this.onOpen,
  });

  final MessageItem message;
  final bool mine;
  final bool isLight;
  final VoidCallback? onOpen;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final once = _PhotoMode.fromWire(message.photoMode) == _PhotoMode.once;
    // "Spent" is always about you: the other person using their viewings
    // leaves yours exactly where they were.
    final spent = message.opensLeft <= 0;
    final openable = onOpen != null && !spent;

    final String label;
    if (mine) {
      // On your own photo the line reports the other side — that is the news
      // — while the colour still follows your own remaining viewings.
      label = message.openedByOther
          ? l10n.photoOpened
          : (once ? l10n.photoSentOnce : l10n.photoSentReplay);
    } else if (spent) {
      label = l10n.photoOpened;
    } else if (once) {
      label = l10n.photoTapToView;
    } else {
      // Second viewing of an "allow replay" photo — the replay it promised.
      label = message.opensLeft == 1 ? l10n.photoReplay : l10n.photoTapToView;
    }

    final foreground = spent
        ? (isLight ? _kSubLgt : _kSubDark)
        : (mine ? Colors.white : (isLight ? Colors.black : Colors.white));
    final background = spent
        ? Colors.transparent
        : (mine ? _kBlue : (isLight ? _kOtherLgt : _kOtherDark));
    final border = spent
        ? Border.all(color: isLight ? const Color(0xffd0d0d0) : const Color(0xff3a3a3a))
        : null;

    return GestureDetector(
      onTap: openable ? onOpen : null,
      behavior: HitTestBehavior.opaque,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
        decoration: BoxDecoration(
          color: background,
          border: border,
          borderRadius: BorderRadius.circular(20),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              spent
                  ? Icons.visibility_off_rounded
                  : (once ? Icons.looks_one_rounded : Icons.replay_rounded),
              size: 18,
              color: foreground,
            ),
            const SizedBox(width: 8),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  l10n.photoLabel,
                  style: TextStyle(
                    color: foreground,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 1),
                Text(
                  label,
                  style: TextStyle(
                    color: foreground.withValues(alpha: 0.75),
                    fontSize: 12,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

// ─── Voice bubble ─────────────────────────────────────────────────────────────

class _VoiceBubble extends StatefulWidget {
  const _VoiceBubble({
    required this.bytes,
    required this.mediaUrl,
    required this.messageId,
    required this.conversationId,
    required this.token,
    required this.durationSecs,
    required this.mine,
    required this.isLast,
    required this.isLight,
  });

  /// The recording, when the message carried it. Null means it is fetched on
  /// play — a voice note nobody listens to is never downloaded at all.
  final Uint8List? bytes;

  /// Where the file is, when the thread payload said so. Empty falls back to
  /// asking the media endpoint, which is all an older server can answer.
  final String mediaUrl;
  final int messageId;
  final int conversationId;
  final String token;
  final int durationSecs;
  final bool mine;
  final bool isLast;
  final bool isLight;

  @override
  State<_VoiceBubble> createState() => _VoiceBubbleState();
}

class _VoiceBubbleState extends State<_VoiceBubble> {
  late final AudioPlayer _player;
  bool _playing = false;
  bool _loading = false;

  /// Set when a tap could not produce sound, so the bubble can say so instead
  /// of sitting there looking like the tap never landed. Tapping again retries.
  bool _failed = false;

  /// True once this note has actually produced sound, which is the only
  /// evidence that the audio session was ours to play on.
  bool _started = false;
  Duration _position = Duration.zero;
  String? _tempPath;

  @override
  void initState() {
    super.initState();
    _player = AudioPlayer();
    // audioplayers claims the audio session once, when the plugin starts up.
    // The recorder then moves it to playAndRecord and never gives it back, so
    // from the first voice note anyone records until the app is killed, every
    // note plays under a recording session. Claiming playback per player puts
    // it back.
    unawaited(_player.setAudioContext(
      AudioContext(iOS: AudioContextIOS(category: AVAudioSessionCategory.playback)),
    ));
    _player.onPlayerStateChanged.listen((s) {
      if (s == PlayerState.playing) _started = true;
      if (mounted) setState(() => _playing = s == PlayerState.playing);
    });
    _player.onPositionChanged.listen((p) {
      if (p > Duration.zero) _started = true;
      if (mounted) setState(() => _position = p);
    });
    _player.onPlayerComplete.listen((_) {
      _started = true;
      if (mounted) setState(() { _playing = false; _position = Duration.zero; });
    });
  }

  @override
  void dispose() {
    _player.dispose();
    if (_tempPath != null) try { File(_tempPath!).deleteSync(); } catch (_) {}
    super.dispose();
  }

  Future<void> _toggle() async {
    if (_playing) { await _player.pause(); return; }
    if (_failed) setState(() => _failed = false); // a tap is also a retry
    _started = false;
    if (_tempPath == null) {
      final bytes = widget.bytes ?? await _fetch();
      if (!mounted) return;
      if (bytes == null || bytes.isEmpty) {
        debugPrint('[voice] ${widget.messageId}: no bytes to play');
        setState(() => _failed = true);
        _say(AppLocalizations.of(context).voiceDownloadFailed, DmMedia.lastError);
        return;
      }
      final dir = await getTemporaryDirectory();
      final path =
          '${dir.path}/neat_play_${identityHashCode(this)}.${_containerExtension(bytes)}';
      await File(path).writeAsBytes(bytes);
      // Only once it is really on disk: a half-written path that stays cached
      // would make every later tap fail too.
      _tempPath = path;
      debugPrint('[voice] ${widget.messageId}: ${bytes.length} bytes -> $path');
    }
    try {
      // Claimed here and not only in initState. The recorder moves the session
      // to playAndRecord while it runs and hands it back on its own schedule,
      // so a bubble built before a recording — every bubble in the chat you
      // just recorded in — was left holding a session set up for a microphone.
      // That is why playing a note you had only just sent did nothing until
      // you left the chat and came back, which built the bubble afresh.
      await _player.setAudioContext(
        AudioContext(iOS: AudioContextIOS(category: AVAudioSessionCategory.playback)),
      );
      await _player.play(DeviceFileSource(_tempPath!));
      _watchForSilence();
    } catch (e) {
      debugPrint('[voice] ${widget.messageId}: play failed: $e');
      if (mounted) setState(() => _failed = true);
      _say(AppLocalizations.of(context).voicePlaybackFailed, '$e');
    }
  }

  /// Not every failure throws: a session someone else owns simply never
  /// starts, and the button would sit there looking pressed. If nothing is
  /// playing shortly after being asked to, say so and let the tap be retried.
  void _watchForSilence() {
    Future.delayed(const Duration(seconds: 4), () {
      if (!mounted || _started) return;
      setState(() => _failed = true);
      _say(AppLocalizations.of(context).voiceStartFailed, 'player never started');
    });
  }

  /// Tells the person the tap failed, and carries the technical reason with it
  /// so a report of this is something anyone can act on.
  void _say(String message, String detail) {
    if (!mounted) return;
    final short = detail.length > 120 ? '${detail.substring(0, 120)}…' : detail;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 8),
        content: Text(short.isEmpty ? message : '$message — $short'),
      ),
    );
  }

  /// The file extension the bytes actually deserve.
  ///
  /// Voice notes arrive in two shapes: an iPhone records raw ADTS AAC, an
  /// Android phone an MPEG-4 (.m4a) file. iOS picks its parser from the
  /// extension alone — AVURLAsset never looks inside the file — so an Android
  /// recording written to a `.aac` path fails to open and pressing play does
  /// nothing at all, silently. That was every voice note sent from Android to
  /// an iPhone. Sniffing costs eight bytes and fixes the ones already sent.
  static String _containerExtension(Uint8List bytes) {
    // 'ftyp' at offset 4 — an MPEG-4 container (m4a/mp4).
    if (bytes.length >= 8 &&
        bytes[4] == 0x66 &&
        bytes[5] == 0x74 &&
        bytes[6] == 0x79 &&
        bytes[7] == 0x70) {
      return 'm4a';
    }
    // ADTS sync word: twelve set bits, then two layer bits that must be zero.
    if (bytes.length >= 2 && bytes[0] == 0xFF && (bytes[1] & 0xF6) == 0xF0) {
      return 'aac';
    }
    return 'm4a';
  }

  /// Downloads the recording the first time play is pressed. The spinner
  /// replaces the play triangle meanwhile, so a slow connection reads as
  /// "loading" rather than "the button did nothing".
  Future<Uint8List?> _fetch() async {
    if (widget.messageId < 0) return null;
    setState(() => _loading = true);
    try {
      return await DmMedia.load(
        token: widget.token,
        conversationId: widget.conversationId,
        messageId: widget.messageId,
        mediaUrl: widget.mediaUrl,
      ).timeout(const Duration(seconds: 30));
    } catch (e) {
      DmMedia.lastError = '$e';
      debugPrint('[voice] ${widget.messageId}: fetch failed: $e');
      return null;
    } finally {
      // In a finally, because this is what kept the spinner turning: anything
      // that threw or never answered left _loading true for as long as the
      // chat stayed open, and every later tap awaited the same dead future.
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final bg       = widget.mine ? _kBlue : (widget.isLight ? _kOtherLgt : _kOtherDark);
    final fg       = widget.mine ? Colors.white : (widget.isLight ? Colors.black87 : Colors.white);
    final total    = widget.durationSecs;
    final elapsed  = _position.inSeconds;
    final remaining = (total - elapsed).clamp(0, total);
    final mm = (remaining ~/ 60).toString().padLeft(2, '0');
    final ss = (remaining  % 60).toString().padLeft(2, '0');

    return GestureDetector(
      onTap: _toggle,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(color: bg, borderRadius: _bubbleRadius(widget.mine, widget.isLast)),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox.square(
              dimension: 28,
              child: _loading
                  ? Padding(
                      padding: const EdgeInsets.all(4),
                      child: CircularProgressIndicator(strokeWidth: 2, color: fg),
                    )
                  : _failed
                      // A drawn glyph rather than a Material icon: a codepoint
                      // that is not in the shipped release renders as an empty
                      // box in a Shorebird patch.
                      ? Center(
                          child: Text(
                            '↻',
                            style: TextStyle(color: fg, fontSize: 20, height: 1),
                          ),
                        )
                      : Icon(
                          _playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                          color: fg,
                          size: 28,
                        ),
            ),
            const SizedBox(width: 8),
            _WaveformBars(
              progress: total > 0 ? elapsed / total : 0,
              color: fg,
            ),
            const SizedBox(width: 8),
            Text(
              '$mm:$ss',
              style: TextStyle(color: fg, fontSize: 12, fontWeight: FontWeight.w500),
            ),
          ],
        ),
      ),
    );
  }
}

// ─── Waveform bars ────────────────────────────────────────────────────────────

class _WaveformBars extends StatelessWidget {
  const _WaveformBars({required this.progress, required this.color});
  final double progress;
  final Color color;

  static const _h = [8.0, 15.0, 22.0, 10.0, 18.0, 13.0, 24.0, 7.0, 17.0, 20.0,
                      11.0, 14.0, 6.0, 19.0, 12.0, 9.0, 23.0, 16.0, 10.0, 14.0];

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 80,
      height: 24,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: List.generate(_h.length, (i) {
          final played = i / _h.length < progress;
          return Container(
            width: 3,
            height: _h[i],
            decoration: BoxDecoration(
              color: color.withValues(alpha: played ? 1.0 : 0.35),
              borderRadius: BorderRadius.circular(1.5),
            ),
          );
        }),
      ),
    );
  }
}

// ─── Time divider ─────────────────────────────────────────────────────────────

class _TimeDivider extends StatelessWidget {
  const _TimeDivider({required this.time, required this.isLight});
  final DateTime time;
  final bool isLight;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Center(
        child: Text(
          _chatTime(context, time),
          style: TextStyle(color: isLight ? _kSubLgt : _kSubDark, fontSize: 12),
        ),
      ),
    );
  }
}

// ─── Blocked banner ───────────────────────────────────────────────────────────

class _TypingBubble extends StatefulWidget {
  const _TypingBubble({required this.isLight});
  final bool isLight;
  @override
  State<_TypingBubble> createState() => _TypingBubbleState();
}

class _TypingBubbleState extends State<_TypingBubble> with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(vsync: this, duration: const Duration(milliseconds: 900))
      ..repeat();
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bg = widget.isLight ? _kOtherLgt : _kOtherDark;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(18)),
      child: AnimatedBuilder(
        animation: _ctrl,
        builder: (_, _) => Row(
          mainAxisSize: MainAxisSize.min,
          children: List.generate(3, (i) {
            final t = ((_ctrl.value - i * 0.18) % 1.0).clamp(0.0, 1.0);
            final dy = t < 0.5 ? -4.0 * (t / 0.5) : -4.0 * ((1.0 - t) / 0.5);
            return Transform.translate(
              offset: Offset(0, dy),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2.5),
                child: Container(
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(
                    color: widget.isLight ? const Color(0xff8e8e8e) : const Color(0xff8e8e8e),
                    shape: BoxShape.circle,
                  ),
                ),
              ),
            );
          }),
        ),
      ),
    );
  }
}

class _BlockedBanner extends StatelessWidget {
  const _BlockedBanner({required this.isLight, required this.message});

  final bool isLight;
  final String message;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        color: isLight ? _kInputLgt : _kInputDark,
        child: Text(
          message,
          textAlign: TextAlign.center,
          style: TextStyle(
            color: isLight ? _kSubLgt : _kSubDark,
            fontWeight: FontWeight.w600,
            fontSize: 13,
          ),
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Composer  (stateful — owns recording + image picker)
// ─────────────────────────────────────────────────────────────────────────────

class _Composer extends StatefulWidget {
  const _Composer({
    required this.controller,
    required this.isLight,
    required this.sending,
    required this.onSendText,
    required this.onSendImage,
    required this.onSendVoice,
    required this.onSendGifUrl,
    this.replyTo,
    this.onClearReply,
    this.editingMessage,
    this.onCancelEdit,
  });

  final TextEditingController controller;
  final bool isLight;
  final bool sending;
  final VoidCallback onSendText;
  final Future<void> Function(Uint8List, _PhotoMode) onSendImage;
  final Future<void> Function(Uint8List, int) onSendVoice;
  final Future<void> Function(String url) onSendGifUrl;
  final MessageItem? replyTo;
  final VoidCallback? onClearReply;
  final MessageItem? editingMessage;
  final VoidCallback? onCancelEdit;

  @override
  State<_Composer> createState() => _ComposerState();
}

class _ComposerState extends State<_Composer> {
  final _recorder = AudioRecorder();
  bool _recording  = false;
  int  _recSecs    = 0;
  Timer? _timer;
  String? _recPath;
  StreamSubscription<Amplitude>? _ampSub;
  final _waveform = <double>[];
  static const _kMaxWaveSamples = 60;

  void _onTextChanged() => setState(() {});

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onTextChanged);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onTextChanged);
    _timer?.cancel();
    _recorder.dispose();
    super.dispose();
  }

  // ── Image picker ──────────────────────────────────────────────────────────

  Future<void> _pickImage(ImageSource source) async {
    try {
      // 1080/q80, not 1200/q85. Measured on the live database, DM photos
      // averaged 786 KB and reached 2.8 MB *each* — they travel as base64
      // inside the message, which adds a third again on top of the file.
      //
      // Worth about 1.3x, not the order of magnitude the numbers tempt you
      // into: a chat photo also opens fullscreen, so it cannot go much below
      // 1080 without being visibly soft there, and the remaining weight is the
      // base64 itself. Getting the rest means storing DM media as files the
      // way posts already do, which is a change to how messages are stored,
      // not to what the picker returns.
      final xfile = await ImagePicker().pickImage(
        source: source,
        imageQuality: 80,
        maxWidth: 1080,
        maxHeight: 1080,
      );
      if (xfile == null || !mounted) return;
      final bytes = await xfile.readAsBytes();
      if (!mounted) return;
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          fullscreenDialog: true,
          builder: (_) => _PhotoPreviewPage(
            bytes: bytes,
            onSend: (mode) => widget.onSendImage(bytes, mode),
          ),
        ),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(friendlyError(e))),
        );
      }
    }
  }

  /// The picker is a process-wide singleton that hands a selection to *every*
  /// listener registered on it, so a listener that outlives its own attempt
  /// keeps sending. Both of these exist to make sure exactly one is registered
  /// at a time: the flag stops a second tap opening a second attempt, and the
  /// field is the handle needed to clear a listener the SDK never called back
  /// on — the dialog can be dismissed without either callback firing, and that
  /// one would otherwise sit there and fire alongside the next attempt's.
  /// Either path ended with the same GIF arriving in the conversation twice.
  /// Static because the dialog is: a listener left behind by a chat screen
  /// that was closed mid-pick would otherwise be unreachable from the next
  /// screen, and still registered.
  bool _gifPickerOpen = false;
  static _GiphyListener? _giphyListener;

  Future<void> _pickGif() async {
    if (_gifPickerOpen) return;
    _gifPickerOpen = true;

    final stale = _giphyListener;
    if (stale != null) GiphyDialog.instance.removeListener(stale);

    final completer = Completer<String?>();
    final listener = _GiphyListener(
      onSelect: (GiphyMedia media) {
        final url = media.images.fixedWidth?.gifUrl ??
            media.images.original?.gifUrl ??
            '';
        if (!completer.isCompleted) completer.complete(url.isNotEmpty ? url : null);
      },
      onDismissed: () {
        if (!completer.isCompleted) completer.complete(null);
      },
    );
    _giphyListener = listener;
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

    try {
      final url = await completer.future;
      if (!mounted || url == null) return;
      // Send the Giphy URL directly instead of downloading and re-uploading the
      // bytes. The backend would JPEG-convert any uploaded bytes, stripping all
      // animation frames. By storing the URL in the message text under the
      // __neat_gif_url__ prefix, the GIF loads straight from Giphy and animates.
      await widget.onSendGifUrl(url);
    } catch (_) {
      // A GIF URL that fails to send is not worth interrupting the thread for.
    } finally {
      GiphyDialog.instance.removeListener(listener);
      if (identical(_giphyListener, listener)) _giphyListener = null;
      _gifPickerOpen = false;
    }
  }

  // ── Voice recording ───────────────────────────────────────────────────────

  Future<void> _startRecording() async {
    if (_recording) return;
    final ok = await _recorder.hasPermission();
    if (!ok || !mounted) return;
    final dir = await getTemporaryDirectory();
    // Deliberately still `.aac`, which on iOS makes AVAudioRecorder write a
    // raw ADTS stream rather than an MPEG-4 file. Recording `.m4a` here would
    // be tidier — Android muxes MPEG-4 either way — but every build already in
    // the wild names its playback file `.aac` and so cannot open an MPEG-4 at
    // all (see _containerExtension). Switching the recorder before that fix is
    // widespread would break voice notes for everyone who has not updated.
    // Worth doing a release or two after this one, not now.
    _recPath = '${dir.path}/neat_voice_${DateTime.now().millisecondsSinceEpoch}.aac';
    await _recorder.start(const RecordConfig(encoder: AudioEncoder.aacLc), path: _recPath!);
    _waveform.clear();
    _ampSub = _recorder.onAmplitudeChanged(const Duration(milliseconds: 80)).listen((amp) {
      if (!mounted) return;
      // dBFS is 0 (max) to -160 (silence); map the usable -60..0 range to 0..1
      final norm = ((amp.current + 60) / 60).clamp(0.0, 1.0);
      setState(() {
        _waveform.add(norm);
        if (_waveform.length > _kMaxWaveSamples) _waveform.removeAt(0);
      });
    });
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => _recSecs++);
    });
    setState(() { _recording = true; _recSecs = 0; });
  }

  Future<void> _stopRecording({bool cancel = false}) async {
    if (!_recording) return;
    _timer?.cancel();
    _timer = null;
    await _ampSub?.cancel();
    _ampSub = null;
    final dur  = _recSecs;
    final path = await _recorder.stop();
    if (!mounted) return;
    setState(() { _recording = false; _recSecs = 0; _waveform.clear(); });
    if (cancel || path == null) {
      if (path != null) try { File(path).deleteSync(); } catch (_) {}
      return;
    }
    final bytes = await File(path).readAsBytes();
    try { File(path).deleteSync(); } catch (_) {}
    if (bytes.isNotEmpty) await widget.onSendVoice(bytes, dur > 0 ? dur : 1);
  }

  // ── Build ─────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (widget.editingMessage != null)
            _EditPreviewBar(
              editingMessage: widget.editingMessage!,
              isLight: widget.isLight,
              onClear: widget.onCancelEdit ?? () {},
            )
          else if (widget.replyTo != null)
            _ReplyPreviewBar(
              replyTo: widget.replyTo!,
              isLight: widget.isLight,
              onClear: widget.onClearReply ?? () {},
            ),
          AnimatedSwitcher(
            duration: const Duration(milliseconds: 200),
            child: _recording ? _buildRecordingBar() : _buildNormalBar(),
          ),
        ],
      ),
    );
  }

  Widget _buildRecordingBar() {
    final mm = (_recSecs ~/ 60).toString().padLeft(2, '0');
    final ss = (_recSecs  % 60).toString().padLeft(2, '0');
    final textClr = widget.isLight ? Colors.black : Colors.white;
    final pillBg  = widget.isLight ? _kInputLgt : _kInputDark;
    final border  = widget.isLight
        ? Border.all(color: const Color(0xffd0d0d0))
        : Border.all(color: const Color(0xff2e2e2e));
    final iconBg  = widget.isLight ? const Color(0xffd8d8d8) : const Color(0xff3a3a3a);

    return Container(
      key: const ValueKey('rec'),
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 10),
      child: Container(
        decoration: BoxDecoration(
          color: pillBg,
          borderRadius: BorderRadius.circular(28),
          border: border,
        ),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
        child: Row(
          children: [
            // Delete
            GestureDetector(
              onTap: () => _stopRecording(cancel: true),
              child: Container(
                width: 34, height: 34,
                decoration: BoxDecoration(color: iconBg, shape: BoxShape.circle),
                child: const Icon(Icons.delete_outline_rounded, color: Colors.red, size: 18),
              ),
            ),
            const SizedBox(width: 10),
            // Waveform
            Expanded(
              child: SizedBox(
                height: 36,
                child: CustomPaint(
                  painter: _WaveformPainter(samples: List.unmodifiable(_waveform)),
                ),
              ),
            ),
            const SizedBox(width: 10),
            // Timer
            Text(
              '$mm:$ss',
              style: TextStyle(
                color: textClr,
                fontSize: 13,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.5,
              ),
            ),
            const SizedBox(width: 8),
            // Send
            GestureDetector(
              onTap: () => _stopRecording(cancel: false),
              child: Container(
                width: 36, height: 36,
                decoration: const BoxDecoration(color: _kBlue, shape: BoxShape.circle),
                child: const Icon(Icons.send_rounded, color: Colors.white, size: 18),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildNormalBar() {
    final hasText = widget.controller.text.trim().isNotEmpty;
    final iconClr = widget.isLight ? Colors.black : Colors.white;
    final pillBg  = widget.isLight ? _kInputLgt : _kInputDark;
    final border  = widget.isLight
        ? Border.all(color: const Color(0xffd0d0d0))
        : Border.all(color: const Color(0xff2e2e2e));

    return Container(
      key: const ValueKey('normal'),
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 10),
      child: Container(
        decoration: BoxDecoration(
          color: pillBg,
          borderRadius: BorderRadius.circular(28),
          border: border,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            // Camera inside pill with circle background
            GestureDetector(
              onTap: () => _pickImage(ImageSource.camera),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(6, 6, 0, 6),
                child: Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: widget.isLight
                        ? const Color(0xffd0d0d0)
                        : const Color(0xff3a3a3a),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(Icons.camera_alt_rounded, color: iconClr, size: 18),
                ),
              ),
            ),
            // Text field
            Expanded(
              child: TextField(
                controller: widget.controller,
                maxLines: null,
                keyboardType: TextInputType.multiline,
                textCapitalization: TextCapitalization.sentences,
                style: TextStyle(
                  color: widget.isLight ? Colors.black : Colors.white,
                  fontSize: 15,
                ),
                cursorColor: _kBlue,
                decoration: InputDecoration(
                  hintText: AppLocalizations.of(context).messageInputHint,
                  hintStyle: TextStyle(
                    color: widget.isLight ? _kSubLgt : _kSubDark,
                    fontSize: 15,
                  ),
                  border: InputBorder.none,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                ),
              ),
            ),
            // Right side: send OR mic + gallery + gif
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 180),
              transitionBuilder: (child, anim) =>
                  ScaleTransition(scale: anim, child: child),
              child: hasText
                  ? Padding(
                      padding: const EdgeInsets.fromLTRB(4, 6, 8, 6),
                      child: GestureDetector(
                        key: const ValueKey('send'),
                        onTap: widget.sending ? null : widget.onSendText,
                        child: Container(
                          width: 34,
                          height: 34,
                          decoration: const BoxDecoration(
                              color: _kBlue, shape: BoxShape.circle),
                          child: widget.sending
                              ? const Center(
                                  child: SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(
                                        strokeWidth: 2, color: Colors.white),
                                  ),
                                )
                              : const Icon(Icons.arrow_upward_rounded,
                                  color: Colors.white, size: 20),
                        ),
                      ),
                    )
                  : Padding(
                      key: const ValueKey('actions'),
                      padding: const EdgeInsets.fromLTRB(4, 6, 8, 6),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          GestureDetector(
                            onTap: _startRecording,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 5),
                              child: Icon(Icons.mic_none_rounded, color: iconClr, size: 26),
                            ),
                          ),
                          GestureDetector(
                            onTap: () => _pickImage(ImageSource.gallery),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 5),
                              child: Icon(Icons.photo_outlined, color: iconClr, size: 24),
                            ),
                          ),
                          GestureDetector(
                            onTap: _pickGif,
                            child: Padding(
                              padding: const EdgeInsets.only(left: 5, right: 2),
                              child: Icon(Icons.gif_box_outlined, color: iconClr, size: 28),
                            ),
                          ),
                        ],
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

// ─── Giphy listener ──────────────────────────────────────────────────────────

class _GiphyListener implements GiphyMediaSelectionListener {
  _GiphyListener({required this.onSelect, required this.onDismissed});
  final void Function(GiphyMedia media) onSelect;
  final VoidCallback onDismissed;

  @override
  void onMediaSelect(GiphyMedia media) => onSelect(media);

  @override
  void onDismiss() => onDismissed();
}

// ─── Pulsing red dot for recording indicator ──────────────────────────────────

class _WaveformPainter extends CustomPainter {
  const _WaveformPainter({required this.samples});
  final List<double> samples;

  @override
  void paint(Canvas canvas, Size size) {
    const barW = 2.5;
    const gap  = 2.0;
    const step = barW + gap;
    const minH = 3.0;
    final maxH = size.height * 0.88;
    final cy   = size.height / 2;

    final paint = Paint()
      ..color = _kBlue
      ..strokeWidth = barW
      ..strokeCap = StrokeCap.round;

    final count   = (size.width / step).floor();
    final start   = samples.length > count ? samples.length - count : 0;
    final visible = samples.sublist(start);

    for (int i = 0; i < visible.length; i++) {
      final h = minH + visible[i] * (maxH - minH);
      final x = i * step + barW / 2;
      canvas.drawLine(Offset(x, cy - h / 2), Offset(x, cy + h / 2), paint);
    }
  }

  @override
  bool shouldRepaint(_WaveformPainter old) => old.samples != samples;
}

// ─── Empty conversation ───────────────────────────────────────────────────────

class _EmptyConversation extends StatelessWidget {
  const _EmptyConversation({
    required this.username,
    required this.avatarUrl,
    required this.fullName,
    required this.isLight,
  });
  final String username;
  final String avatarUrl;
  final String fullName;
  final bool isLight;

  @override
  Widget build(BuildContext context) {
    final name = fullName.isNotEmpty ? fullName : username;
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          _avatar(username: username, url: avatarUrl, radius: 44, isLight: isLight),
          const SizedBox(height: 14),
          Text(
            name,
            style: TextStyle(
              color: isLight ? Colors.black : Colors.white,
              fontSize: 18,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 4),
          Text('@$username', style: TextStyle(color: isLight ? _kSubLgt : _kSubDark, fontSize: 14)),
          const SizedBox(height: 20),
          Text(
            AppLocalizations.of(context).sayHi,
            style: TextStyle(color: isLight ? _kSubLgt : _kSubDark, fontSize: 14),
          ),
        ],
      ),
    );
  }
}

// ─── Shared post card ─────────────────────────────────────────────────────────

/// What a shared post becomes once the original is deleted.
///
/// Deliberately keeps the card's footprint rather than vanishing: the message
/// was sent, and a chat that silently loses a bubble reads as a bug. It is also
/// not tappable — there is nothing left to open.
class _DeletedPostCard extends StatelessWidget {
  const _DeletedPostCard({required this.isLight});
  final bool isLight;

  @override
  Widget build(BuildContext context) {
    final border = isLight ? const Color(0xffdbdbdb) : const Color(0xff363636);
    final ink = isLight ? _kSubLgt : _kSubDark;

    return Container(
      width: _SharedPostCard._kCardWidth,
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 26),
      decoration: BoxDecoration(
        color: isLight ? const Color(0xfff1f2f4) : const Color(0xff1c1c1e),
        border: Border.all(color: border),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.block_rounded, size: 26, color: ink),
          const SizedBox(height: 10),
          Text(
            AppLocalizations.of(context).postDeleted,
            textAlign: TextAlign.center,
            style: TextStyle(color: ink, fontSize: 13, fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }
}

/// A `/media/...` path as an absolute URL. Shared-post snapshots carry media
/// paths exactly as the server sent them, and an image widget cannot resolve a
/// bare path.
String _absoluteMediaUrl(String url) =>
    url.startsWith('/') ? '$apiBaseUrl$url' : url;

class _SharedPostCard extends StatelessWidget {
  const _SharedPostCard({
    required this.data,
    required this.isLight,
    required this.onTap,
    required this.token,
  });
  final Map<String, dynamic> data;
  final bool isLight;
  final VoidCallback? onTap;
  final String token;

  static const _kCardWidth = 210.0;

  @override
  Widget build(BuildContext context) {
    final postId = (data['id'] as num?)?.toInt() ?? 0;
    // Repaints the moment the lookup comes back, without the whole thread
    // having to rebuild for it.
    return ValueListenableBuilder<int>(
      valueListenable: DeletedPosts.revision,
      builder: (context, _, _) => DeletedPosts.isDeleted(postId)
          ? _DeletedPostCard(isLight: isLight)
          : _card(context),
    );
  }

  Widget _card(BuildContext context) {
    final author         = data['author']?.toString() ?? '';
    final avatarUrl      = data['avatarUrl']?.toString() ?? '';
    final authorVerified = data['authorVerified'] == true;
    final text           = data['text']?.toString() ?? '';
    // Back-compat: posts shared before the `media` field existed only ever
    // carried a flat `imageUrl` — that's why videos/GIFs used to show up
    // blank, since imageUrl is only ever populated for plain image posts.
    final media     = data['media'] as Map?;
    final mediaType = media?['type']?.toString() ?? (data['imageUrl'] != null ? 'image' : '');
    final mediaUrl  = (media?['url'] ?? data['imageUrl'])?.toString() ?? '';
    final isVideo   = mediaType == 'video';
    // The server takes a still off every video it re-encodes, so a shared
    // video no longer has to be a black square here.
    final thumbUrl  = media?['thumbUrl']?.toString() ?? '';
    final pollOptions = (data['poll'] as Map?)?['options'] as List? ?? const [];

    final cardBg    = isLight ? Colors.white : const Color(0xff1c1c1e);
    final border    = isLight ? const Color(0xffdbdbdb) : const Color(0xff363636);
    final textClr   = isLight ? Colors.black : Colors.white;
    final sub       = isLight ? _kSubLgt : _kSubDark;
    final avatarBase = avatarUrl.isNotEmpty ? _imgProvider(avatarUrl) : null;
    final avatarImg = avatarBase == null ? null : ResizeImage(avatarBase, width: 288);
    final mediaBytes = mediaUrl.isNotEmpty ? _dataUrlBytes(mediaUrl) : null;

    // A real photo/video always wins; otherwise synthesize a "photo-styled"
    // graphic from whatever content the post actually has (poll or text)
    // instead of leaving the square blank — a poll or caption preview is
    // shown inside that graphic, so the plain-text caption below is skipped
    // in those cases to avoid repeating the same content twice.
    final Widget mediaArea;
    final bool showCaptionBelow;
    if (mediaUrl.isNotEmpty) {
      mediaArea = AspectRatio(
        aspectRatio: 1,
        child: isVideo
            // A still plus a play badge, never a live player: decoding video
            // for a chat thumbnail is not worth it, and Instagram's own DM
            // preview is a static frame too. The still comes from the server
            // (PostMedia.thumb_url); the black square is the fallback for
            // videos shared before posters existed.
            ? Stack(
                fit: StackFit.expand,
                alignment: Alignment.center,
                children: [
                  ColoredBox(color: Colors.black),
                  if (thumbUrl.isNotEmpty)
                    CachedNetworkImage(
                      imageUrl: _absoluteMediaUrl(thumbUrl),
                      cacheManager: imageCacheManager,
                      fit: BoxFit.cover,
                      memCacheWidth: 630,
                      fadeInDuration: Duration.zero,
                      errorWidget: (_, _, _) => const SizedBox.shrink(),
                    ),
                  const Icon(Icons.play_arrow_rounded,
                      color: Colors.white, size: 44),
                ],
              )
            : (mediaBytes != null
                ? Image.memory(mediaBytes, fit: BoxFit.cover, cacheWidth: 630)
                : CachedNetworkImage(
                    imageUrl: mediaUrl,
                    cacheManager: imageCacheManager,
                    fit: BoxFit.cover,
                    memCacheWidth: 630, // ~210 logical px card × 3.0 max DPR
                    fadeInDuration: Duration.zero,
                  )),
      );
      showCaptionBelow = true;
    } else if (pollOptions.isNotEmpty) {
      mediaArea = _SharedPollGraphic(
        question: text,
        options: pollOptions.cast<Map>(),
        isLight: isLight,
      );
      showCaptionBelow = false;
    } else if (text.isNotEmpty && firstUrl(text) != null) {
      // A post that is just a link — very often a TikTok or a reel. Show what
      // the link *is* rather than its URL as text.
      mediaArea = _SharedLinkGraphic(
        url: firstUrl(text)!,
        token: token,
        text: text,
      );
      showCaptionBelow = false;
    } else if (text.isNotEmpty) {
      mediaArea = _SharedTextGraphic(text: text);
      showCaptionBelow = false;
    } else {
      mediaArea = Container(
        height: _kCardWidth,
        color: isLight ? const Color(0xfff2f2f2) : const Color(0xff262626),
        alignment: Alignment.center,
        child: Icon(Icons.image_outlined, color: sub, size: 36),
      );
      showCaptionBelow = false;
    }

    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: _kCardWidth,
        decoration: BoxDecoration(
          color: cardBg,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: border),
        ),
        clipBehavior: Clip.hardEdge,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // ── header: avatar + username, like Instagram's shared-post bubble ──
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 9, 10, 8),
              child: Row(
                children: [
                  CircleAvatar(
                    radius: 11,
                    backgroundColor: isLight ? const Color(0xffe6e9ef) : const Color(0xff3a3a3a),
                    backgroundImage: avatarImg,
                    child: avatarImg == null
                        ? Text(
                            initialFor(author),
                            style: TextStyle(fontSize: 9, color: textClr, fontWeight: FontWeight.w700),
                          )
                        : null,
                  ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      author,
                      style: TextStyle(color: textClr, fontWeight: FontWeight.w600, fontSize: 13),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (authorVerified) ...[
                    const SizedBox(width: 3),
                    const Icon(Icons.verified_rounded, size: 13, color: _kBlue),
                  ],
                ],
              ),
            ),
            // ── square media (or a synthesized poll/text graphic) ──
            mediaArea,
            if (showCaptionBelow && text.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
                child: Text(
                  text,
                  style: TextStyle(color: sub, fontSize: 12.5, height: 1.3),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              )
            else
              const SizedBox(height: 10),
          ],
        ),
      ),
    );
  }
}

// A "photo-styled" stand-in for a shared poll post — since there's no real
// photo to show, this renders the question + up to 3 option bars (sized by
// vote share, like the real feed poll's result view) inside the same square
// slot a photo/video would otherwise occupy.
class _SharedPollGraphic extends StatelessWidget {
  const _SharedPollGraphic({required this.question, required this.options, required this.isLight});
  final String question;
  final List<Map> options;
  final bool isLight;

  static const _kAccent = Color(0xff1479ff);

  @override
  Widget build(BuildContext context) {
    final shown   = options.take(4).toList();
    final total   = shown.fold<int>(0, (s, o) => s + ((o['votes'] as num?)?.toInt() ?? 0));
    final bg      = isLight ? const Color(0xfff5f5f5) : const Color(0xff141414);
    final textClr = isLight ? const Color(0xff000000) : Colors.white;
    final subClr  = isLight ? const Color(0xff888888) : const Color(0xff7a7a7a);
    final divClr  = isLight ? const Color(0xffe2e2e2) : const Color(0xff2c2c2c);

    return Container(
      width: double.infinity,
      color: bg,
      padding: const EdgeInsets.fromLTRB(13, 12, 13, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              const Icon(Icons.poll_rounded, size: 12, color: _kAccent),
              const SizedBox(width: 4),
              Text(
                AppLocalizations.of(context).pollLabel,
                style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: _kAccent, letterSpacing: 0.5),
              ),
            ],
          ),
          if (question.isNotEmpty) ...[
            const SizedBox(height: 5),
            Text(
              question,
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: textClr, height: 1.25),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ],
          const SizedBox(height: 10),
          for (final o in shown) ...[
            _row(o, total, textClr, subClr),
            if (o != shown.last) Divider(height: 1, thickness: 0.5, color: divClr),
          ],
          const SizedBox(height: 8),
        ],
      ),
    );
  }

  Widget _row(Map option, int total, Color textClr, Color subClr) {
    final votes   = (option['votes'] as num?)?.toInt() ?? 0;
    final fraction = total > 0 ? votes / total : 0.0;
    final pct     = total > 0 ? (fraction * 100).round() : 0;
    final optText = option['text']?.toString() ?? '';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          Expanded(
            child: Text(optText,
              style: TextStyle(fontSize: 12, color: textClr, fontWeight: FontWeight.w500),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: 8),
          Text('$pct%', style: TextStyle(fontSize: 11, color: subClr, fontWeight: FontWeight.w600)),
        ],
      ),
    );
  }
}

/// The square graphic for a shared post whose content is a link.
///
/// Posts here are often just a pasted TikTok or reel, and rendering the raw
/// URL as text told the recipient nothing. This shows the link's own
/// thumbnail, falling back to the text graphic when there isn't one.
class _SharedLinkGraphic extends StatefulWidget {
  const _SharedLinkGraphic({
    required this.url,
    required this.token,
    required this.text,
  });

  final String url;
  final String token;
  final String text;

  @override
  State<_SharedLinkGraphic> createState() => _SharedLinkGraphicState();
}

class _SharedLinkGraphicState extends State<_SharedLinkGraphic> {
  LinkPreviewData? _data;
  bool _resolved = false;

  Timer? _retry;
  int _attempts = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _retry?.cancel();
    super.dispose();
  }

  void _load() {
    final service = LinkPreviewService.instance;
    if (service.isCached(widget.url)) {
      _data = service.cached(widget.url);
      _resolved = true;
      return;
    }
    if (widget.token.isEmpty) return;
    service.fetch(widget.url, widget.token).then((data) {
      if (!mounted) return;
      // Same reasoning as LinkPreviewCard: only a recorded null means the
      // link has no card. Anything else is a request that failed, and giving
      // up on it leaves the thumbnail missing until the chat is reopened.
      final answered = data != null || service.isCached(widget.url);
      if (answered || _attempts >= 3) {
        setState(() {
          _data = data;
          _resolved = true;
        });
        return;
      }
      _retry = Timer(Duration(seconds: 2 * (1 << _attempts++)), () {
        if (mounted) _load();
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    final data = _data;
    // Until it resolves — and if it never does — the text graphic is still a
    // better placeholder than an empty square.
    if (!_resolved || data == null || data.imageUrl.isEmpty) {
      return _SharedTextGraphic(text: widget.text);
    }
    return AspectRatio(
      aspectRatio: 1,
      child: Stack(
        fit: StackFit.expand,
        children: [
          CachedNetworkImage(
            imageUrl: data.imageUrl,
            cacheManager: imageCacheManager,
            fit: BoxFit.cover,
            memCacheWidth: 630, // ~210 logical px card × 3.0 max DPR
            fadeInDuration: Duration.zero,
            errorWidget: (_, _, _) => _SharedTextGraphic(text: widget.text),
          ),
          if (data.isVideo)
            Center(
              child: Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.45),
                  shape: BoxShape.circle,
                  border: Border.all(
                      color: Colors.white.withValues(alpha: 0.9), width: 1.5),
                ),
                child: const Padding(
                  padding: EdgeInsets.only(left: 3),
                  child: Icon(Icons.play_arrow_rounded,
                      color: Colors.white, size: 26),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _SharedTextGraphic extends StatelessWidget {
  const _SharedTextGraphic({required this.text});
  final String text;

  @override
  Widget build(BuildContext context) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    final bg      = isLight ? const Color(0xfff5f5f5) : const Color(0xff141414);
    final textClr = isLight ? const Color(0xff000000) : Colors.white;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(15, 12, 13, 12),
      decoration: BoxDecoration(
        color: bg,
        border: const Border(left: BorderSide(color: Color(0xff1479ff), width: 3)),
      ),
      child: Text(
        text,
        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: textClr, height: 1.45),
        maxLines: 5,
        overflow: TextOverflow.ellipsis,
      ),
    );
  }
}

// ─── Swipe-to-reply wrapper ───────────────────────────────────────────────────

class _SwipeToReply extends StatefulWidget {
  const _SwipeToReply({
    required this.child,
    required this.onReply,
    required this.isLight,
    this.reverse = false,
  });
  final Widget child;
  final VoidCallback onReply;
  final bool isLight;
  final bool reverse; // true → swipe left (own messages)

  @override
  State<_SwipeToReply> createState() => _SwipeToReplyState();
}

class _SwipeToReplyState extends State<_SwipeToReply> with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  double _offset = 0;
  bool _triggered = false;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(vsync: this, duration: const Duration(milliseconds: 250));
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _onDragUpdate(DragUpdateDetails d) {
    // For reverse (left-swipe), invert dx so offset is always positive internally.
    final delta = widget.reverse ? -d.delta.dx : d.delta.dx;
    if (delta < 0 && _offset <= 0) return;
    final newOffset = (_offset + delta).clamp(0.0, 72.0);
    setState(() => _offset = newOffset);
    if (_offset >= 56 && !_triggered) {
      _triggered = true;
      HapticFeedback.lightImpact();
      widget.onReply();
    }
  }

  void _onDragEnd(DragEndDetails _) {
    _triggered = false;
    final startOffset = _offset;
    _ctrl.reset();
    final anim = Tween<double>(begin: startOffset, end: 0)
        .animate(CurvedAnimation(parent: _ctrl, curve: Curves.easeOut));
    anim.addListener(() { if (mounted) setState(() => _offset = anim.value); });
    _ctrl.forward();
  }

  @override
  Widget build(BuildContext context) {
    final progress   = (_offset / 56).clamp(0.0, 1.0);
    final translate  = widget.reverse ? -_offset : _offset;
    final iconCircle = Container(
      width: 28, height: 28,
      decoration: BoxDecoration(
        color: widget.isLight ? const Color(0xffe0e0e0) : const Color(0xff3a3a3a),
        shape: BoxShape.circle,
      ),
      child: Icon(Icons.reply_rounded, size: 16,
          color: widget.isLight ? Colors.black54 : Colors.white54),
    );
    return GestureDetector(
      onHorizontalDragUpdate: _onDragUpdate,
      onHorizontalDragEnd: _onDragEnd,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          if (widget.reverse)
            Positioned(
              right: _offset - 36,
              top: 0, bottom: 0,
              child: Center(
                child: Opacity(
                  opacity: progress,
                  child: Transform.scale(scale: 0.7 + progress * 0.3, child: iconCircle),
                ),
              ),
            )
          else
            Positioned(
              left: _offset - 36,
              top: 0, bottom: 0,
              child: Center(
                child: Opacity(
                  opacity: progress,
                  child: Transform.scale(scale: 0.7 + progress * 0.3, child: iconCircle),
                ),
              ),
            ),
          Transform.translate(
            offset: Offset(translate, 0),
            child: widget.child,
          ),
        ],
      ),
    );
  }
}

// ─── Reply message bubble (quote + reply text) ────────────────────────────────

class _ReplyMessageBubble extends StatelessWidget {
  const _ReplyMessageBubble({
    required this.replyData,
    required this.mine,
    required this.isLast,
    required this.isLight,
    required this.token,
    this.onTapQuote,
  });

  final ({String sender, String preview, String text, int? id}) replyData;
  final bool mine;
  final bool isLast;
  final bool isLight;
  final String token;
  final VoidCallback? onTapQuote;

  @override
  Widget build(BuildContext context) {
    final bubbleBg   = mine ? _kBlue : (isLight ? _kOtherLgt : _kOtherDark);
    final textColor  = mine ? Colors.white : (isLight ? Colors.black : Colors.white);
    final quoteBg    = mine
        ? Colors.white.withValues(alpha: 0.18)
        : (isLight ? Colors.black.withValues(alpha: 0.07) : Colors.white.withValues(alpha: 0.10));
    final senderClr  = mine ? Colors.white : _kBlue;
    final previewClr = mine
        ? Colors.white.withValues(alpha: 0.68)
        : (isLight ? Colors.black54 : Colors.white54);

    return ClipRRect(
      borderRadius: _bubbleRadius(mine, isLast),
      child: Container(
        color: bubbleBg,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // ── quoted block ─────────────────────────────────────────
            GestureDetector(
              onTap: onTapQuote,
              child: Container(
                width: double.infinity,
                color: quoteBg,
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      replyData.sender,
                      style: TextStyle(color: senderClr, fontSize: 12.5, fontWeight: FontWeight.w700),
                    ),
                    if (replyData.preview.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        replyData.preview,
                        style: TextStyle(color: previewClr, fontSize: 12.5, height: 1.3),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ],
                ),
              ),
            ),
            // ── reply text ───────────────────────────────────────────
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  RichText(
                    text: TextSpan(
                      children: buildLinkSpans(
                        replyData.text,
                        style: TextStyle(color: textColor, fontSize: 15, height: 1.35),
                        linkStyle: mine
                            ? TextStyle(
                                color: textColor,
                                fontSize: 15,
                                height: 1.35,
                                fontWeight: FontWeight.w600,
                                decoration: TextDecoration.underline,
                                decorationColor: Colors.white.withValues(alpha: 0.7),
                              )
                            : const TextStyle(
                                color: Color(0xff3897f0),
                                fontSize: 15,
                                height: 1.35,
                                fontWeight: FontWeight.w600,
                              ),
                      ),
                    ),
                  ),
                  if (firstUrl(replyData.text) case final link?)
                    LinkPreviewCard(
                      url: link,
                      token: token,
                      isLight: isLight,
                      compact: true,
                      onSurface: mine,
                      maxWidth: 260,
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ─── Reply preview bar (shown above composer) ─────────────────────────────────

class _ReplyPreviewBar extends StatelessWidget {
  const _ReplyPreviewBar({required this.replyTo, required this.isLight, required this.onClear});
  final MessageItem replyTo;
  final bool isLight;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final bg      = isLight ? const Color(0xfff2f2f2) : const Color(0xff141414);
    final subClr  = isLight ? _kSubLgt : _kSubDark;
    final divClr  = isLight ? const Color(0xffe0e0e0) : const Color(0xff2a2a2a);

    String preview;
    if (_parseImage(replyTo.text) != null) {
      preview = '📷 Photo';
    } else if (_parseGifUrl(replyTo.text) != null) {
      preview = '🎞 GIF';
    } else if (_parseVoice(replyTo.text) != null) {
      preview = '🎤 Voice message';
    } else if (_parsePost(replyTo.text) != null) {
      preview = '📎 Post';
    } else {
      final inner = _parseReply(replyTo.text);
      final raw   = inner != null ? inner.text : replyTo.text;
      preview = raw.length > 80 ? '${raw.substring(0, 80)}…' : raw;
    }

    return Container(
      padding: const EdgeInsets.fromLTRB(16, 8, 4, 8),
      decoration: BoxDecoration(
        color: bg,
        border: Border(top: BorderSide(color: divClr)),
      ),
      child: Row(
        children: [
          Container(
            width: 3,
            height: 36,
            decoration: BoxDecoration(color: _kBlue, borderRadius: BorderRadius.circular(1.5)),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(AppLocalizations.of(context).replyingToUser(replyTo.sender),
                    style: const TextStyle(
                        color: _kBlue, fontSize: 12, fontWeight: FontWeight.w700)),
                const SizedBox(height: 2),
                Text(preview,
                    style: TextStyle(color: subClr, fontSize: 12),
                    maxLines: 1, overflow: TextOverflow.ellipsis),
              ],
            ),
          ),
          IconButton(
            icon: Icon(Icons.close_rounded, size: 20, color: subClr),
            padding: const EdgeInsets.all(8),
            onPressed: onClear,
          ),
        ],
      ),
    );
  }
}

class _EditPreviewBar extends StatelessWidget {
  const _EditPreviewBar({required this.editingMessage, required this.isLight, required this.onClear});
  final MessageItem editingMessage;
  final bool isLight;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final bg     = isLight ? const Color(0xfff2f2f2) : const Color(0xff141414);
    final subClr = isLight ? _kSubLgt : _kSubDark;
    final divClr = isLight ? const Color(0xffe0e0e0) : const Color(0xff2a2a2a);
    final text   = editingMessage.text;
    final preview = text.length > 80 ? '${text.substring(0, 80)}…' : text;

    return Container(
      padding: const EdgeInsets.fromLTRB(16, 8, 4, 8),
      decoration: BoxDecoration(
        color: bg,
        border: Border(top: BorderSide(color: divClr)),
      ),
      child: Row(
        children: [
          Container(
            width: 3, height: 36,
            decoration: BoxDecoration(
              color: const Color(0xffffb800),
              borderRadius: BorderRadius.circular(1.5),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  AppLocalizations.of(context).editingMessage,
                  style: const TextStyle(color: Color(0xffffb800), fontSize: 12, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 2),
                Text(preview, style: TextStyle(color: subClr, fontSize: 12),
                    maxLines: 1, overflow: TextOverflow.ellipsis),
              ],
            ),
          ),
          IconButton(
            icon: Icon(Icons.close_rounded, size: 20, color: subClr),
            padding: const EdgeInsets.all(8),
            onPressed: onClear,
          ),
        ],
      ),
    );
  }
}

// ─── Reaction picker overlay ──────────────────────────────────────────────────

const _kQuickEmojis = ['❤️', '😂', '😮', '😢', '😡', '👍'];

// (overlay removed — long-press now opens bottom sheet)
class _ReactionPickerOverlay extends StatelessWidget {
  const _ReactionPickerOverlay({
    required this.pos,
    required this.screenSize,
    required this.onSelect,
    required this.onMore,
  }) : current = null;

  final Offset pos;
  final Size screenSize;
  final String? current;
  final ValueChanged<String> onSelect;
  final VoidCallback onMore;

  @override
  Widget build(BuildContext context) {
    const pickerW = 292.0;
    const pickerH = 52.0;
    const margin = 12.0;

    double left = pos.dx - pickerW / 2;
    left = left.clamp(margin, screenSize.width - pickerW - margin);

    double top = pos.dy - pickerH - 16;
    if (top < margin + MediaQuery.of(context).padding.top) {
      top = pos.dy + 16;
    }

    return Material(
      color: Colors.transparent,
      child: Stack(
        children: [
          Positioned(
            left: left,
            top: top,
            child: _ReactionPill(
              current: current,
              onSelect: onSelect,
              onMore: onMore,
            ),
          ),
        ],
      ),
    );
  }
}

class _ReactionPill extends StatefulWidget {
  const _ReactionPill({required this.current, required this.onSelect, required this.onMore});
  final String? current;
  final ValueChanged<String> onSelect;
  final VoidCallback onMore;

  @override
  State<_ReactionPill> createState() => _ReactionPillState();
}

class _ReactionPillState extends State<_ReactionPill> with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  late final Animation<double> _scale;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(vsync: this, duration: const Duration(milliseconds: 200));
    _scale = CurvedAnimation(parent: _ctrl, curve: Curves.easeOutBack);
    _ctrl.forward();
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ScaleTransition(
      scale: _scale,
      alignment: Alignment.bottomCenter,
      child: Container(
        height: 52,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: const Color(0xff2c2c2e),
          borderRadius: BorderRadius.circular(30),
          boxShadow: const [BoxShadow(color: Colors.black45, blurRadius: 16, offset: Offset(0, 4))],
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final emoji in _kQuickEmojis)
              _EmojiBtn(
                emoji: emoji,
                selected: widget.current == emoji,
                onTap: () => widget.onSelect(emoji),
              ),
            Container(width: 1, height: 28, color: Colors.white12, margin: const EdgeInsets.symmetric(horizontal: 4)),
            _MoreBtn(onTap: widget.onMore),
          ],
        ),
      ),
    );
  }
}

class _EmojiBtn extends StatefulWidget {
  const _EmojiBtn({required this.emoji, required this.selected, required this.onTap});
  final String emoji;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_EmojiBtn> createState() => _EmojiBtnState();
}

class _EmojiBtnState extends State<_EmojiBtn> with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  late final Animation<double> _scale;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(vsync: this, duration: const Duration(milliseconds: 120), lowerBound: 0.8, upperBound: 1.0, value: 1.0);
    _scale = _ctrl;
  }

  @override
  void dispose() { _ctrl.dispose(); super.dispose(); }

  Future<void> _press() async {
    await _ctrl.reverse();
    widget.onTap();
    _ctrl.forward();
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: _press,
      child: ScaleTransition(
        scale: _scale,
        child: Container(
          width: 36,
          height: 36,
          margin: const EdgeInsets.symmetric(horizontal: 2),
          decoration: widget.selected
              ? BoxDecoration(color: Colors.white12, shape: BoxShape.circle)
              : null,
          child: Center(child: Text(widget.emoji, style: const TextStyle(fontSize: 22))),
        ),
      ),
    );
  }
}

class _MoreBtn extends StatelessWidget {
  const _MoreBtn({required this.onTap});
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 36,
        height: 36,
        margin: const EdgeInsets.only(left: 2),
        decoration: const BoxDecoration(color: Colors.white12, shape: BoxShape.circle),
        child: const Icon(Icons.add_rounded, color: Colors.white, size: 20),
      ),
    );
  }
}

// ─── Full emoji picker ────────────────────────────────────────────────────────

const _kAllEmojis = [
  '😀','😃','😄','😁','😆','😅','🤣','😂','🙂','🙃','😉','😊','😇','🥰','😍','🤩','😘','😗','☺️','😚','😙',
  '😋','😛','😜','🤪','😝','🤑','🤗','🤭','🤫','🤔','🤐','🤨','😐','😑','😶','😏','😒','🙄','😬','🤥',
  '😔','😪','🤤','😴','😷','🤒','🤕','🤢','🤧','🥵','🥶','😵','🤯','🤠','🥳','😎','🤓','🧐',
  '😕','😟','🙁','☹️','😮','😯','😲','😳','🥺','😦','😧','😨','😰','😥','😢','😭','😱','😖','😣','😞',
  '😓','😩','😫','🥱','😤','😡','😠','🤬','😈','👿','💀','☠️','💩','🤡','👹','👺','👻','👽','👾','🤖',
  '😺','😸','😹','😻','😼','😽','🙀','😿','😾',
  '👍','👎','👊','✊','🤛','🤜','🤞','✌️','🤟','🤘','👌','🤌','🤏','👈','👉','👆','👇','☝️','👋','🤚',
  '🖐️','✋','🖖','💪','🦾','🙏','🤝','👏','🙌','🤲','🫶','❤️','🧡','💛','💚','💙','💜','🖤','🤍','🤎',
  '💔','❣️','💕','💞','💓','💗','💖','💘','💝','💟','☮️','✝️','☪️','🕉️','✡️','🔯','🕎','☯️','☦️','🛐',
  '🎉','🎊','🎈','🎁','🎀','🎗️','🏆','🥇','🥈','🥉','🎖️','🏅','🎯','🎮','🎲','🎭','🎬','🎤','🎧','🎸',
  '🔥','💫','⭐','🌟','✨','💥','🌈','☀️','🌙','⚡','❄️','🌊','💧','🌸','🌺','🌹','🍀','🌿','🍃',
  '🐶','🐱','🐭','🐹','🐰','🦊','🐻','🐼','🐨','🐯','🦁','🐮','🐷','🐸','🐵','🙈','🙉','🙊',
  '🍕','🍔','🌮','🍣','🍜','🍦','🎂','🍰','🧁','🍩','🍪','🍫','🍬','🍭','🥂','🍺','☕','🧃',
  '🚀','✈️','🚗','🚕','🏠','🏖️','🏝️','⛰️','🌏','🗺️','🧳','📸','📱','💻','⌚','🎒','👓','👑',
];

// ─── Offline banners ──────────────────────────────────────────────────────────

class _InboxOfflineBanner extends StatelessWidget {
  const _InboxOfflineBanner();

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
      color: const Color(0xff2a2a2a),
      child: Row(
        children: [
          const Icon(Icons.wifi_off_rounded, size: 13, color: Color(0xff8e8e8e)),
          const SizedBox(width: 6),
          Text(
            AppLocalizations.of(context).noInternet,
            style: const TextStyle(color: Color(0xff8e8e8e), fontSize: 12, fontWeight: FontWeight.w500),
          ),
        ],
      ),
    );
  }
}

class _ConvOfflineBanner extends StatelessWidget {
  const _ConvOfflineBanner({required this.isLight});
  final bool isLight;

  @override
  Widget build(BuildContext context) {
    final subClr = isLight ? _kSubLgt : _kSubDark;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
      color: isLight ? const Color(0xfff0f0f0) : const Color(0xff141414),
      child: Row(
        children: [
          Icon(Icons.wifi_off_rounded, size: 13, color: subClr),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              AppLocalizations.of(context).noInternet,
              style: TextStyle(color: subClr, fontSize: 12, fontWeight: FontWeight.w500),
            ),
          ),
        ],
      ),
    );
  }
}

class _FullEmojiPicker extends StatelessWidget {
  const _FullEmojiPicker({required this.onSelect, this.scrollController});
  final ValueChanged<String> onSelect;
  final ScrollController? scrollController;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Text(AppLocalizations.of(context).emojis, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w700, fontSize: 15)),
          ),
          Flexible(
            child: GridView.builder(
              controller: scrollController,
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 16),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 8,
                mainAxisSpacing: 4,
                crossAxisSpacing: 4,
                childAspectRatio: 1,
              ),
              itemCount: _kAllEmojis.length,
              itemBuilder: (_, i) => GestureDetector(
                onTap: () => onSelect(_kAllEmojis[i]),
                child: Center(child: Text(_kAllEmojis[i], style: const TextStyle(fontSize: 24))),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ─── Photo preview ────────────────────────────────────────────────────────────

/// What you see between picking a photo and sending it: the photo, how long
/// it should live, and send.
///
/// The lifetime is one button that cycles, the way Instagram's does — view
/// once, allow replay, keep in chat — rather than three controls competing
/// for the bottom of a picture. Whatever it says when you hit send is what
/// the server is told and what it enforces; the modes are no longer a label
/// on a message nobody could read.
class _PhotoPreviewPage extends StatefulWidget {
  const _PhotoPreviewPage({required this.bytes, required this.onSend});
  final Uint8List bytes;
  final void Function(_PhotoMode mode) onSend;
  @override
  State<_PhotoPreviewPage> createState() => _PhotoPreviewPageState();
}

class _PhotoPreviewPageState extends State<_PhotoPreviewPage> {
  _PhotoMode _mode = _PhotoMode.keep;

  /// One press, one step round the ring — the whole point of the control.
  void _cycleMode() {
    setState(() {
      _mode = switch (_mode) {
        _PhotoMode.keep => _PhotoMode.once,
        _PhotoMode.once => _PhotoMode.replay,
        _PhotoMode.replay => _PhotoMode.keep,
      };
    });
  }

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          // The photo, whole and uncropped — what you are about to send, at
          // the size the screen allows and nothing else on top of it.
          Positioned.fill(
            child: Padding(
              padding: EdgeInsets.only(
                top: pad.top + 64,
                bottom: pad.bottom + 96,
              ),
              child: Center(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(18),
                  child: Image.memory(widget.bytes, fit: BoxFit.contain),
                ),
              ),
            ),
          ),

          // Close, top-left. On its own, because leaving is the only thing
          // you might want before you have decided anything.
          Positioned(
            top: pad.top + 10,
            left: 8,
            child: _PhotoIconButton(
              icon: Icons.close_rounded,
              onTap: () => Navigator.of(context).pop(),
            ),
          ),

          // Lifetime and send. There is deliberately no "save to gallery"
          // here: a photo you are about to send — possibly as view-once — has
          // no business offering a one-tap copy to the camera roll.
          Positioned(
            left: 20,
            right: 20,
            bottom: pad.bottom + 20,
            child: Row(
              children: [
                Expanded(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: _PhotoModeButton(mode: _mode, onTap: _cycleMode),
                  ),
                ),
                const SizedBox(width: 12),
                GestureDetector(
                  onTap: () {
                    Navigator.of(context).pop();
                    widget.onSend(_mode);
                  },
                  child: Container(
                    width: 56,
                    height: 56,
                    decoration: const BoxDecoration(
                      color: _kBlue,
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.arrow_upward_rounded,
                      color: Colors.white,
                      size: 26,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// The lifetime control: one pill that steps through the three modes.
///
/// A single cycling button rather than a row of options, which is both how
/// Instagram does it and the only version that fits under a photo without
/// crowding it. The icon carries the meaning at a glance — a "1" for the one
/// viewing, a replay arrow for the second, a chat bubble for the photo that
/// simply stays — and the label spells it out.
class _PhotoModeButton extends StatelessWidget {
  const _PhotoModeButton({required this.mode, required this.onTap});
  final _PhotoMode mode;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final (IconData icon, String label) = switch (mode) {
      _PhotoMode.once => (Icons.looks_one_rounded, l10n.photoViewOnce),
      _PhotoMode.replay => (Icons.replay_rounded, l10n.photoAllowReplay),
      _PhotoMode.keep => (Icons.chat_bubble_rounded, l10n.photoKeepInChat),
    };
    // "Keep in chat" is the default and the unremarkable one; the two that
    // change what the recipient gets are filled in, so a photo about to
    // disappear never looks like an ordinary one.
    final temporary = mode != _PhotoMode.keep;

    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        height: 44,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        decoration: BoxDecoration(
          color: temporary ? Colors.white : Colors.white.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(22),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 18, color: temporary ? Colors.black : Colors.white),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: temporary ? Colors.black : Colors.white,
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// A round, faintly-filled glyph — legible over a photo of any colour without
/// putting a solid button in front of it.
class _PhotoIconButton extends StatelessWidget {
  const _PhotoIconButton({required this.icon, required this.onTap});
  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        width: 44,
        height: 44,
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.14),
          shape: BoxShape.circle,
        ),
        child: Icon(icon, color: Colors.white, size: 24),
      ),
    );
  }
}

