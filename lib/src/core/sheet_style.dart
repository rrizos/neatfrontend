import 'package:flutter/material.dart';

/// The hairline every bottom sheet should have in dark mode, so a sheet
/// close in colour to the black scaffold behind it still reads as its own
/// surface — see app.dart's `bottomSheetTheme` (where this lives in full,
/// `Color(0xff2a2a2a)` at 0.5 width) and _EditProfileSheet in profile_page.dart
/// (the same border, drawn on the sheet's own content instead, for the one
/// sheet whose route background is transparent).
///
/// `showModalBottomSheet`'s theme only applies when a call doesn't pass its
/// own `shape` — anything that sets its own corner radius was, until now,
/// silently opting back out of the border along with it. Not needed in
/// light mode: a white sheet already separates cleanly from the white/light
/// background without one.
RoundedRectangleBorder sheetShape({required double radius, required bool isLight}) {
  return RoundedRectangleBorder(
    borderRadius: BorderRadius.vertical(top: Radius.circular(radius)),
    side: isLight ? BorderSide.none : const BorderSide(color: Color(0xff2a2a2a), width: 0.5),
  );
}
