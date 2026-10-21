import 'dart:typed_data';

import 'package:flutter/material.dart';

/// A photo attached to a comment, sized the way TikTok sizes them.
///
/// The thumbnail keeps its aspect ratio inside a fixed box rather than filling
/// the comment's width, so a portrait shot — which used to render at full
/// width and whatever height that implied — can't swallow the thread. Tapping
/// opens the full image.
///
/// Shared between the feed's comment sheet and the event detail page's
/// comments — both render comment pictures identically.
class CommentPhoto extends StatelessWidget {
  const CommentPhoto({super.key, this.bytes, this.url});

  final Uint8List? bytes;
  final String? url;

  // Both caps apply, and RenderImage fits the picture inside them without
  // distorting it: a landscape photo ends up 168 wide, a portrait one 210 tall.
  static const double _maxWidth = 168;
  static const double _maxHeight = 210;

  @override
  Widget build(BuildContext context) {
    // Decoding a full-resolution photo just to draw it at thumbnail size is
    // what makes a comment thread with a few pictures expensive.
    final cacheWidth =
        (_maxWidth * MediaQuery.devicePixelRatioOf(context)).round();
    final Widget? thumb = bytes != null
        ? Image.memory(bytes!, cacheWidth: cacheWidth, gaplessPlayback: true)
        : (url != null && url!.isNotEmpty
            ? Image.network(url!, cacheWidth: cacheWidth, gaplessPlayback: true)
            : null);
    if (thumb == null) return const SizedBox.shrink();

    return GestureDetector(
      onTap: () => _openFullscreen(context),
      // Align both anchors the thumbnail left and — the part that matters —
      // hands the ConstrainedBox loose constraints. A parent that sizes its
      // children to a tight width (a ListView, a stretched Column) would
      // otherwise override maxWidth entirely and the cap would do nothing.
      child: Align(
        alignment: Alignment.centerLeft,
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            maxWidth: _maxWidth,
            maxHeight: _maxHeight,
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: thumb,
          ),
        ),
      ),
    );
  }

  void _openFullscreen(BuildContext context) {
    final full = bytes != null
        ? Image.memory(bytes!, fit: BoxFit.contain)
        : Image.network(url!, fit: BoxFit.contain);
    Navigator.of(context).push(PageRouteBuilder<void>(
      opaque: false,
      pageBuilder: (ctx, animation, secondaryAnimation) {
        return Scaffold(
          backgroundColor: Colors.black,
          body: Stack(
            children: [
              Center(
                child: InteractiveViewer(
                  minScale: 0.5,
                  maxScale: 4,
                  child: SizedBox(
                    width: MediaQuery.of(ctx).size.width,
                    height: MediaQuery.of(ctx).size.height,
                    child: GestureDetector(
                      onTap: () => Navigator.of(ctx).pop(),
                      child: full,
                    ),
                  ),
                ),
              ),
              Positioned(
                top: MediaQuery.of(ctx).padding.top + 12,
                right: 16,
                child: GestureDetector(
                  onTap: () => Navigator.of(ctx).pop(),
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
            ],
          ),
        );
      },
    ));
  }
}
