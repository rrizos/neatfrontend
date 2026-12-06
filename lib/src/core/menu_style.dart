import 'package:flutter/material.dart';

// Shared metrics for the app's small dropdown menus (feed scope, profile
// scopes, charts scope and period). The Material defaults are roomy — 48px rows,
// 16px side padding, 8px top and bottom, 112px minimum width — which made
// two-line menus look chunky. These keep them compact.
const double kMenuItemHeight = 34;
const EdgeInsets kMenuItemPadding = EdgeInsets.symmetric(horizontal: 12);
const EdgeInsets kMenuPadding = EdgeInsets.symmetric(vertical: 4);
const BoxConstraints kMenuConstraints = BoxConstraints(minWidth: 0, maxWidth: 280);
const double kMenuCheckGap = 8;
const double kMenuFontSize = 13.5;
const double kMenuCheckSize = 14;

/// One row of a dropdown: the label, with a blue check on the right when it is
/// the current choice. Every menu in the app builds its rows with this (or the
/// same metrics above) so they all look alike.
///
/// The row always reserves room for the check and for the label at its bold
/// weight, so the menu keeps the same width whichever option is selected.
PopupMenuItem<T> menuOption<T>({
  required T value,
  required String label,
  required bool selected,
  required bool isLight,
  // Colours the selected label blue as well (the charts period menu).
  bool highlightLabel = false,
}) {
  const blue = Color(0xff1d9bf0);
  final base = TextStyle(
    color: isLight ? Colors.black : Colors.white,
    fontSize: kMenuFontSize,
  );
  return PopupMenuItem<T>(
    value: value,
    height: kMenuItemHeight,
    padding: kMenuItemPadding,
    child: Row(
      children: [
        Stack(
          children: [
            // Unseen, bold copy of the label: it sets the width.
            Visibility(
              visible: false,
              maintainSize: true,
              maintainAnimation: true,
              maintainState: true,
              child: Text(label, style: base.copyWith(fontWeight: FontWeight.w700)),
            ),
            Text(
              label,
              style: base.copyWith(
                color: selected && highlightLabel ? blue : base.color,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w400,
              ),
            ),
          ],
        ),
        const SizedBox(width: kMenuCheckGap),
        SizedBox(
          width: kMenuCheckSize,
          child: selected ? const Icon(Icons.check_rounded, size: kMenuCheckSize, color: blue) : null,
        ),
      ],
    ),
  );
}

/// Fixes the menu's width to its widest label plus the check, with no spare
/// room. Material rounds a menu's width up to a multiple of 56px, which left a
/// loose gap after the check; a tight width skips that rounding.
BoxConstraints menuConstraints(BuildContext context, List<String> labels) {
  var widest = 0.0;
  for (final label in labels) {
    final painter = TextPainter(
      text: TextSpan(
        text: label,
        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
          fontSize: kMenuFontSize,
          fontWeight: FontWeight.w700,
        ),
      ),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout();
    if (painter.width > widest) widest = painter.width;
  }
  final width = (widest.ceilToDouble() + kMenuCheckGap + kMenuCheckSize + kMenuItemPadding.horizontal + 3)
      .clamp(0.0, 280.0);
  return BoxConstraints.tightFor(width: width);
}
