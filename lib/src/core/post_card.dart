import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:gal/gal.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'http_client.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:video_player/video_player.dart';
import 'package:visibility_detector/visibility_detector.dart';

import '../../l10n/app_localizations.dart';
import 'avatar_store.dart';
import 'api.dart';
import 'icons.dart';
import 'link_preview.dart';
import 'media_cache.dart';
import 'mentions.dart';
import 'models.dart';

// ── Shared helpers ────────────────────────────────────────────────────────────

// Persists mute preference across feed and fullscreen players.
final _globalMuted = ValueNotifier<bool>(true);

final _avatarCache = <String, Uint8List?>{};

Uint8List? decodeAvatarUrl(String rawValue) {
  // Anything still carrying the URL of an avatar that has since been replaced
  // gets the new one — the alternative is refetching every post, comment and
  // conversation the moment somebody changes their picture.
  final value = AvatarStore.replacementFor(rawValue) ?? rawValue;
  if (!value.startsWith('data:')) return null;
  if (_avatarCache.containsKey(value)) return _avatarCache[value];
  final comma = value.indexOf(',');
  Uint8List? result;
  if (comma >= 0) {
    try {
      result = base64Decode(value.substring(comma + 1));
    } catch (_) {}
  }
  _avatarCache[value] = result;
  return result;
}

/// The image for someone's avatar, whichever form the server sent.
///
/// Avatars used to always be base64 inside the JSON, so every screen decoded
/// them directly. That is what made a payload grow with the number of people
/// it mentioned — a data URL cannot be cached, cannot be fetched alongside the
/// list, and barely compresses. Newer servers send a URL instead, and this is
/// the one place that knows the difference.
///
/// Returns null when there is no picture, which is the caller's cue to draw
/// initials.
ImageProvider? avatarProvider(String username, String rawUrl) {
  final resolved = AvatarStore.resolve(username, rawUrl);
  if (resolved.isEmpty) return null;
  if (resolved.startsWith('data:')) {
    final bytes = decodeAvatarUrl(resolved);
    return bytes == null ? null : ResizeImage(MemoryImage(bytes), width: 288);
  }
  final url = resolved.startsWith('/') ? '$apiBaseUrl$resolved' : resolved;
  return ResizeImage(CachedNetworkImageProvider(url), width: 288);
}

String postAge(int minutesAgo, AppLocalizations l10n) {
  if (minutesAgo < 1) return l10n.justNow;
  if (minutesAgo < 60) return l10n.timeMinutes(minutesAgo);
  if (minutesAgo < 1440) return l10n.timeHours(minutesAgo ~/ 60);
  if (minutesAgo < 10080) return l10n.timeDays(minutesAgo ~/ 1440);
  if (minutesAgo < 43200) return l10n.timeWeeks(minutesAgo ~/ 10080);
  if (minutesAgo < 525600) return l10n.timeMonths(minutesAgo ~/ 43200);
  return l10n.timeYears(minutesAgo ~/ 525600);
}

// ── PostShareIcon ─────────────────────────────────────────────────────────────

class PostShareIcon extends StatelessWidget {
  const PostShareIcon({super.key, required this.color, required this.size});
  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) =>
      SizedBox.square(dimension: size, child: CustomPaint(painter: _PostSharePainter(color)));
}

class _PostSharePainter extends CustomPainter {
  const _PostSharePainter(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final sw = size.width * 0.083;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = sw
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final w = size.width;
    final pad = sw / 2 + 0.5;
    final s = (w - 2 * pad) / 24.0;
    Offset p(double x, double y) => Offset(pad + x * s, pad + y * s);
    final rearMid   = p(6,    12);
    final upperRear = p(3.27,  3.13);
    final nose      = p(21.5, 12);
    final lowerRear = p(3.27, 20.88);
    final foldEnd   = p(13.5, 12);
    canvas.drawPath(
      Path()
        ..moveTo(rearMid.dx, rearMid.dy)
        ..lineTo(upperRear.dx, upperRear.dy)
        ..lineTo(nose.dx, nose.dy)
        ..lineTo(lowerRear.dx, lowerRear.dy)
        ..close(),
      paint,
    );
    canvas.drawLine(rearMid, foldEnd, paint);
  }

  @override
  bool shouldRepaint(_PostSharePainter old) => old.color != color;
}

// ── PostAvatar ────────────────────────────────────────────────────────────────

class PostAvatar extends StatelessWidget {
  const PostAvatar({super.key, required this.username, required this.avatarUrl});
  final String username;
  final String avatarUrl;

  @override
  Widget build(BuildContext context) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    final image = avatarProvider(username, avatarUrl);
    return CircleAvatar(
      backgroundColor: isLight ? const Color(0xffe6e9ef) : const Color(0xff2a2a2a),
      foregroundImage: image,
      child: image == null
          ? Text(
              initialFor(username),
              style: TextStyle(color: isLight ? const Color(0xff444444) : Colors.white),
            )
          : null,
    );
  }
}

// ── Private helpers ───────────────────────────────────────────────────────────

// Temp-file cache so the same video data URL isn't decoded + written twice.
final _videoTempCache = <int, String>{};

class _FeedMedia extends StatelessWidget {
  const _FeedMedia({required this.url, this.fit = BoxFit.cover});
  final String url;
  final BoxFit fit;

  @override
  Widget build(BuildContext context) {
    // Downsample the decoded bitmap to the display width in physical pixels.
    // A full-res photo (e.g. 3000×4000) otherwise decodes to a ~48MB ARGB
    // bitmap; capping the decode keeps memory bounded without any visible
    // quality loss for a full-width feed image. Passing only the width lets
    // the decoder preserve the aspect ratio.
    final decodeWidth =
        (MediaQuery.sizeOf(context).width * MediaQuery.devicePixelRatioOf(context))
            .round();

    if (url.startsWith('data:')) {
      final comma = url.indexOf(',');
      if (comma > -1) {
        try {
          return Image.memory(
            base64Decode(url.substring(comma + 1)),
            fit: fit,
            width: double.infinity,
            height: double.infinity,
            cacheWidth: decodeWidth,
          );
        } catch (_) {}
      }
    }
    return CachedNetworkImage(
      imageUrl: url,
      cacheManager: imageCacheManager,
      fit: fit,
      width: double.infinity,
      height: double.infinity,
      memCacheWidth: decodeWidth,
      fadeInDuration: Duration.zero,
      placeholder: (context, _) {
        final isLight = Theme.of(context).brightness == Brightness.light;
        return Container(
          width: double.infinity,
          height: double.infinity,
          color: isLight ? const Color(0xfff0f0f0) : const Color(0xff141414),
          child: const Center(child: CircularProgressIndicator()),
        );
      },
      errorWidget: (context, _, _) {
        final isLight = Theme.of(context).brightness == Brightness.light;
        return Container(
          width: double.infinity,
          height: double.infinity,
          color: isLight ? const Color(0xfff0f0f0) : const Color(0xff141414),
        );
      },
    );
  }
}

/// Stands in for a video the server is still re-encoding.
///
/// Uploads used to be transcoded inside the request that carried them, so a
/// post could not exist before its video did. Now the encode happens in a
/// worker and a fresh post is briefly ahead of its own video — a matter of
/// seconds, but the tile has to say something during them.
///
/// It deliberately does not offer to play anything. The URL does work already
/// (it points at the original upload), but that file can be a hundred
/// megabytes, which is exactly what the re-encode exists to avoid sending down
/// a phone connection.
class _ProcessingMedia extends StatelessWidget {
  const _ProcessingMedia({this.progress = 0});

  /// 0-100 from the server. Zero means "queued, not started" — shown as an
  /// indeterminate spinner, because a hard 0% looks stuck.
  final int progress;

  @override
  Widget build(BuildContext context) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    final ground = isLight ? const Color(0xffe6e9ef) : const Color(0xff1c1c1c);
    final ink = isLight ? const Color(0xff5c6675) : const Color(0xff9aa4b2);

    return ColoredBox(
      color: ground,
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 26,
              height: 26,
              child: CircularProgressIndicator(
                strokeWidth: 2.2,
                value: progress > 0 ? progress / 100 : null,
                valueColor: AlwaysStoppedAnimation<Color>(ink),
              ),
            ),
            const SizedBox(height: 14),
            Text(
              progress > 0
                  ? AppLocalizations.of(context).videoProcessingPercent(progress)
                  : AppLocalizations.of(context).videoProcessing,
              style: TextStyle(
                color: ink,
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ── Video player widget ───────────────────────────────────────────────────────
// Feed mode: auto-plays muted, tap opens fullscreen.
// Fullscreen mode: auto-plays muted, tap toggles controls overlay with
// play/pause, seek bar, time counter, and mute button.

class _FeedVideoPlayer extends StatefulWidget {
  const _FeedVideoPlayer({
    required this.url,
    this.thumbUrl = '',
    this.onTap,
    this.fullscreen = false,
    this.onDoubleTap,
  });
  final String url;

  /// A still from the video, shown while the video itself is still arriving.
  ///
  /// The server generates one for every upload, and until now nothing used it:
  /// a video in the feed was a black rectangle with a spinner until enough of
  /// a multi-megabyte file had downloaded to initialise the player. The poster
  /// is a few tens of kilobytes and appears almost at once, so the feed looks
  /// finished while the video is still on its way.
  final String thumbUrl;
  final VoidCallback? onTap; // feed: opens fullscreen; null in fullscreen mode
  final bool fullscreen;
  final VoidCallback? onDoubleTap;

  @override
  State<_FeedVideoPlayer> createState() => _FeedVideoPlayerState();
}

class _FeedVideoPlayerState extends State<_FeedVideoPlayer> {
  VideoPlayerController? _ctrl;
  bool _ready = false;
  bool _failed = false;
  bool _muted = _globalMuted.value;
  bool _showControls = false;
  Timer? _hideTimer;

  // Video is only fetched/decoded once it's actually about to be on screen,
  // and playback is suspended while scrolled away — this keeps the feed from
  // downloading or decoding videos the user never actually looks at.
  final _visibilityKey = UniqueKey();
  bool _initStarted = false;
  bool _autoPaused = false;

  @override
  void initState() {
    super.initState();
    _globalMuted.addListener(_onGlobalMuteChanged);
  }

  void _onGlobalMuteChanged() {
    final newMuted = _globalMuted.value;
    if (_muted == newMuted) return;
    setState(() => _muted = newMuted);
    _ctrl?.setVolume(newMuted ? 0 : 1);
  }

  void _onVisibilityChanged(VisibilityInfo info) {
    if (!_initStarted && info.visibleFraction > 0) {
      _initStarted = true;
      _init();
      return;
    }
    final ctrl = _ctrl;
    if (ctrl == null || !_ready) return;
    if (info.visibleFraction < 0.1) {
      if (ctrl.value.isPlaying) {
        _autoPaused = true;
        ctrl.pause();
      }
    } else if (_autoPaused) {
      _autoPaused = false;
      ctrl.play();
    }
  }

  Future<void> _init() async {
    try {
      VideoPlayerController ctrl;
      final url = widget.url;
      if (url.startsWith('data:') && !kIsWeb) {
        final key = url.hashCode;
        var path = _videoTempCache[key];
        if (path == null || !File(path).existsSync()) {
          final comma = url.indexOf(',');
          final bytes = base64Decode(url.substring(comma + 1));
          final dir = await getTemporaryDirectory();
          path = '${dir.path}/neatv_$key.mp4';
          await File(path).writeAsBytes(bytes);
          _videoTempCache[key] = path;
        }
        ctrl = VideoPlayerController.file(File(path));
      } else {
        // A local copy plays instantly; without one, stream rather than wait
        // for a download. The cache lookup no longer fetches the file, so a
        // first view starts playing after a second of buffering instead of
        // after the whole clip has arrived.
        final cached = await getCachedVideoFile(url);
        if (cached != null) {
          ctrl = VideoPlayerController.file(cached);
        } else {
          ctrl = VideoPlayerController.networkUrl(Uri.parse(url));
          // Filled in behind the playback that just started, so the next view
          // of this video is instant.
          warmVideoCache(url);
        }
      }
      await ctrl.initialize();
      ctrl.setLooping(true);
      ctrl.setVolume(_muted ? 0 : 1);
      ctrl.play();
      ctrl.addListener(_onVideoUpdate);
      if (!mounted) { ctrl.dispose(); return; }
      setState(() { _ctrl = ctrl; _ready = true; });
    } catch (e) {
      debugPrint('[VideoPlayer] failed to load ${widget.url}: $e');
      if (mounted) setState(() => _failed = true);
    }
  }

  void _onVideoUpdate() {
    // Only the fullscreen controls overlay (seek bar, time counter, play/pause
    // icon) depends on per-frame controller updates. In the feed the
    // VideoPlayer widget repaints its own frames, so rebuilding this whole
    // widget on every controller tick (~30-60x/sec for each visible video) is
    // pure waste and a real scroll-jank source. Skip it unless the overlay
    // that reads position/isPlaying is actually on screen.
    if (!mounted) return;
    if (!widget.fullscreen) return;
    if (!_showControls && !kIsWeb) return;
    setState(() {});
  }

  @override
  void dispose() {
    _globalMuted.removeListener(_onGlobalMuteChanged);
    _hideTimer?.cancel();
    _ctrl?.removeListener(_onVideoUpdate);
    _ctrl?.dispose();
    super.dispose();
  }

  void _toggleMute() {
    setState(() => _muted = !_muted);
    _globalMuted.value = _muted;
    _ctrl?.setVolume(_muted ? 0 : 1);
  }

  void _togglePlayPause() {
    final ctrl = _ctrl;
    if (ctrl == null) return;
    if (ctrl.value.isPlaying) {
      ctrl.pause();
    } else {
      ctrl.play();
    }
    _resetHideTimer();
    setState(() {});
  }

  void _showControlsTemporarily() {
    setState(() => _showControls = true);
    _resetHideTimer();
  }

  void _resetHideTimer() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _showControls = false);
    });
  }

  void _onTap() {
    if (!widget.fullscreen) {
      widget.onTap?.call();
      return;
    }
    if (_showControls) {
      _togglePlayPause();
    } else {
      _showControlsTemporarily();
    }
  }

  String _fmtDuration(Duration d) {
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    return VisibilityDetector(
      key: _visibilityKey,
      onVisibilityChanged: _onVisibilityChanged,
      child: _buildContent(context),
    );
  }

  Widget _buildContent(BuildContext context) {
    if (_failed) {
      return GestureDetector(
        onTap: widget.onTap,
        onDoubleTap: widget.onDoubleTap,
        child: Container(
          color: Colors.black,
          child: const Center(
            child: Icon(Icons.videocam_off_outlined, color: Colors.white38, size: 36),
          ),
        ),
      );
    }
    if (!_ready || _ctrl == null) {
      return GestureDetector(
        onTap: widget.onTap,
        onDoubleTap: widget.onDoubleTap,
        child: Container(
          color: Colors.black,
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (widget.thumbUrl.isNotEmpty)
                _FeedMedia(url: widget.thumbUrl),
              // Kept over the poster rather than instead of it: the picture
              // says what the video is, the spinner says it is still coming.
              const Center(
                child: CircularProgressIndicator(
                    color: Colors.white54, strokeWidth: 2),
              ),
            ],
          ),
        ),
      );
    }

    final ctrl = _ctrl!;
    final duration = ctrl.value.duration;
    final position = ctrl.value.position;
    final progress = duration.inMilliseconds > 0
        ? (position.inMilliseconds / duration.inMilliseconds).clamp(0.0, 1.0)
        : 0.0;
    final isPlaying = ctrl.value.isPlaying;

    return GestureDetector(
      onTap: _onTap,
      onDoubleTap: widget.onDoubleTap,
      child: Stack(
        fit: StackFit.expand,
        children: [
          // Video frame
          FittedBox(
            fit: BoxFit.cover,
            child: SizedBox(
              width: ctrl.value.size.width,
              height: ctrl.value.size.height,
              child: VideoPlayer(ctrl),
            ),
          ),

          // Mute button — in fullscreen sits left of the X button, in feed top-right
          Positioned(
            top: widget.fullscreen
                ? MediaQuery.of(context).padding.top + 12
                : 10,
            right: widget.fullscreen ? 62 : 10,
            child: GestureDetector(
              onTap: _toggleMute,
              behavior: HitTestBehavior.opaque,
              child: Container(
                decoration: const BoxDecoration(
                  color: Colors.black54,
                  shape: BoxShape.circle,
                ),
                padding: EdgeInsets.all(widget.fullscreen ? 8 : 7),
                child: Icon(
                  _muted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                  color: Colors.white,
                  size: widget.fullscreen ? 22 : 16,
                ),
              ),
            ),
          ),

          // Controls overlay (fullscreen only)
          if (widget.fullscreen && (_showControls || kIsWeb)) ...[
            // Semi-transparent scrim at bottom
            Positioned(
              left: 0, right: 0, bottom: 0,
              child: Container(
                height: 90,
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.bottomCenter,
                    end: Alignment.topCenter,
                    colors: [Colors.black87, Colors.transparent],
                  ),
                ),
              ),
            ),
            // Play/pause centre button
            Center(
              child: GestureDetector(
                onTap: _togglePlayPause,
                child: Container(
                  decoration: const BoxDecoration(
                    color: Colors.black54,
                    shape: BoxShape.circle,
                  ),
                  padding: const EdgeInsets.all(14),
                  child: Icon(
                    isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
                    color: Colors.white,
                    size: 38,
                  ),
                ),
              ),
            ),
            // Seek bar + time at bottom
            Positioned(
              left: 16, right: 16,
              bottom: MediaQuery.of(context).padding.bottom + 20,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // Time
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        _fmtDuration(position),
                        style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w600),
                      ),
                      Text(
                        _fmtDuration(duration),
                        style: const TextStyle(color: Colors.white70, fontSize: 12),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  // Seek slider
                  SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: 3,
                      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
                      overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
                      activeTrackColor: Colors.white,
                      inactiveTrackColor: Colors.white38,
                      thumbColor: Colors.white,
                      overlayColor: Colors.white24,
                    ),
                    child: Slider(
                      value: progress,
                      onChanged: (v) {
                        final target = Duration(milliseconds: (v * duration.inMilliseconds).round());
                        ctrl.seekTo(target);
                        _resetHideTimer();
                      },
                    ),
                  ),
                ],
              ),
            ),
          ],

          // Feed-mode: small play indicator in centre when paused
          if (!widget.fullscreen && !isPlaying)
            Center(
              child: Container(
                decoration: const BoxDecoration(
                  color: Colors.black54,
                  shape: BoxShape.circle,
                ),
                padding: const EdgeInsets.all(12),
                child: const Icon(Icons.play_arrow_rounded, color: Colors.white, size: 32),
              ),
            ),
        ],
      ),
    );
  }
}

// ── Navigation arrow used in both carousel and fullscreen ─────────────────────

class _NavArrow extends StatelessWidget {
  const _NavArrow({required this.left, required this.onTap});
  final bool left;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Positioned(
      left: left ? 10 : null,
      right: left ? null : 10,
      top: 0,
      bottom: 0,
      child: Center(
        child: GestureDetector(
          onTap: onTap,
          child: Container(
            decoration: const BoxDecoration(
              color: Colors.black45,
              shape: BoxShape.circle,
            ),
            padding: const EdgeInsets.all(6),
            child: Icon(
              left ? Icons.chevron_left_rounded : Icons.chevron_right_rounded,
              color: Colors.white,
              size: 22,
            ),
          ),
        ),
      ),
    );
  }
}

// ── In-feed media carousel (images + videos, max 4) ──────────────────────────

class _PostMediaCarousel extends StatefulWidget {
  const _PostMediaCarousel({required this.media, required this.onTap, this.onDoubleTap});
  final List<MediaItem> media;
  final ValueChanged<int> onTap;
  final VoidCallback? onDoubleTap;

  @override
  State<_PostMediaCarousel> createState() => _PostMediaCarouselState();
}

class _PostMediaCarouselState extends State<_PostMediaCarousel> {
  final _pageCtrl = PageController();
  int _current = 0;

  @override
  void dispose() {
    _pageCtrl.dispose();
    super.dispose();
  }

  Widget _buildPage(MediaItem item, int index) {
    if (item.isProcessing) return _ProcessingMedia(progress: item.progress);
    if (item.isVideo) {
      return _FeedVideoPlayer(
        url: item.url,
        thumbUrl: item.thumbUrl,
        onTap: () => widget.onTap(index),
        onDoubleTap: widget.onDoubleTap,
      );
    }
    return GestureDetector(
      onTap: () => widget.onTap(index),
      onDoubleTap: widget.onDoubleTap,
      child: _FeedMedia(url: item.url),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    final single = widget.media.length == 1;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 4, 14, 0),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(18),
            child: AspectRatio(
              aspectRatio: 1.0,
              child: Stack(
                  children: [
                    if (single)
                      _buildPage(widget.media.first, 0)
                    else
                      PageView.builder(
                        controller: _pageCtrl,
                        itemCount: widget.media.length,
                        onPageChanged: (i) => setState(() => _current = i),
                        itemBuilder: (_, i) => _buildPage(widget.media[i], i),
                      ),
                  if (!single) ...[
                    // Counter badge
                    Positioned(
                      top: 10,
                      left: 10,
                      child: Container(
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.55),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        child: Text(
                          '${_current + 1}/${widget.media.length}',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                    if (_current > 0)
                      _NavArrow(
                        left: true,
                        onTap: () => _pageCtrl.previousPage(
                          duration: const Duration(milliseconds: 240),
                          curve: Curves.easeInOut,
                        ),
                      ),
                    if (_current < widget.media.length - 1)
                      _NavArrow(
                        left: false,
                        onTap: () => _pageCtrl.nextPage(
                          duration: const Duration(milliseconds: 240),
                          curve: Curves.easeInOut,
                        ),
                      ),
                  ],
                ],
              ),
            ),
          ),
        ),
        if (!single) ...[
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: List.generate(
              widget.media.length,
              (i) => AnimatedContainer(
                duration: const Duration(milliseconds: 200),
                margin: const EdgeInsets.symmetric(horizontal: 3),
                width: i == _current ? 8 : 5,
                height: i == _current ? 8 : 5,
                decoration: BoxDecoration(
                  color: i == _current
                      ? (isLight ? Colors.black : Colors.white)
                      : Colors.grey,
                  shape: BoxShape.circle,
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

// ── Fullscreen media viewer (swipeable, images + videos) ─────────────────────

/// Opens a photo held in memory in the app's own photo page.
///
/// The same widget, route and transition a post's picture opens in — a DM
/// photo is a photo, and there is no reason for it to behave differently from
/// one in the feed. Bytes rather than a URL because direct-message media is
/// stored in the message itself, never fetched from a media host.
Future<void> openPhotoViewer(BuildContext context, Uint8List bytes) {
  return Navigator.of(context).push<void>(
    PageRouteBuilder<void>(
      opaque: true,
      pageBuilder: (_, _, _) =>
          _FullscreenMediaViewer(media: const [], initialIndex: 0, bytes: bytes, showSave: true),
      transitionsBuilder: (_, animation, _, child) =>
          FadeTransition(opacity: animation, child: child),
    ),
  );
}

/// Opens a photo that lives at a URL, for DM media now stored as files.
Future<void> openPhotoUrlViewer(BuildContext context, String url) {
  return Navigator.of(context).push<void>(
    PageRouteBuilder<void>(
      opaque: true,
      pageBuilder: (_, _, _) => _FullscreenMediaViewer(
        media: [MediaItem(type: 'image', url: url)],
        initialIndex: 0,
        showSave: true,
      ),
      transitionsBuilder: (_, animation, _, child) =>
          FadeTransition(opacity: animation, child: child),
    ),
  );
}

class _FullscreenMediaViewer extends StatefulWidget {
  const _FullscreenMediaViewer({
    required this.media,
    required this.initialIndex,
    this.bytes,
    this.showSave = false,
  });
  final List<MediaItem> media;
  final int initialIndex;
  /// Whether to show the save-to-gallery button (true for DM viewers,
  /// false for post viewers where save lives in the share sheet).
  final bool showSave;

  /// A single in-memory image, used instead of [media] when set.
  final Uint8List? bytes;

  @override
  State<_FullscreenMediaViewer> createState() => _FullscreenMediaViewerState();
}

class _FullscreenMediaViewerState extends State<_FullscreenMediaViewer> {
  late final PageController _ctrl;
  late int _current;

  @override
  void initState() {
    super.initState();
    _current = widget.initialIndex;
    _ctrl = PageController(initialPage: widget.initialIndex);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _saveCurrentImage(BuildContext ctx) async {
    try {
      final hasAccess = await Gal.hasAccess(toAlbum: false);
      if (!hasAccess) {
        final granted = await Gal.requestAccess(toAlbum: false);
        if (!granted) return;
      }
      final bytes = widget.bytes;
      if (bytes != null) {
        // In-memory image (DM photo from bytes)
        await Gal.putImageBytes(bytes);
      } else {
        final item = widget.media[_current];
        final absUrl = item.url.startsWith('/') ? '$apiBaseUrl${item.url}' : item.url;
        if (item.isVideo) {
          // Download video to temp then save
          final res = await http.get(Uri.parse(absUrl));
          final tmp = await getTemporaryDirectory();
          final file = File('${tmp.path}/neat_vid_${DateTime.now().millisecondsSinceEpoch}.mp4');
          await file.writeAsBytes(res.bodyBytes);
          await Gal.putVideo(file.path);
          await file.delete();
        } else {
          // Download image to bytes then save
          final res = await http.get(Uri.parse(absUrl));
          await Gal.putImageBytes(res.bodyBytes);
        }
      }
      if (ctx.mounted) {
        ScaffoldMessenger.of(ctx).showSnackBar(
          SnackBar(content: Text(AppLocalizations.of(ctx).savedLabel), duration: const Duration(seconds: 2)),
        );
      }
    } catch (_) {
      if (ctx.mounted) {
        ScaffoldMessenger.of(ctx).showSnackBar(
          SnackBar(content: Text(AppLocalizations.of(ctx).saveFailedLabel), duration: const Duration(seconds: 2)),
        );
      }
    }
  }

  /// One page of the viewer: the zoomable, tap-to-dismiss photo every image
  /// gets here, whether it came from a post's URL or a message's bytes.
  Widget _photoPage(Widget image) {
    return InteractiveViewer(
      minScale: 0.5,
      maxScale: 4.0,
      child: Center(
        child: GestureDetector(
          onTap: () => Navigator.of(context).pop(),
          child: image,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bytes = widget.bytes;
    final single = bytes != null || widget.media.length == 1;
    final topPad = MediaQuery.of(context).padding.top;
    final botPad = MediaQuery.of(context).padding.bottom;

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          if (bytes != null)
            _photoPage(Image.memory(bytes, fit: BoxFit.contain))
          else
            PageView.builder(
              controller: _ctrl,
              itemCount: widget.media.length,
              onPageChanged: (i) => setState(() => _current = i),
              itemBuilder: (_, i) {
                final item = widget.media[i];
                if (item.isProcessing) {
                  return _ProcessingMedia(progress: item.progress);
                }
                if (item.isVideo) {
                  return _FeedVideoPlayer(
                      url: item.url,
                      thumbUrl: item.thumbUrl,
                      fullscreen: true);
                }
                return _photoPage(
                  _FeedMedia(url: item.url, fit: BoxFit.contain),
                );
              },
            ),
          // Save button — DM viewers only; post viewer save lives in the share sheet.
          if (widget.showSave)
          Positioned(
            top: topPad + 12,
            right: 64,
            child: GestureDetector(
              onTap: () => _saveCurrentImage(context),
              child: Container(
                decoration: const BoxDecoration(
                  color: Colors.black54,
                  shape: BoxShape.circle,
                ),
                padding: const EdgeInsets.all(8),
                child: const Icon(Icons.download_rounded, color: Colors.white, size: 22),
              ),
            ),
          ),
          // Close button
          Positioned(
            top: topPad + 12,
            right: 16,
            child: GestureDetector(
              onTap: () => Navigator.of(context).pop(),
              child: Container(
                decoration: const BoxDecoration(
                  color: Colors.black54,
                  shape: BoxShape.circle,
                ),
                padding: const EdgeInsets.all(8),
                child: const Icon(Icons.close, color: Colors.white, size: 22),
              ),
            ),
          ),
          if (!single) ...[
            if (_current > 0)
              _NavArrow(
                left: true,
                onTap: () => _ctrl.previousPage(
                  duration: const Duration(milliseconds: 240),
                  curve: Curves.easeInOut,
                ),
              ),
            if (_current < widget.media.length - 1)
              _NavArrow(
                left: false,
                onTap: () => _ctrl.nextPage(
                  duration: const Duration(milliseconds: 240),
                  curve: Curves.easeInOut,
                ),
              ),
            Positioned(
              bottom: botPad + 24,
              left: 0,
              right: 0,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: List.generate(
                  widget.media.length,
                  (i) => AnimatedContainer(
                    duration: const Duration(milliseconds: 200),
                    margin: const EdgeInsets.symmetric(horizontal: 3),
                    width: i == _current ? 8 : 5,
                    height: i == _current ? 8 : 5,
                    decoration: BoxDecoration(
                      color: i == _current ? Colors.white : Colors.white54,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _LikersSheet extends StatefulWidget {
  const _LikersSheet({
    required this.postId,
    required this.token,
    required this.currentUsername,
    required this.followingAuthors,
    this.followerAuthors = const {},
    this.onFollow,
    required this.onUnfollow,
    required this.onOpenUserProfile,
  });
  final int postId;
  final String token;
  final String currentUsername;
  final Set<String> followingAuthors;
  final Set<String> followerAuthors;
  final Future<void> Function(String)? onFollow;
  final Future<void> Function(String) onUnfollow;
  final ValueChanged<String> onOpenUserProfile;

  @override
  State<_LikersSheet> createState() => _LikersSheetState();
}

class _LikersSheetState extends State<_LikersSheet> {
  List<UserProfile>? _users;
  bool _error = false;
  late Set<String> _following;

  @override
  void initState() {
    super.initState();
    _following = Set.of(widget.followingAuthors);
    _load();
  }

  Future<void> _load() async {
    try {
      final res = await http.get(
        postLikersEndpoint(widget.postId),
        headers: authGetHeaders(widget.token),
      );
      if (!mounted) return;
      if (res.statusCode != 200) { setState(() => _error = true); return; }
      final body = jsonDecode(res.body);
      List<dynamic> raw;
      if (body is List) {
        raw = body;
      } else if (body is Map<String, dynamic>) {
        raw = (body['users'] ?? body['likers'] ?? body['results'] ?? const []) as List<dynamic>;
      } else {
        raw = const [];
      }
      setState(() => _users = raw.whereType<Map<String, dynamic>>().map(UserProfile.fromJson).toList());
    } catch (e) {
      if (mounted) setState(() => _error = true);
    }
  }

  void _toggleFollow(String username) {
    if (widget.onFollow == null) return;
    if (_following.contains(username)) {
      setState(() => _following.remove(username));
      widget.onUnfollow(username);
    } else {
      setState(() => _following.add(username));
      widget.onFollow!(username);
    }
  }

  void _openProfile(String username) {
    widget.onOpenUserProfile(username);
  }

  @override
  Widget build(BuildContext context) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    final bg = isLight ? Colors.white : const Color(0xff000000);
    final textColor = isLight ? Colors.black : Colors.white;
    final users = _users;

    final l10n = AppLocalizations.of(context);
    Widget body;
    if (_error) {
      body = Center(child: Text(l10n.likesLoadError));
    } else if (users == null) {
      body = const Center(child: CircularProgressIndicator());
    } else if (users.isEmpty) {
      body = Center(
        child: Text(l10n.noLikesYet, style: const TextStyle(color: Color(0xffb3b3b3))),
      );
    } else {
      body = ListView.builder(
        padding: const EdgeInsets.only(top: 8, bottom: 32),
        itemCount: users.length,
        itemBuilder: (_, i) {
          final u = users[i];
          final avatar = avatarProvider(u.username, u.avatarUrl);
          final isSelf = u.username == widget.currentUsername;
          final isFollowing = _following.contains(u.username);
          return ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            leading: GestureDetector(
              onTap: () => _openProfile(u.username),
              child: CircleAvatar(
                radius: 24,
                backgroundColor: isLight ? const Color(0xffe6e9ef) : const Color(0xff2a2a2a),
                foregroundImage: avatar,
                child: avatar == null
                    ? Text(
                        u.username.isNotEmpty ? u.username[0].toUpperCase() : '?',
                        style: TextStyle(fontWeight: FontWeight.w600, fontSize: 16, color: textColor),
                      )
                    : null,
              ),
            ),
            title: GestureDetector(
              onTap: () => _openProfile(u.username),
              child: Text(
                u.fullName.isNotEmpty ? u.fullName : u.username,
                style: TextStyle(fontWeight: FontWeight.w600, color: textColor),
              ),
            ),
            subtitle: u.fullName.isNotEmpty
                ? GestureDetector(
                    onTap: () => _openProfile(u.username),
                    child: Text('@${u.username}', style: const TextStyle(color: Color(0xffb3b3b3))),
                  )
                : null,
            trailing: (isSelf || widget.onFollow == null)
                ? null
                : SizedBox(
                    height: 34,
                    child: OutlinedButton(
                      onPressed: () => _toggleFollow(u.username),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        side: BorderSide(
                          color: isFollowing
                              ? (isLight ? const Color(0xffb0b0b0) : const Color(0xff555555))
                              : (isLight ? Colors.black : Colors.white),
                        ),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                        foregroundColor: isFollowing
                            ? (isLight ? const Color(0xffb0b0b0) : const Color(0xff555555))
                            : textColor,
                        textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                      ),
                      child: Text(isFollowing ? l10n.following : widget.followerAuthors.contains(u.username) ? l10n.followBack : l10n.follow),
                    ),
                  ),
          );
        },
      );
    }

    return Scaffold(
      backgroundColor: bg,
      appBar: AppBar(
        backgroundColor: bg,
        elevation: 0,
        scrolledUnderElevation: 0,
        leading: IconButton(
          icon: Icon(Icons.arrow_back_ios_new_rounded, color: textColor, size: 20),
          onPressed: () => Navigator.of(context).pop(),
        ),
        title: Text(
          l10n.likesTitle,
          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: textColor),
        ),
        centerTitle: true,
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(1),
          child: Divider(
            height: 1,
            thickness: 1,
            color: isLight ? const Color(0xffe0e0e0) : const Color(0xff242424),
          ),
        ),
      ),
      body: body,
    );
  }
}

// ── _LikedByText ─────────────────────────────────────────────────────────────

class _LikedByText extends StatelessWidget {
  const _LikedByText({
    required this.likedByFollowing,
    required this.totalLikes,
    required this.isLight,
  });
  final List<String> likedByFollowing;
  final int totalLikes;
  final bool isLight;

  @override
  Widget build(BuildContext context) {
    final boldStyle = TextStyle(
      fontWeight: FontWeight.w700,
      fontSize: 13,
      color: isLight ? Colors.black : Colors.white,
    );
    final normalStyle = TextStyle(
      fontSize: 13,
      color: isLight ? const Color(0xff444444) : const Color(0xffb3b3b3),
    );
    final l10n = AppLocalizations.of(context);
    final others = totalLikes - likedByFollowing.length;
    final spans = <InlineSpan>[TextSpan(text: l10n.likedByPrefix, style: normalStyle)];
    for (int i = 0; i < likedByFollowing.length; i++) {
      if (i > 0) {
        final isLast = i == likedByFollowing.length - 1 && others <= 0;
        spans.add(TextSpan(text: isLast ? l10n.listAnd : ', ', style: normalStyle));
      }
      spans.add(TextSpan(text: likedByFollowing[i], style: boldStyle));
    }
    if (others > 0) {
      spans.add(TextSpan(text: l10n.listAnd, style: normalStyle));
      spans.add(TextSpan(
        text: l10n.likedByOthers(others),
        style: boldStyle,
      ));
    }
    return RichText(text: TextSpan(children: spans));
  }
}

// ── FeedPostCard ──────────────────────────────────────────────────────────────

class FeedPostCard extends StatefulWidget {
  const FeedPostCard({
    super.key,
    required this.post,
    required this.token,
    required this.currentUser,
    required this.onLike,
    required this.onSave,
    required this.onShare,
    required this.onMore,
    required this.onComment,
    required this.onProfileTap,
    required this.onOpenUserProfile,
    this.onFollow,
    this.onUnfollow,
    this.isFollowing = false,
    this.followingAuthors = const {},
    this.followerAuthors = const {},
    this.onFollowUser,
    this.onUnfollowUser,
    this.onHideNavBar,
    this.onShowNavBar,
    this.likingEnabled = true,
    this.savingEnabled = true,
    this.sharingEnabled = true,
    this.onVote,
    this.showCity = false,
  });

  final FeedPost post;
  final String token;
  final UserProfile currentUser;
  final Future<bool> Function() onLike;
  final Future<bool> Function() onSave;
  final Future<bool> Function() onShare;
  final VoidCallback onMore;
  final VoidCallback onComment;
  final VoidCallback onProfileTap;
  final ValueChanged<String> onOpenUserProfile;
  final VoidCallback? onFollow;
  final VoidCallback? onUnfollow;
  final bool isFollowing;
  final Set<String> followingAuthors;
  final Set<String> followerAuthors;
  final Future<void> Function(String)? onFollowUser;
  final Future<void> Function(String)? onUnfollowUser;
  final VoidCallback? onHideNavBar;
  final VoidCallback? onShowNavBar;
  final bool likingEnabled;
  final bool savingEnabled;
  final bool sharingEnabled;
  final Future<bool> Function(int optionId)? onVote;
  /// When true, append the post's city to the age line ("3h · Thessaloniki").
  /// Used in the Virals "Other cities" tab so readers know where each post is from.
  final bool showCity;

  @override
  State<FeedPostCard> createState() => _FeedPostCardState();
}

String _formatCount(int n) {
  if (n >= 1000000) {
    final v = n / 1000000;
    return '${v == v.truncateToDouble() ? v.toInt() : v.toStringAsFixed(1)}M';
  }
  if (n >= 1000) {
    final v = n / 1000;
    return '${v == v.truncateToDouble() ? v.toInt() : v.toStringAsFixed(1)}K';
  }
  return '$n';
}

class _FeedPostCardState extends State<FeedPostCard> with TickerProviderStateMixin {
  late bool _liked;
  late bool _saved;
  late int _likes;
  late int _shares;

  late final AnimationController _heartBounceCtrl;
  late final Animation<double> _heartBounceAnim;
  late final AnimationController _floatHeartCtrl;
  late final Animation<double> _floatHeartFade;
  late final Animation<double> _floatHeartScale;
  bool _floatHeartVisible = false;

  @override
  void initState() {
    super.initState();
    _liked = widget.post.liked;
    _saved = widget.post.saved;
    _likes = widget.post.likes;
    _shares = widget.post.shares;

    _heartBounceCtrl = AnimationController(vsync: this, duration: const Duration(milliseconds: 320));
    _heartBounceAnim = TweenSequence<double>([
      TweenSequenceItem(tween: Tween(begin: 1.0, end: 1.4),  weight: 40),
      TweenSequenceItem(tween: Tween(begin: 1.4, end: 0.85), weight: 30),
      TweenSequenceItem(tween: Tween(begin: 0.85, end: 1.0), weight: 30),
    ]).animate(_heartBounceCtrl);

    _floatHeartCtrl = AnimationController(vsync: this, duration: const Duration(milliseconds: 700));
    _floatHeartFade = TweenSequence<double>([
      TweenSequenceItem(tween: Tween(begin: 0.0, end: 1.0), weight: 15),
      TweenSequenceItem(tween: Tween(begin: 1.0, end: 1.0), weight: 45),
      TweenSequenceItem(tween: Tween(begin: 1.0, end: 0.0), weight: 40),
    ]).animate(_floatHeartCtrl);
    _floatHeartScale = TweenSequence<double>([
      TweenSequenceItem(tween: Tween(begin: 0.3,  end: 1.25), weight: 35),
      TweenSequenceItem(tween: Tween(begin: 1.25, end: 1.0),  weight: 25),
      TweenSequenceItem(tween: Tween(begin: 1.0,  end: 1.0),  weight: 40),
    ]).animate(_floatHeartCtrl);
  }

  @override
  void didUpdateWidget(FeedPostCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.post, widget.post)) {
      _liked = widget.post.liked;
      _saved = widget.post.saved;
      _likes = widget.post.likes;
      _shares = widget.post.shares;
    }
  }

  @override
  void dispose() {
    _heartBounceCtrl.dispose();
    _floatHeartCtrl.dispose();
    super.dispose();
  }

  Future<void> _handleVote(int optionId) async {
    final poll = widget.post.poll;
    if (poll == null) return;
    final prevVoted = poll.votedOptionId;
    final prevVotes = {for (final o in poll.options) o.id: o.votes};
    final unvoting = prevVoted == optionId;
    setState(() {
      poll.votedOptionId = unvoting ? null : optionId;
      for (final o in poll.options) {
        if (o.id == optionId && !unvoting) o.votes++;
        if (o.id == prevVoted) o.votes--;
      }
    });
    final ok = await (widget.onVote?.call(optionId) ?? Future.value(false));
    if (!ok && mounted) {
      setState(() {
        poll.votedOptionId = prevVoted;
        for (final o in poll.options) {
          o.votes = prevVotes[o.id] ?? o.votes;
        }
      });
    }
  }

  Future<void> _handleLike() async {
    if (!widget.likingEnabled) return;
    final wasLiked = _liked;
    final wasLikes = _likes;
    final willLike = !_liked;
    setState(() {
      _liked = !_liked;
      _likes += _liked ? 1 : -1;
      widget.post.liked = _liked;
      widget.post.likes = _likes;
    });
    if (willLike) _heartBounceCtrl.forward(from: 0);
    final ok = await widget.onLike();
    if (!ok && mounted) {
      setState(() {
        _liked = wasLiked;
        _likes = wasLikes;
        widget.post.liked = wasLiked;
        widget.post.likes = wasLikes;
      });
    }
  }

  void _handleDoubleTapLike() {
    if (!widget.likingEnabled) return;
    setState(() => _floatHeartVisible = true);
    _floatHeartCtrl.forward(from: 0).whenComplete(() {
      if (mounted) setState(() => _floatHeartVisible = false);
    });
    if (!_liked) {
      _handleLike();
    } else {
      _heartBounceCtrl.forward(from: 0);
    }
  }

  Future<void> _handleSave() async {
    final wasSaved = _saved;
    setState(() { _saved = !_saved; widget.post.saved = _saved; });
    final ok = await widget.onSave();
    if (!ok && mounted) {
      setState(() { _saved = wasSaved; widget.post.saved = wasSaved; });
    }
  }

  void _openFullscreen(BuildContext context, {int initialIndex = 0}) {
    widget.onHideNavBar?.call();
    Navigator.of(context).push(
      PageRouteBuilder(
        opaque: true,
        pageBuilder: (_, _, _) => _FullscreenMediaViewer(
          media: widget.post.media,
          initialIndex: initialIndex,
        ),
        transitionsBuilder: (_, animation, _, child) =>
            FadeTransition(opacity: animation, child: child),
      ),
    ).whenComplete(() => widget.onShowNavBar?.call());
  }

  void _openLikers() {
    if (_likes == 0) return;
    Navigator.of(context).push(
      MaterialPageRoute(
        fullscreenDialog: false,
        builder: (_) => _LikersSheet(
          postId: widget.post.id,
          token: widget.token,
          currentUsername: widget.currentUser.username,
          followingAuthors: widget.followingAuthors,
          followerAuthors: widget.followerAuthors,
          onFollow: widget.onFollowUser,
          onUnfollow: widget.onUnfollowUser ?? (_) async {},
          onOpenUserProfile: widget.onOpenUserProfile,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
      child: Container(
        decoration: BoxDecoration(
          color: isLight ? Colors.white : const Color(0xff000000),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: isLight ? const Color(0xffd9dee6) : const Color(0xff242424)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 6, 4),
              child: Row(
                children: [
                  InkWell(
                    onTap: widget.onProfileTap,
                    child: PostAvatar(username: widget.post.author, avatarUrl: widget.post.avatarUrl),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: InkWell(
                      onTap: widget.onProfileTap,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Flexible(
                                child: Text(
                                  widget.post.author,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontWeight: FontWeight.w700,
                                    color: isLight ? Colors.black : Colors.white,
                                  ),
                                ),
                              ),
                              if (widget.post.authorVerified) ...[
                                const SizedBox(width: 3),
                                const Icon(Icons.verified_rounded, size: 14, color: Color(0xff0095f6)),
                              ],
                            ],
                          ),
                          Text(
                            widget.showCity && widget.post.city.isNotEmpty
                                ? '${postAge(widget.post.minutesAgo, AppLocalizations.of(context))} · ${widget.post.city}'
                                : postAge(widget.post.minutesAgo, AppLocalizations.of(context)),
                            style: TextStyle(
                              fontSize: 12,
                              color: isLight ? const Color(0xff616161) : const Color(0xffb3b3b3),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (widget.onFollow != null || widget.onUnfollow != null) ...[
                    const SizedBox(width: 8),
                    OutlinedButton(
                      onPressed: widget.isFollowing ? widget.onUnfollow : widget.onFollow,
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        side: BorderSide(
                          color: isLight ? Colors.black : Colors.white,
                        ),
                        foregroundColor: isLight ? Colors.black : Colors.white,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                      ),
                      child: Text(
                        widget.isFollowing
                            ? AppLocalizations.of(context).following
                            : widget.followerAuthors.contains(widget.post.author)
                                ? AppLocalizations.of(context).followBack
                                : AppLocalizations.of(context).follow,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                  IconButton(
                    onPressed: widget.onMore,
                    icon: Icon(Icons.more_horiz_rounded,
                        color: isLight ? Colors.black : Colors.white, size: 22),
                  ),
                ],
              ),
            ),
            if (widget.post.text.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    RichText(
                      text: TextSpan(
                        children: buildMentionSpans(
                          widget.post.text,
                          style: TextStyle(
                            fontSize: 15.5,
                            height: 1.45,
                            color: isLight ? Colors.black : Colors.white,
                          ),
                          mentionStyle: const TextStyle(
                            fontSize: 15.5,
                            height: 1.45,
                            fontWeight: FontWeight.w600,
                            color: Color(0xff3897f0),
                          ),
                          onTapMention: widget.onOpenUserProfile,
                        ),
                      ),
                    ),
                    // Only when the post has no media of its own — a card
                    // under a photo post competes with the photo.
                    if (widget.post.media.isEmpty)
                      Builder(builder: (_) {
                        final link = firstUrl(widget.post.text);
                        if (link == null) return const SizedBox.shrink();
                        return LinkPreviewCard(
                          url: link,
                          token: widget.token,
                          isLight: isLight,
                        );
                      }),
                  ],
                ),
              ),
            if (widget.post.poll != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: _PollWidget(
                  poll: widget.post.poll!,
                  isLight: isLight,
                  onVote: _handleVote,
                ),
              ),
            if (widget.post.media.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Stack(
                  children: [
                    _PostMediaCarousel(
                      media: widget.post.media,
                      onTap: (index) => _openFullscreen(context, initialIndex: index),
                      onDoubleTap: _handleDoubleTapLike,
                    ),
                    if (_floatHeartVisible)
                      Positioned.fill(
                        child: IgnorePointer(
                          child: AnimatedBuilder(
                            animation: _floatHeartCtrl,
                            builder: (_, _) => Center(
                              child: Opacity(
                                opacity: _floatHeartFade.value,
                                child: Transform.scale(
                                  scale: _floatHeartScale.value,
                                  child: const Icon(
                                    Icons.favorite_rounded,
                                    color: Colors.white,
                                    size: 80,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 2),
              child: Row(
                children: [
                  // ── Like ──────────────────────────────────────────────
                  GestureDetector(
                    onTap: widget.likingEnabled ? _handleLike : null,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(4, 8, 0, 8),
                      child: widget.likingEnabled
                          ? AnimatedBuilder(
                              animation: _heartBounceCtrl,
                              builder: (_, child) => Transform.scale(
                                scale: _heartBounceAnim.value,
                                child: child,
                              ),
                              child: Icon(
                                _liked ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                                color: _liked ? Colors.red : (isLight ? Colors.black : Colors.white),
                                size: 26,
                              ),
                            )
                          : SizedBox(
                              width: 26, height: 26,
                              child: Stack(alignment: Alignment.center, children: [
                                Icon(Icons.favorite_border_rounded,
                                    color: isLight ? Colors.black : Colors.white, size: 26),
                                CustomPaint(
                                  size: const Size(26, 26),
                                  painter: _SlashPainter(
                                    color: isLight ? Colors.black : Colors.white,
                                    bgColor: isLight ? Colors.white : const Color(0xff000000),
                                  ),
                                ),
                              ]),
                            ),
                    ),
                  ),
                  if (_likes > 0) ...[
                    const SizedBox(width: 5),
                    GestureDetector(
                      onTap: _openLikers,
                      child: Text(
                        _formatCount(_likes),
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                          color: _liked ? Colors.red : (isLight ? Colors.black : Colors.white),
                        ),
                      ),
                    ),
                  ],
                  // ── Comment ───────────────────────────────────────────
                  const SizedBox(width: 14),
                  GestureDetector(
                    onTap: widget.onComment,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Transform.translate(
                        offset: const Offset(0, 1),
                        child: CommentBubbleIcon(color: isLight ? Colors.black : Colors.white, size: 25),
                      ),
                    ),
                  ),
                  if (widget.post.commentCount > 0) ...[
                    const SizedBox(width: 5),
                    GestureDetector(
                      onTap: widget.onComment,
                      child: Text(
                        _formatCount(widget.post.commentCount),
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                          color: isLight ? Colors.black : Colors.white,
                        ),
                      ),
                    ),
                  ],
                  // ── Share ─────────────────────────────────────────────
                  if (widget.sharingEnabled) ...[
                    const SizedBox(width: 14),
                    GestureDetector(
                      onTap: () async {
                        final shared = await widget.onShare();
                        if (shared && mounted) {
                          setState(() {
                            _shares++;
                            widget.post.shares = _shares;
                          });
                        }
                      },
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: PostShareIcon(color: isLight ? Colors.black : Colors.white, size: 26),
                      ),
                    ),
                    if (_shares > 0) ...[
                      const SizedBox(width: 5),
                      Text(
                        _formatCount(_shares),
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                          color: isLight ? Colors.black : Colors.white,
                        ),
                      ),
                    ],
                  ],
                  const Spacer(),
                  // ── Save ──────────────────────────────────────────────
                  if (widget.likingEnabled && widget.savingEnabled)
                    GestureDetector(
                      onTap: _handleSave,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(8, 8, 5.5, 8),
                        child: Icon(
                          _saved ? Icons.bookmark_rounded : Icons.bookmark_border_rounded,
                          color: _saved
                              ? const Color(0xffFFB800)
                              : (isLight ? Colors.black : Colors.white),
                          size: 28,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            if (widget.post.likedByFollowing.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: GestureDetector(
                  onTap: _openLikers,
                  child: _LikedByText(
                    likedByFollowing: widget.post.likedByFollowing,
                    totalLikes: _likes,
                    isLight: isLight,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _SlashPainter extends CustomPainter {
  const _SlashPainter({required this.color, required this.bgColor});
  final Color color;
  final Color bgColor;
  @override
  void paint(Canvas canvas, Size size) {
    final start = Offset(size.width * 0.75, size.height * 0.06);
    final end   = Offset(size.width * 0.25, size.height * 0.94);
    // Background stroke — wider than the line — punches through the heart
    // outline where they cross so the slash reads as cutting the heart
    // rather than floating over it.
    canvas.drawLine(start, end,
        Paint()
          ..color = bgColor
          ..strokeWidth = 4.5
          ..strokeCap = StrokeCap.round);
    // Foreground line on top.
    canvas.drawLine(start, end,
        Paint()
          ..color = color
          ..strokeWidth = 2.0
          ..strokeCap = StrokeCap.round);
  }
  @override
  bool shouldRepaint(_SlashPainter old) => old.color != color || old.bgColor != bgColor;
}

// ── Poll widgets ──────────────────────────────────────────────────────────────

class _PollWidget extends StatelessWidget {
  const _PollWidget({required this.poll, required this.isLight, required this.onVote});
  final Poll poll;
  final bool isLight;
  final void Function(int) onVote;

  @override
  Widget build(BuildContext context) {
    final voted = poll.votedOptionId != null;
    final total = poll.totalVotes;
    final muted = isLight ? const Color(0xff8a8a8a) : const Color(0xff9a9a9a);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final option in poll.options)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: _PollOptionRow(
              option: option,
              totalVotes: total,
              voted: voted,
              chosen: voted && option.id == poll.votedOptionId,
              isLight: isLight,
              onTap: () => onVote(option.id),
            ),
          ),
        Text(
          AppLocalizations.of(context).pollVotes(total),
          style: TextStyle(fontSize: 13, color: muted),
        ),
      ],
    );
  }
}

class _PollOptionRow extends StatelessWidget {
  const _PollOptionRow({
    required this.option,
    required this.totalVotes,
    required this.voted,
    required this.chosen,
    required this.isLight,
    this.onTap,
  });
  final PollOption option;
  final int totalVotes;
  final bool voted;
  final bool chosen;
  final bool isLight;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final fraction = totalVotes > 0 ? option.votes / totalVotes : 0.0;
    final pct = (fraction * 100).round();
    final border = isLight ? const Color(0xffd9dee6) : const Color(0xff333333);
    final fg = isLight ? Colors.black : Colors.white;
    final subFg = isLight ? const Color(0xff616161) : const Color(0xff9a9a9a);

    if (!voted) {
      return GestureDetector(
        onTap: onTap,
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            border: Border.all(color: border),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Row(
            children: [
              Container(
                width: 17,
                height: 17,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: border, width: 1.5),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  option.text,
                  style: TextStyle(fontSize: 15, color: fg, fontWeight: FontWeight.w500),
                ),
              ),
            ],
          ),
        ),
      );
    }

    final fillColor = chosen
        ? const Color(0xff3897f0).withValues(alpha: 0.15)
        : (isLight ? const Color(0xfff2f2f2) : const Color(0xff222222));
    final borderColor = chosen ? const Color(0xff3897f0) : border;
    return GestureDetector(
      onTap: onTap,
      child: TweenAnimationBuilder<double>(
        tween: Tween(begin: 0.0, end: fraction),
        duration: const Duration(milliseconds: 450),
        curve: Curves.easeOut,
        builder: (_, value, _) {
          return Container(
            height: 44,
            width: double.infinity,
            decoration: BoxDecoration(
              border: Border.all(color: borderColor, width: chosen ? 1.5 : 1.0),
              borderRadius: BorderRadius.circular(12),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(11),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  FractionallySizedBox(
                    alignment: Alignment.centerLeft,
                    widthFactor: value,
                    child: Container(color: fillColor),
                  ),
                  Positioned.fill(
                    child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        if (chosen)
                          const Padding(
                            padding: EdgeInsets.only(right: 8),
                            child: Icon(Icons.check_circle_rounded, size: 15, color: Color(0xff3897f0)),
                          )
                        else
                          Padding(
                            padding: const EdgeInsets.only(right: 8),
                            child: Container(
                              width: 15,
                              height: 15,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                border: Border.all(color: border, width: 1.5),
                              ),
                            ),
                          ),
                        Expanded(
                          child: Text(
                            option.text,
                            style: TextStyle(
                              fontSize: 15,
                              color: fg,
                              fontWeight: chosen ? FontWeight.w600 : FontWeight.w400,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          '$pct%',
                          style: TextStyle(
                            fontSize: 13,
                            color: chosen ? const Color(0xff3897f0) : subFg,
                            fontWeight: FontWeight.w600,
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
        },
      ),
    );
  }
}

