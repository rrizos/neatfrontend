import 'package:flutter/material.dart';

/// Height and look shared by every search bar in the app: a flat, fully
/// rounded pill in a dark gray (light gray in light mode) with a hairline
/// border. Bars built from a Container use [searchBarDecoration]; bars that are
/// a filled TextField use [searchFieldDecoration].
const double kSearchBarHeight = 42;

Color searchBarFill(bool isLight) =>
    isLight ? const Color(0xffefeff2) : const Color(0xff131314);

Color searchBarBorder(bool isLight) =>
    isLight ? const Color(0xffe1e3e8) : const Color(0xff232325);

BoxDecoration searchBarDecoration(bool isLight) {
  return BoxDecoration(
    color: searchBarFill(isLight),
    borderRadius: BorderRadius.circular(kSearchBarHeight / 2),
    border: Border.all(color: searchBarBorder(isLight)),
  );
}

InputDecoration searchFieldDecoration({
  required bool isLight,
  required String hint,
  required Color muted,
  double fontSize = 15,
  double iconSize = 19,
  Widget? suffixIcon,
}) {
  final border = OutlineInputBorder(
    borderRadius: BorderRadius.circular(kSearchBarHeight / 2),
    borderSide: BorderSide(color: searchBarBorder(isLight)),
  );
  return InputDecoration(
    prefixIcon: Icon(Icons.search_rounded, color: muted, size: iconSize),
    suffixIcon: suffixIcon,
    hintText: searchHint(hint),
    hintStyle: TextStyle(color: muted, fontSize: fontSize),
    filled: true,
    fillColor: searchBarFill(isLight),
    isDense: true,
    contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 11),
    border: border,
    enabledBorder: border,
    focusedBorder: border,
  );
}

/// Search placeholders all end in "..." — this adds it unless it is there.
String searchHint(String hint) =>
    hint.endsWith('...') ? hint : '${hint.replaceAll(RegExp(r'[…\.]+$'), '')}...';
