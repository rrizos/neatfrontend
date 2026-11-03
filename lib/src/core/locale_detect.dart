import 'package:flutter/widgets.dart';

/// Picks the language for a brand-new install from the phone's own language
/// settings: a phone set to Greek gets Greek, anything else gets English.
Locale detectInitialLocale() => pickInitialLocale(
      WidgetsBinding.instance.platformDispatcher.locales,
    );

/// The decision itself, kept free of platform calls so it can be tested.
///
/// [deviceLocales] is the phone's preferred-languages list, most preferred
/// first. The first one the app has (Greek or English) wins, so an English
/// phone that also lists Greek further down still gets English. A phone with
/// neither gets English.
Locale pickInitialLocale(List<Locale> deviceLocales) {
  for (final locale in deviceLocales) {
    switch (locale.languageCode.toLowerCase()) {
      case 'el':
        return const Locale('el');
      case 'en':
        return const Locale('en');
    }
  }
  return const Locale('en');
}
