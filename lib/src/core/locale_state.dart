import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter/widgets.dart' show Locale;

/// The app's active UI language, readable from anywhere — including plain
/// Dart code with no `BuildContext` to spare (api.dart's error formatters,
/// messages_page.dart's time/preview helpers) — without threading a context
/// through call sites that don't have one.
///
/// [NeatApp] (app.dart) is the single writer (see `NeatApp.setLocale`) and
/// wraps the whole `MaterialApp` in a `ValueListenableBuilder` keyed to this
/// notifier, so every build() below it re-runs on a change — reading
/// [isEnglishLocale] directly during build() picks up a locale switch just
/// as reliably as `Localizations.localeOf(context)` would, with no
/// InheritedWidget lookup required.
final ValueNotifier<Locale> appLocale = ValueNotifier<Locale>(const Locale('el'));

bool get isEnglishLocale => appLocale.value.languageCode == 'en';
