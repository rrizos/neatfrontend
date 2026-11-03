import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:neat/src/core/locale_detect.dart';

void main() {
  group('pickInitialLocale', () {
    test('a phone set to Greek gets Greek', () {
      expect(pickInitialLocale(const [Locale('el', 'GR')]), const Locale('el'));
      expect(pickInitialLocale(const [Locale('el', 'GR'), Locale('en', 'US')]), const Locale('el'));
    });

    test('a phone set to English gets English, even with Greek further down', () {
      expect(pickInitialLocale(const [Locale('en', 'US')]), const Locale('en'));
      expect(pickInitialLocale(const [Locale('en', 'GR')]), const Locale('en'));
      expect(pickInitialLocale(const [Locale('en', 'US'), Locale('el', 'GR')]), const Locale('en'));
    });

    test('the first language the app has wins', () {
      expect(pickInitialLocale(const [Locale('de', 'DE'), Locale('el')]), const Locale('el'));
      expect(pickInitialLocale(const [Locale('fr'), Locale('en')]), const Locale('en'));
    });

    test('a phone with neither gets English', () {
      expect(pickInitialLocale(const [Locale('de', 'DE')]), const Locale('en'));
      expect(pickInitialLocale(const []), const Locale('en'));
    });
  });
}
