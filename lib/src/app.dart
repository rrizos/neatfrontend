import 'dart:async';

import 'package:app_links/app_links.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../l10n/app_localizations.dart';
import 'core/avatar_store.dart';
import 'core/ambassador_attribution.dart';
import 'core/invite_attribution.dart';
import 'core/locale_detect.dart';
import 'core/locale_state.dart';
import 'auth/auth_gate.dart';
import 'core/neat_loader.dart';

class NeatApp extends StatefulWidget {
  const NeatApp({super.key});

  static final navigatorKey = GlobalKey<NavigatorState>();

  /// Set by [_handleUri] when a deep-link post arrives.
  /// [_HomePageState] listens and navigates to the author's profile.
  static final ValueNotifier<int?> pendingDeepLinkPost = ValueNotifier<int?>(null);

  // The app's active language. A new install starts in Greek in Greece and
  // English elsewhere (locale_detect.dart); the user can switch it from
  // Settings. The chosen locale is persisted and restored on launch, and the
  // notifier lets Settings flip the whole app without threading a callback
  // through every screen.
  //
  // Backed by locale_state.dart's [appLocale] rather than owning the
  // ValueNotifier here, so plain Dart code with no BuildContext to spare
  // (api.dart's error formatters, messages_page.dart's time/preview
  // helpers) can read the active language too, without importing this file
  // and risking a cycle back through auth_gate.dart's screen tree.
  static const _localeKey = 'neat_locale';
  static final ValueNotifier<Locale> localeNotifier = appLocale;

  static Future<void> setLocale(Locale locale) async {
    localeNotifier.value = locale;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_localeKey, locale.languageCode);
  }

  @override
  State<NeatApp> createState() => _NeatAppState();
}

class _NeatAppState extends State<NeatApp> {
  static const _localizationsDelegates = <LocalizationsDelegate<dynamic>>[
    AppLocalizations.delegate,
    GlobalMaterialLocalizations.delegate,
    GlobalWidgetsLocalizations.delegate,
    GlobalCupertinoLocalizations.delegate,
  ];

  static const _themeKey = 'neat_theme_mode';
  ThemeMode _themeMode = ThemeMode.dark;
  bool _loading = true;
  StreamSubscription<Uri>? _linkSub;

  @override
  void initState() {
    super.initState();
    _restoreTheme();
    if (kIsWeb) {
      final match = RegExp(r'^/post/(\d+)$').firstMatch(Uri.base.path);
      final postId = match != null ? int.tryParse(match.group(1)!) : null;
      if (postId != null) NeatApp.pendingDeepLinkPost.value = postId;
    } else {
      _initAppLinks();
    }
  }

  Future<void> _initAppLinks() async {
    final appLinks = AppLinks();
    _linkSub = appLinks.uriLinkStream.listen(_handleUri);
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final uri = await appLinks.getInitialLink();
      if (uri != null) _handleUri(uri);
    });
  }

  void _handleUri(Uri uri) {
    if (_handleAmbassadorUri(uri)) return;
    if (_handleInviteUri(uri)) return;

    int? postId;
    if (uri.scheme == 'neat' && uri.host == 'post' && uri.pathSegments.isNotEmpty) {
      // Custom scheme:  neat://post/123
      postId = int.tryParse(uri.pathSegments.first);
    } else if ((uri.scheme == 'https' || uri.scheme == 'http') &&
               uri.host == 'neatapp.gr' &&
               uri.pathSegments.length >= 2 &&
               uri.pathSegments[0] == 'post') {
      // Universal / App Link:  https://neatapp.gr/post/123
      postId = int.tryParse(uri.pathSegments[1]);
    }
    if (postId == null) return;
    // Signal the home page to navigate to the author's profile at this post.
    // Using a ValueNotifier keeps this decoupled from the navigator stack:
    // HomePageState picks it up once it's mounted and has the session context
    // needed to build a ProfilePage.
    NeatApp.pendingDeepLinkPost.value = postId;
  }

  /// `https://neatapp.gr/a/<code>` and `neat://a/<code>` — a paid referral.
  ///
  /// Returns true when the link was an ambassador link, handled or not.
  ///
  /// The code is not kept. It is exchanged immediately for a token the server
  /// mints and records against this device, because a code the app held onto
  /// would be an assertion and a token is evidence. See
  /// [AmbassadorAttribution].
  bool _handleAmbassadorUri(Uri uri) {
    String? code;
    if (uri.scheme == 'neat' && uri.host == 'a' && uri.pathSegments.isNotEmpty) {
      code = uri.pathSegments.first;
    } else if ((uri.scheme == 'https' || uri.scheme == 'http') &&
        uri.host == 'neatapp.gr' &&
        uri.pathSegments.length >= 2 &&
        uri.pathSegments[0] == 'a') {
      code = uri.pathSegments[1];
    }
    if (code == null || code.isEmpty) return false;

    unawaited(AmbassadorAttribution.remember(code));
    return true;
  }

  /// `https://neatapp.gr/<username>/invite` and `neat://invite/<username>`.
  ///
  /// Returns true when the link was an invitation, handled or not — there is
  /// nothing after it for the post branch to find.
  ///
  /// Nothing is navigated to. Someone who already has the app has nothing to
  /// be shown here (they are already a member, which is what the page was
  /// asking for); the name is kept only so that a sign-up finished later can
  /// be credited. See [InviteAttribution].
  bool _handleInviteUri(Uri uri) {
    String? inviter;
    if (uri.scheme == 'neat' &&
        uri.host == 'invite' &&
        uri.pathSegments.isNotEmpty) {
      inviter = uri.pathSegments.first;
    } else if ((uri.scheme == 'https' || uri.scheme == 'http') &&
        uri.host == 'neatapp.gr' &&
        uri.pathSegments.length >= 2 &&
        uri.pathSegments[1] == 'invite') {
      inviter = uri.pathSegments[0];
    }
    if (inviter == null || inviter.isEmpty) return false;

    unawaited(InviteAttribution.remember(
      inviter: inviter,
      city: uri.queryParameters['city'] ?? '',
    ));
    return true;
  }

  @override
  void dispose() {
    _linkSub?.cancel();
    super.dispose();
  }

  Future<void> _restoreTheme() async {
    final prefs = await SharedPreferences.getInstance();
    final value = prefs.getString(_themeKey);
    final localeCode = prefs.getString(NeatApp._localeKey);
    if (localeCode != null && localeCode.isNotEmpty) {
      NeatApp.localeNotifier.value = Locale(localeCode);
    } else if (prefs.getBool('neat_installed') != true) {
      // A brand-new install (auth_gate sets `neat_installed` right after
      // this): start in the language for where the user is, as neatapp.gr
      // does. Saved, so it never flips when they travel; Settings still
      // changes it. Existing installs keep the Greek they already have.
      await NeatApp.setLocale(await detectInitialLocale());
    }
    if (!mounted) return;
    setState(() {
      _themeMode = value == 'light' ? ThemeMode.light : ThemeMode.dark;
      _loading = false;
    });
  }

  Future<void> _setTheme(ThemeMode mode) async {
    if (mounted) setState(() => _themeMode = mode);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_themeKey, mode == ThemeMode.light ? 'light' : 'dark');
  }

  ThemeData _darkTheme() {
    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      scaffoldBackgroundColor: const Color(0xff000000),
      colorScheme: const ColorScheme.dark(
        primary: Colors.white,
        secondary: Color(0xff4ea3ff),
        surface: Color(0xff000000),
      ),
      appBarTheme: const AppBarTheme(
        backgroundColor: Color(0xff000000),
        foregroundColor: Colors.white,
        elevation: 0,
        surfaceTintColor: Color(0xff000000),
      ),
      bottomNavigationBarTheme: const BottomNavigationBarThemeData(
        backgroundColor: Color(0xff000000),
        selectedItemColor: Colors.white,
        unselectedItemColor: Color(0xffa9a9a9),
      ),
      // Subtle top border so dark sheets don't disappear into the black bg.
      bottomSheetTheme: const BottomSheetThemeData(
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
          side: BorderSide(color: Color(0xff2a2a2a), width: 0.5),
        ),
      ),
    );
  }

  ThemeData _lightTheme() {
    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.light,
      scaffoldBackgroundColor: Colors.white,
      colorScheme: const ColorScheme.light(
        primary: Colors.black,
        secondary: Color(0xff1479ff),
        surface: Colors.white,
      ),
      appBarTheme: const AppBarTheme(
        backgroundColor: Colors.white,
        foregroundColor: Colors.black,
        elevation: 0,
        surfaceTintColor: Colors.white,
      ),
      bottomNavigationBarTheme: const BottomNavigationBarThemeData(
        backgroundColor: Colors.white,
        selectedItemColor: Colors.black,
        unselectedItemColor: Color(0xff6d6d6d),
      ),
      cardColor: Colors.white,
      dividerColor: const Color(0xffd6d9df),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      // Avatars live inside every payload that mentions a person, so a new
      // profile picture has to reach screens that were built before it
      // existed. See AvatarStore.
      valueListenable: AvatarStore.revision,
      builder: (context, _, _) => ValueListenableBuilder<Locale>(
        valueListenable: NeatApp.localeNotifier,
        builder: (context, locale, _) {
        if (_loading) {
          return MaterialApp(
            locale: locale,
            localizationsDelegates: _localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            theme: _lightTheme(),
            darkTheme: _darkTheme(),
            themeMode: _themeMode,
            home: const Scaffold(
              body: NeatLoader(),
            ),
          );
        }
        return MaterialApp(
          title: 'neat',
          locale: locale,
          localizationsDelegates: _localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          navigatorKey: NeatApp.navigatorKey,
          debugShowCheckedModeBanner: false,
          theme: _lightTheme(),
          darkTheme: _darkTheme(),
          themeMode: _themeMode,
          // Tapping away from a field puts the keyboard down, on every screen
          // in the app rather than the handful that remembered to do it.
          //
          // Wrapped here rather than per-screen so a route added later gets it
          // for free. Translucent, so this only ever sees taps that nothing
          // else wanted: a button, a link or a scroll wins the gesture arena
          // first and this never fires for them.
          builder: (context, child) => GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: () {
              final focus = FocusManager.instance.primaryFocus;
              if (focus != null && focus.hasFocus) focus.unfocus();
            },
            child: child,
          ),
          home: AuthGate(
                  themeMode: _themeMode,
                  onThemeModeChanged: _setTheme,
                ),
          );
        },
      ),
    );
  }
}
