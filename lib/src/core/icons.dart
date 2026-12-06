import 'package:flutter/material.dart';

// The action-row icons are transparent PNGs drawn in black and tinted to
// [color] so they follow light and dark mode. They are cropped tight and given
// the same stroke weight as the share icon (~10.5% of their height), so [size]
// is the visible height and icons sitting side by side look matched.

class CommentBubbleIcon extends StatelessWidget {
  const CommentBubbleIcon({super.key, required this.color, required this.size});
  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) => Image.asset(
        'assets/comment_icon.png',
        height: size,
        fit: BoxFit.contain,
        color: color,
        colorBlendMode: BlendMode.srcIn,
        filterQuality: FilterQuality.high,
      );
}

class BookmarkIcon extends StatelessWidget {
  const BookmarkIcon({
    super.key,
    required this.color,
    required this.size,
    this.filled = false,
  });
  final Color color;
  final double size;
  final bool filled;

  @override
  Widget build(BuildContext context) => Image.asset(
        filled ? 'assets/bookmark_filled_icon.png' : 'assets/bookmark_icon.png',
        height: size,
        fit: BoxFit.contain,
        color: color,
        colorBlendMode: BlendMode.srcIn,
        filterQuality: FilterQuality.high,
      );
}
