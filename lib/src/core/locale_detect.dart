import 'package:flutter/widgets.dart';

import 'http_client.dart' as http;

/// Picks the language for a brand-new install the way neatapp.gr does:
/// Greece gets Greek, everywhere else gets English.
///
///  1. A phone already set to Greek gets Greek, wherever it is — and no
///     network call is made.
///  2. Otherwise, the country our server sees the request coming from. nginx
///     resolves it from the IP for the website and returns it as the
///     `neat_country` cookie, so a HEAD of the home page is enough: headers
///     only, no page.
///  3. Offline, or no answer within [timeout]: the phone's region setting.
Future<Locale> detectInitialLocale({
  Duration timeout = const Duration(milliseconds: 1500),
}) async {
  final deviceLocales = WidgetsBinding.instance.platformDispatcher.locales;
  if (_speaksGreek(deviceLocales)) return const Locale('el');
  final country = await countryFromServer(timeout: timeout);
  return pickInitialLocale(deviceLocales: deviceLocales, ipCountry: country);
}

/// The decision itself, kept free of I/O so it can be tested.
Locale pickInitialLocale({
  required List<Locale> deviceLocales,
  String? ipCountry,
}) {
  if (_speaksGreek(deviceLocales)) return const Locale('el');
  final inGreece = ipCountry != null
      ? ipCountry.toUpperCase() == 'GR'
      : deviceLocales.any((l) => l.countryCode?.toUpperCase() == 'GR');
  return inGreece ? const Locale('el') : const Locale('en');
}

bool _speaksGreek(List<Locale> locales) =>
    locales.any((l) => l.languageCode.toLowerCase() == 'el');

/// The two-letter country nginx resolved for this device's IP, or null.
Future<String?> countryFromServer({
  Duration timeout = const Duration(milliseconds: 1500),
}) async {
  try {
    final res = await http.head(Uri.parse('https://neatapp.gr/')).timeout(timeout);
    return countryFromSetCookie(res.headers['set-cookie']);
  } catch (_) {
    return null;
  }
}

/// Reads `neat_country=XX` out of a Set-Cookie header. `package:http` joins
/// several Set-Cookie headers with commas, so the cookie may not come first.
String? countryFromSetCookie(String? header) {
  if (header == null) return null;
  final match = RegExp(r'(?:^|[;,]\s*)neat_country=([A-Za-z]{2})(?=;|,|$)')
      .firstMatch(header);
  return match?.group(1)?.toUpperCase();
}
