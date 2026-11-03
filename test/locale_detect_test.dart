import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:neat/src/core/locale_detect.dart';

void main() {
  group('pickInitialLocale', () {
    test('a phone set to Greek gets Greek, wherever it is', () {
      expect(pickInitialLocale(deviceLocales: const [Locale('el', 'GR')], ipCountry: 'US'), const Locale('el'));
      expect(pickInitialLocale(deviceLocales: const [Locale('en', 'US'), Locale('el')], ipCountry: 'DE'), const Locale('el'));
    });

    test('an English phone in Greece gets Greek', () {
      expect(pickInitialLocale(deviceLocales: const [Locale('en', 'US')], ipCountry: 'GR'), const Locale('el'));
      expect(pickInitialLocale(deviceLocales: const [Locale('en', 'US')], ipCountry: 'gr'), const Locale('el'));
    });

    test('anywhere else gets English', () {
      expect(pickInitialLocale(deviceLocales: const [Locale('en', 'US')], ipCountry: 'US'), const Locale('en'));
      expect(pickInitialLocale(deviceLocales: const [Locale('en', 'GR')], ipCountry: 'CY'), const Locale('en'));
    });

    test('with no answer from the server, the phone region decides', () {
      expect(pickInitialLocale(deviceLocales: const [Locale('en', 'GR')]), const Locale('el'));
      expect(pickInitialLocale(deviceLocales: const [Locale('en', 'GB')]), const Locale('en'));
      expect(pickInitialLocale(deviceLocales: const []), const Locale('en'));
    });
  });

  group('countryFromSetCookie', () {
    test('reads the cookie nginx sends', () {
      expect(countryFromSetCookie('neat_country=GR; Path=/; Max-Age=3600; SameSite=Lax'), 'GR');
    });

    test('finds it among other cookies package:http joined with commas', () {
      expect(countryFromSetCookie('a=1; Path=/,neat_country=us; Path=/'), 'US');
    });

    test('returns null when it is missing or malformed', () {
      expect(countryFromSetCookie(null), isNull);
      expect(countryFromSetCookie('other=GR; Path=/'), isNull);
      expect(countryFromSetCookie('neat_country=GRC; Path=/'), isNull);
      expect(countryFromSetCookie('xneat_country=GR'), isNull);
    });
  });
}
