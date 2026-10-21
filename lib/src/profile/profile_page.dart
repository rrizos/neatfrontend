import 'dart:async' show unawaited;
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' show ImageFilter;
import 'package:flutter/foundation.dart' show compute;
import 'package:image/image.dart' as img;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import '../core/http_client.dart' as http;
import 'package:image_picker/image_picker.dart';

import '../../l10n/app_localizations.dart';
import '../auth/city_setup_page.dart';
import '../core/api.dart';
import '../core/avatar_store.dart';
import '../core/neat_loader.dart';
import '../core/legacy_nav_bar.dart';
import '../core/media_cache.dart';
import '../core/models.dart';
import '../core/post_card.dart';
import '../core/profile_save_queue.dart';
import '../core/realtime_service.dart';
import '../admin/admin_panel_page.dart';
import '../core/report_post_sheet.dart';
import '../core/share_sheet.dart';
import '../core/sheet_style.dart';
import '../messages/messages_page.dart';
import '../settings/settings_page.dart';

// Decodes bytes applying EXIF rotation, re-encodes at q100 (near-lossless intermediate).
Uint8List _fixExifAndEncode(Uint8List bytes) {
  final decoded = img.decodeImage(bytes);
  if (decoded == null) return bytes;
  return Uint8List.fromList(img.encodeJpg(decoded, quality: 100));
}

class _CropParams {
  const _CropParams({
    required this.bytes,
    required this.cropSize,
    required this.scale,
    required this.tx,
    required this.ty,
  });
  final Uint8List bytes;
  final double cropSize;
  final double scale;
  final double tx;
  final double ty;
}

// Crops the EXIF-corrected image directly from pixels — no screen-capture quality loss.
Uint8List _cropAndEncode(_CropParams p) {
  final decoded = img.decodeImage(p.bytes);
  if (decoded == null) return p.bytes;

  final imgW = decoded.width.toDouble();
  final imgH = decoded.height.toDouble();

  // dp per source pixel: the child is laid out at the size that just covers
  // the crop square, so one ratio maps the whole picture.
  final coverScale = p.cropSize / (imgW < imgH ? imgW : imgH);

  // Visible rectangle in child-widget (dp) coords from the InteractiveViewer transform
  final leftW = -p.tx / p.scale;
  final topW  = -p.ty / p.scale;
  final sizeW =  p.cropSize / p.scale;

  // Map to source image pixels. No centre-crop offset to add back: the child
  // is the entire image now, not the square BoxFit.cover left of it, which is
  // what lets it be dragged before it has been zoomed.
  int x  = (leftW / coverScale).round().clamp(0, decoded.width - 1);
  int y  = (topW / coverScale).round().clamp(0, decoded.height - 1);
  int sz = (sizeW / coverScale).round();
  sz = sz.clamp(1, (decoded.width - x) < (decoded.height - y)
      ? decoded.width - x
      : decoded.height - y);

  final cropped = img.copyCrop(decoded, x: x, y: y, width: sz, height: sz);
  // 1024 at q90, because that is exactly what the server keeps: it caps the
  // stored copy at AVATAR_FULL_MAX_PX (1024) and re-encodes at q90 regardless.
  // Sending 1200 at q95 spent 427 KB of somebody's phone connection to hand
  // over pixels the server immediately threw away -- and that upload is the
  // thing that fails on a weak signal. Same picture, 1.8x less to send.
  const maxEdge = 1024;
  final out = cropped.width > maxEdge
      ? img.copyResize(cropped, width: maxEdge, height: maxEdge)
      : cropped;
  return Uint8List.fromList(img.encodeJpg(out, quality: 90));
}

class ProfilePage extends StatefulWidget {
  const ProfilePage({
    super.key,
    required this.username,
    required this.currentUser,
    required this.token,
    required this.posts,
    required this.onOpenUserProfile,
    required this.onPostTap,
    required this.onLogout,
    required this.onSessionUpdated,
    required this.themeMode,
    required this.onThemeModeChanged,
    this.initialPostId,
    this.onOpenProfileAtPost,
    this.onHideNavBar,
    this.onShowNavBar,
    this.followEnabled = true,
    this.onNavTap,
    this.activeNavIndex = 0,
    this.bouncePost = false,
    this.autoOpenCommentActor,
    this.autoOpenCommentId,
    this.autoOpenCommentPost,
    this.onPostTapWithHighlight,
    this.onOpenCommentsExact,
    this.onOpenComments,
    this.realtime,
    this.initialTab = 0,
  });
  final String username;
  final UserProfile currentUser;
  final String token;
  final List<FeedPost> posts;
  final ValueChanged<String> onOpenUserProfile;
  final void Function(String username, int postId)? onOpenProfileAtPost;
  final ValueChanged<FeedPost> onPostTap;
  final void Function(FeedPost post, String actor)? onPostTapWithHighlight;
  final Future<void> Function() onLogout;
  final ValueChanged<AuthSession> onSessionUpdated;
  final ThemeMode themeMode;
  final ValueChanged<ThemeMode> onThemeModeChanged;
  final int? initialPostId;
  final bool bouncePost;
  final String? autoOpenCommentActor;
  // Exact comment id to open the panel at, and the already-fetched post to open
  // it on (so the panel opens even if the post isn't in [posts]). Used by the
  // comment-notification flow.
  final int? autoOpenCommentId;
  final FeedPost? autoOpenCommentPost;
  final void Function(FeedPost post, int? commentId, String? actor)? onOpenCommentsExact;
  /// Called instead of [onPostTap] when the caller needs to pass extra context
  /// (e.g. `commentingEnabled: false` for other-city profiles).
  final void Function(FeedPost post, {bool commentingEnabled})? onOpenComments;
  final VoidCallback? onHideNavBar;
  final VoidCallback? onShowNavBar;
  final bool followEnabled;
  /// When set, this page renders its own bottom nav bar (mirroring
  /// HomePage's legacy bar) instead of relying on one from underneath —
  /// used when this page was pushed on top of HomePage's Scaffold, which
  /// would otherwise hide HomePage's bottomNavigationBar entirely.
  final ValueChanged<int>? onNavTap;
  final int activeNavIndex;
  // Native only — see realtime_service.dart. Null on web.
  final RealtimeService? realtime;
  /// Which profile tab to open initially. 0=Posts, 1=Liked, 2=Saved, 3=Ελλάδα.
  final int initialTab;

  @override
  State<ProfilePage> createState() => _ProfilePageState();
}

class _ProfilePageState extends State<ProfilePage> with TickerProviderStateMixin {
  UserProfile? _profile;
  bool? _followingOverride;
  bool _loading = true;
  bool _autoNavigating = false;
  int? _bouncePostId;
  final ImagePicker _imagePicker = ImagePicker();
  final Map<int, GlobalKey> _postKeys = {};
  late final TabController _tabController;
  final _nestedScrollKey = GlobalKey<NestedScrollViewState>();
  List<FeedPost>? _likedPosts;
  bool _likedLoading = false;
  String _likedScope = 'city';
  List<FeedPost>? _savedPosts;
  bool _savedLoading = false;
  String _savedScope = 'city';
  List<FeedPost>? _greecePosts;
  bool _greecePostsLoading = false;
  // 'city' shows city-scope posts; 'greece' shows Ελλάδα posts. Lives in tab 0.
  String _postScope = 'city';
  final Set<String> _followingAuthors = {};
  List<FeedPost>? _otherCityPosts;
  bool _otherCityPostsLoading = false;
  // True when a same-city-mode profile turns out to belong to another city
  // (e.g. opened from a DM shared post). Triggers other-city post fetch and
  // disables follow/DM/like even though widget.followEnabled may be true.
  bool _forceOtherCity = false;
  final Set<int> _deletedPostIds = {};

  @override
  void initState() {
    super.initState();
    // initialTab == 3 is the "open Posts tab in Ελλάδα scope" signal from home_page.
    // Map it to tab 0 (Posts); the scope switcher is driven by _postScope.
    if (widget.initialTab == 3) _postScope = 'greece';
    _tabController = TabController(
      length: 3,
      vsync: this,
      initialIndex: widget.initialTab == 3 ? 0 : widget.initialTab.clamp(0, 2),
    );
    _tabController.addListener(_onTabChanged);
    _load();
    _loadFollowingAuthors();
  }

  @override
  void dispose() {
    _tabController.dispose();
    super.dispose();
  }

  void _onTabChanged() {
    if (_tabController.indexIsChanging) return;
    final i = _tabController.index;
    if (i == 1) _loadLikedPosts(silent: _likedPosts != null);
    if (i == 2) _loadSavedPosts(silent: _savedPosts != null);
  }

  Future<void> _load() async {
    try {
      final res = await http.get(
        profileEndpoint(widget.username),
        headers: authGetHeaders(widget.token),
      );
      if (res.statusCode == 401) {
        await widget.onLogout();
        return;
      }
      final decoded = jsonDecode(res.body) as Map<String, dynamic>;
      if (!mounted) return;
      setState(() {
        _profile = UserProfile.fromJson(
          decoded['user'] as Map<String, dynamic>,
        );
        _loading = false;
        _likedPosts = null;
        _savedPosts = null;
      });
      // Refresh whichever tab is open; null above ensures a fresh fetch
      if (_tabController.index == 1) _loadLikedPosts();
      if (_tabController.index == 2) _loadSavedPosts();
      // If server didn't supply followsYou, check followers list as fallback
      if (!(_profile?.followsYou ?? false)) _checkFollowsYou();
      // For other-city profiles, fetch their posts from the API.
      // Also handle the case where followEnabled=true but the profile turns out
      // to be from a different city (e.g. opened via a DM shared post).
      final isOtherCity = _profile!.city.isNotEmpty &&
          widget.currentUser.city.isNotEmpty &&
          _profile!.city != widget.currentUser.city;
      if (isOtherCity && !_forceOtherCity) {
        setState(() => _forceOtherCity = true);
      }
      // Always fetch all posts for any profile that isn't the viewer's own —
      // widget.posts only holds whatever happened to be in the feed at the
      // time the profile was opened, so it misses older posts.
      final isOwnProfile = widget.username == widget.currentUser.username;
      // Set _autoNavigating BEFORE awaiting posts so that cacheExtent: 30000
      // is active from the first render — all items get pre-built, giving
      // valid RenderBoxes for the height-based scroll calculation below.
      final bool wantsComments = widget.autoOpenCommentActor != null ||
          widget.autoOpenCommentId != null ||
          widget.autoOpenCommentPost != null;
      if (widget.initialPostId != null && (widget.bouncePost || wantsComments)) {
        setState(() => _autoNavigating = true);
        widget.onHideNavBar?.call();
      }
      // Always fetch city posts from the API so the Posts tab shows the correct
      // city-scope posts regardless of which feed (city/greece) is active.
      await _loadOtherCityPosts();
      // Pre-load Greece posts so the post count includes both feeds.
      // For own profile this is always needed; for others it also gives the count.
      unawaited(_loadGreecePosts(silent: _greecePosts != null));
      // If the profile opened in Ελλάδα scope (initialTab == 3), pre-load those too.
      if (widget.initialTab == 3) unawaited(_loadGreecePosts());
      // In-app share: if the target post is not in the city list, it must be
      // a Greece post — switch scope and load Greece posts so the scroll/bounce
      // works in the right list. We don't use widget.posts because the feed
      // may be in city mode and won't contain Greece posts.
      if (widget.initialPostId != null && _postScope == 'city') {
        final targetInCity = _otherCityPosts?.any((p) => p.id == widget.initialPostId) ?? false;
        if (!targetInCity) {
          if (mounted) setState(() => _postScope = 'greece');
          await _loadGreecePosts();
        }
      }
      if (widget.initialPostId != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) async {
          if (!mounted) return;
          // With cacheExtent: 30000, all post widgets are pre-built with valid
          // RenderBoxes. Sum their actual rendered heights to get the exact offset.
          final innerCtrl = _nestedScrollKey.currentState?.innerController;
          if (innerCtrl != null && innerCtrl.hasClients) {
            final profileUsername = _profile?.username ?? '';
            // Choose the right list depending on which scope is active.
            final List<FeedPost> userPosts;
            if (_postScope == 'greece') {
              userPosts = (_greecePosts ?? [])
                  .where((p) => p.author == profileUsername)
                  .toList();
            } else {
              // Use the fetched full post list when available; fall back to the
              // feed slice for own-profile or while loading.
              final postsSource = (_otherCityPosts != null && _otherCityPosts!.isNotEmpty)
                  ? _otherCityPosts!
                  : widget.posts.where((p) => p.author == profileUsername).toList();
              userPosts = postsSource
                  .where((p) => p.author == profileUsername)
                  .toList();
            }
            final postIdx =
                userPosts.indexWhere((p) => p.id == widget.initialPostId);
            if (postIdx > 0) {
              double targetOffset = 0;
              for (int i = 0; i < postIdx; i++) {
                final box = _postKeys[userPosts[i].id]
                    ?.currentContext
                    ?.findRenderObject() as RenderBox?;
                targetOffset += box?.size.height ?? 480.0;
              }
              // Position the top of the post 1/4 down the visible area.
              // Pure vertical-center overshoots for tall photo/video posts
              // (their top ends up near the viewport edge). 1/4 feels natural
              // for all post sizes and leaves room to see what's below.
              final viewportHeight = innerCtrl.position.viewportDimension;
              targetOffset = targetOffset - viewportHeight * 0.25;
              await innerCtrl.animateTo(
                targetOffset.clamp(0.0, innerCtrl.position.maxScrollExtent),
                duration: const Duration(milliseconds: 700),
                curve: Curves.easeInOut,
              );
              if (!mounted) return;
            }
          }

          if (widget.bouncePost) {
            setState(() => _bouncePostId = widget.initialPostId);
            await Future.delayed(const Duration(milliseconds: 900));
            if (!mounted) return;
            setState(() { _bouncePostId = null; _autoNavigating = false; });
            widget.onShowNavBar?.call();
          }

          if (wantsComments) {
            // Let the scroll settle so the post is visible behind the panel.
            await Future.delayed(const Duration(milliseconds: 500));
            if (!mounted) return;
            // Prefer the post handed in (already fetched with the fresh thread),
            // falling back to the loaded feed copy.
            FeedPost? post = widget.autoOpenCommentPost;
            if (post == null) {
              for (final p in widget.posts) {
                if (p.id == widget.initialPostId) { post = p; break; }
              }
            }
            if (post != null) {
              if (widget.onOpenCommentsExact != null &&
                  (widget.autoOpenCommentId != null || widget.autoOpenCommentActor != null)) {
                widget.onOpenCommentsExact!(
                  post,
                  widget.autoOpenCommentId,
                  widget.autoOpenCommentActor,
                );
              } else if (widget.autoOpenCommentActor != null) {
                widget.onPostTapWithHighlight?.call(post, widget.autoOpenCommentActor!);
              }
            }
            if (mounted) setState(() => _autoNavigating = false);
            widget.onShowNavBar?.call();
          }
        });
      }
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _checkFollowsYou() async {
    try {
      final res = await http.get(
        followersEndpoint(widget.currentUser.username),
        headers: authGetHeaders(widget.token),
      );
      if (res.statusCode != 200 || !mounted) return;
      final decoded = jsonDecode(res.body) as Map<String, dynamic>;
      final users = (decoded['users'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map((u) => u['username']?.toString() ?? '')
          .where((u) => u.isNotEmpty);
      if (users.contains(widget.username)) {
        setState(() {
          _profile = _profile?.copyWith(followsYou: true);
        });
      }
    } catch (_) {}
  }

  Future<void> _loadFollowingAuthors() async {
    try {
      final res = await http.get(
        followingEndpoint(widget.currentUser.username),
        headers: authGetHeaders(widget.token),
      );
      if (res.statusCode != 200 || !mounted) return;
      final decoded = jsonDecode(res.body) as Map<String, dynamic>;
      final usernames = (decoded['users'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map((u) => u['username']?.toString() ?? '')
          .where((u) => u.isNotEmpty)
          .toSet();
      setState(() {
        _followingAuthors
          ..clear()
          ..addAll(usernames);
      });
    } catch (_) {}
  }

  Future<void> _followUser(String username) async {
    setState(() => _followingAuthors.add(username));
    final res = await http.post(
      followEndpoint(username),
      headers: authJsonHeaders(widget.token),
      body: jsonEncode({'follow': true}),
    );
    if (res.statusCode == 401) {
      setState(() => _followingAuthors.remove(username));
      await widget.onLogout();
      return;
    }
    if (res.statusCode != 200 && res.statusCode != 201) {
      if (mounted) setState(() => _followingAuthors.remove(username));
    } else if (mounted) {
      await _loadFollowingAuthors();
    }
  }

  Future<void> _unfollowUser(String username) async {
    setState(() => _followingAuthors.remove(username));
    final res = await http.post(
      followEndpoint(username),
      headers: authJsonHeaders(widget.token),
      body: jsonEncode({'follow': false}),
    );
    if (res.statusCode == 401) {
      setState(() => _followingAuthors.add(username));
      await widget.onLogout();
      return;
    }
    if (res.statusCode != 200 && res.statusCode != 201) {
      if (mounted) setState(() => _followingAuthors.add(username));
    } else if (mounted) {
      await _loadFollowingAuthors();
    }
  }

  Future<void> _toggleFollow() async {
    final profile = _profile;
    if (profile == null) return;
    final newFollowing = !profile.isFollowing;
    setState(() => _followingOverride = newFollowing);
    final res = await http.post(
      followEndpoint(profile.username),
      headers: authJsonHeaders(widget.token),
      body: jsonEncode({'follow': newFollowing}),
    );
    if (res.statusCode < 400) {
      if (mounted) {
        if (res.statusCode == 200 && res.body.isNotEmpty) {
          try {
            final decoded = jsonDecode(res.body) as Map<String, dynamic>;
            setState(() {
              _followingOverride = null;
              _profile = UserProfile.fromJson(
                decoded['user'] as Map<String, dynamic>,
              );
              widget.onSessionUpdated(
                AuthSession(
                  token: widget.token,
                  user: UserProfile.fromJson(
                    decoded['viewer'] as Map<String, dynamic>,
                  ),
                ),
              );
            });
          } catch (_) {
            setState(() {
              _followingOverride = null;
              _profile = _profile?.copyWith(isFollowing: newFollowing);
            });
          }
        } else {
          setState(() {
            _followingOverride = null;
            _profile = _profile?.copyWith(isFollowing: newFollowing);
          });
        }
      }
    } else if (mounted) {
      setState(() => _followingOverride = null);
    }
  }

  Future<void> _toggleBlock() async {
    final profile = _profile;
    if (profile == null) return;
    final res = await http.post(
      userBlockEndpoint(profile.username),
      headers: authJsonHeaders(widget.token),
    );
    if (res.statusCode == 401) {
      await widget.onLogout();
      return;
    }
    if (res.statusCode != 200) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(AppLocalizations.of(context).somethingWentWrong)),
      );
      return;
    }
    final decoded = jsonDecode(res.body) as Map<String, dynamic>;
    final updated = UserProfile.fromJson(decoded['user'] as Map<String, dynamic>);
    if (!mounted) return;
    setState(() => _profile = updated);
    widget.onSessionUpdated(
      AuthSession(
        token: widget.token,
        user: UserProfile.fromJson(decoded['viewer'] as Map<String, dynamic>),
      ),
    );
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(updated.isBlocked ? AppLocalizations.of(context).userBlocked : AppLocalizations.of(context).userUnblocked)),
    );
  }

  void _openProfileMoreSheet() {
    final profile = _profile;
    if (profile == null) return;
    widget.onHideNavBar?.call();
    final isLight = Theme.of(context).brightness == Brightness.light;
    showModalBottomSheet(
      context: context,
      useRootNavigator: true,
      backgroundColor: isLight ? Colors.white : const Color(0xff000000),
      showDragHandle: true,
      builder: (_) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: Icon(
                profile.isBlocked ? Icons.check_circle_outline : Icons.block,
                color: profile.isBlocked ? (isLight ? Colors.black : Colors.white) : const Color(0xfff66c6c),
              ),
              title: Text(
                profile.isBlocked ? 'Unblock @${profile.username}' : 'Block @${profile.username}',
                style: TextStyle(
                  color: profile.isBlocked ? (isLight ? Colors.black : Colors.white) : const Color(0xfff66c6c),
                  fontWeight: FontWeight.w600,
                ),
              ),
              onTap: () async {
                Navigator.of(context).pop();
                if (profile.isBlocked) {
                  await _toggleBlock();
                  return;
                }
                final confirmed = await showDialog<bool>(
                  context: context,
                  builder: (dialogContext) => AlertDialog(
                    title: Text(AppLocalizations.of(dialogContext).blockUser),
                    content: Text(
                      AppLocalizations.of(dialogContext).blockUserConfirm(profile.username),
                    ),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.of(dialogContext).pop(false),
                        child: Text(AppLocalizations.of(dialogContext).cancel),
                      ),
                      TextButton(
                        onPressed: () => Navigator.of(dialogContext).pop(true),
                        child: Text(AppLocalizations.of(dialogContext).block, style: const TextStyle(color: Color(0xfff66c6c))),
                      ),
                    ],
                  ),
                );
                if (confirmed == true) await _toggleBlock();
              },
            ),
          ],
        ),
      ),
    ).whenComplete(() => widget.onShowNavBar?.call());
  }

  Future<void> _startDirectMessage() async {
    final profile = _profile;
    if (profile == null || profile.username == widget.currentUser.username) return;
    final res = await http.post(
      startConversationEndpoint,
      headers: authJsonHeaders(widget.token),
      body: jsonEncode({'username': profile.username}),
    );
    if (res.statusCode == 401) {
      await widget.onLogout();
      return;
    }
    if (res.statusCode != 200 && res.statusCode != 201) return;
    final decoded = jsonDecode(res.body) as Map<String, dynamic>;
    final conversation = ConversationSummary.fromJson(
      decoded['conversation'] as Map<String, dynamic>,
    );
    if (!mounted) return;
    widget.onHideNavBar?.call();
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ConversationPage(
          token: widget.token,
          currentUsername: widget.currentUser.username,
          currentAvatarUrl: widget.currentUser.avatarUrl,
          conversationId: conversation.id,
          otherUsername: conversation.otherUser,
          otherFullName: conversation.otherFullName,
          otherAvatarUrl: conversation.otherAvatarUrl,
          onLogout: widget.onLogout,
          onOpenPost: widget.onOpenProfileAtPost,
          realtime: widget.realtime,
        ),
      ),
    );
    widget.onShowNavBar?.call();
  }

  Future<bool> _likePost(FeedPost post) async {
    try {
      final res = await http.post(
        postLikeEndpoint(post.id),
        headers: authJsonHeaders(widget.token),
        body: jsonEncode({'liked': post.liked}),
      );
      if (res.statusCode == 401) { await widget.onLogout(); return false; }
      if (res.statusCode == 200) {
        if (_likedPosts != null && mounted) {
          setState(() {
            final rest = _likedPosts!.where((p) => p.id != post.id).toList();
            // Move to top on like, remove on unlike
            _likedPosts = post.liked ? [post, ...rest] : rest;
          });
        }
        return true;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _savePost(FeedPost post) async {
    try {
      final res = await http.post(
        postSaveEndpoint(post.id),
        headers: authJsonHeaders(widget.token),
        body: jsonEncode({'saved': post.saved}),
      );
      if (res.statusCode == 401) { await widget.onLogout(); return false; }
      if (res.statusCode == 200) {
        if (_savedPosts != null && mounted) {
          setState(() {
            final rest = _savedPosts!.where((p) => p.id != post.id).toList();
            // Move to top on save, remove on unsave
            _savedPosts = post.saved ? [post, ...rest] : rest;
          });
        }
        return true;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _voteOnPoll(FeedPost post, int optionId) async {
    try {
      final res = await http.post(
        postPollVoteEndpoint(post.id),
        headers: authJsonHeaders(widget.token),
        body: jsonEncode({'option_id': optionId}),
      );
      if (res.statusCode == 401) { await widget.onLogout(); return false; }
      return res.statusCode == 200 || res.statusCode == 201;
    } catch (_) {
      return false;
    }
  }

  void _openMoreSheet(FeedPost post) {
    widget.onHideNavBar?.call();
    final isLight = Theme.of(context).brightness == Brightness.light;
    showModalBottomSheet(
      context: context,
      useRootNavigator: true,
      backgroundColor: isLight ? Colors.white : const Color(0xff000000),
      showDragHandle: true,
      builder: (_) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (post.author == widget.currentUser.username || widget.currentUser.isAdmin)
              ListTile(
                leading: const Icon(Icons.delete_outline, color: Color(0xfff66c6c)),
                title: Text(AppLocalizations.of(context).deletePost, style: const TextStyle(color: Color(0xfff66c6c))),
                onTap: () async {
                  Navigator.of(context).pop();
                  await _deletePost(post);
                },
              ),
            ListTile(
              leading: const Icon(Icons.flag_outlined),
              title: Text(AppLocalizations.of(context).reportPost),
              onTap: () {
                Navigator.of(context).pop();
                widget.onHideNavBar?.call();
                showReportPostSheet(
                  context,
                  postId: post.id,
                  token: widget.token,
                ).whenComplete(() => widget.onShowNavBar?.call());
              },
            ),
          ],
        ),
      ),
    ).whenComplete(() => widget.onShowNavBar?.call());
  }

  Widget _buildPostCard(FeedPost post, {Key? key, bool showCity = false}) {
    final interactive = widget.followEnabled && !_forceOtherCity;
    // Greece posts are always fully interactive regardless of city — you can
    // like/comment/vote on any post in the Ελλάδα feed. Only follow stays
    // city-restricted (you can't follow someone from another city).
    final greecePosts = showCity;
    final postInteractive = greecePosts ? true : interactive;
    return FeedPostCard(
      key: key,
      post: post,
      token: widget.token,
      currentUser: widget.currentUser,
      followingAuthors: _followingAuthors,
      showCity: showCity,
      onFollowUser: interactive ? _followUser : null,
      onUnfollowUser: interactive ? _unfollowUser : null,
      likingEnabled: postInteractive,
      savingEnabled: postInteractive,
      onLike: postInteractive ? () => _likePost(post) : () async => false,
      onSave: postInteractive ? () => _savePost(post) : () async => false,
      onShare: () async {
        bool shared = false;
        widget.onHideNavBar?.call();
        await showShareSheet(
          context: context,
          post: post,
          token: widget.token,
          currentUser: widget.currentUser,
          onLogout: widget.onLogout,
          onShared: () { shared = true; },
        );
        widget.onShowNavBar?.call();
        return shared;
      },
      onVote: postInteractive ? (optionId) => _voteOnPoll(post, optionId) : null,
      onMore: () => _openMoreSheet(post),
      onComment: () {
        // Greece posts are always commentable; other-city city posts are not.
        if (widget.onOpenComments != null) {
          widget.onOpenComments!(post, commentingEnabled: postInteractive);
        } else {
          widget.onPostTap(post);
        }
      },
      onProfileTap: () => widget.onOpenUserProfile(post.author),
      onOpenUserProfile: widget.onOpenUserProfile,
      onHideNavBar: widget.onHideNavBar,
      onShowNavBar: widget.onShowNavBar,
    );
  }

  Future<void> _deletePost(FeedPost post) async {
    final res = await http.delete(
      postDeleteEndpoint(post.id),
      headers: authGetHeaders(widget.token),
    );
    if (res.statusCode == 200) {
      if (mounted) setState(() => _deletedPostIds.add(post.id));
      await _load();
    }
  }

  Future<void> _loadLikedPosts({bool silent = false}) async {
    if (_likedLoading) return;
    _likedLoading = true; // guard against concurrent fetches
    if (!silent && mounted) setState(() => _likedLoading = true);
    try {
      final res = await http.get(likedPostsEndpoint, headers: authGetHeaders(widget.token));
      if (res.statusCode == 401) { _likedLoading = false; await widget.onLogout(); return; }
      if (!mounted) { _likedLoading = false; return; }
      if (res.statusCode == 200) {
        final decoded = jsonDecode(res.body) as Map<String, dynamic>;
        final posts = (decoded['posts'] as List<dynamic>? ?? const [])
            .whereType<Map<String, dynamic>>()
            .map(FeedPost.fromJson)
            .toList();
        setState(() { _likedPosts = posts; _likedLoading = false; });
      } else {
        // Endpoint missing — fall back to posts seen in the feed
        setState(() {
          _likedPosts = widget.posts.where((p) => p.liked).toList();
          _likedLoading = false;
        });
      }
    } catch (_) {
      _likedLoading = false;
      if (mounted) setState(() { _likedPosts ??= []; _likedLoading = false; });
    }
  }

  Future<void> _loadSavedPosts({bool silent = false}) async {
    if (_savedLoading) return;
    _savedLoading = true; // guard against concurrent fetches
    if (!silent && mounted) setState(() => _savedLoading = true);
    try {
      final res = await http.get(
        savedPostsEndpoint,
        headers: authGetHeaders(widget.token),
      );
      if (res.statusCode == 401) { _savedLoading = false; await widget.onLogout(); return; }
      if (!mounted) { _savedLoading = false; return; }
      List<FeedPost> posts = const [];
      if (res.statusCode == 200) {
        final decoded = jsonDecode(res.body) as Map<String, dynamic>;
        posts = (decoded['posts'] as List<dynamic>? ?? const [])
            .whereType<Map<String, dynamic>>()
            .map(FeedPost.fromJson)
            .toList();
      }
      if (mounted) setState(() { _savedPosts = posts; _savedLoading = false; });
    } catch (_) {
      _savedLoading = false;
      if (mounted) setState(() { _savedPosts ??= []; _savedLoading = false; });
    }
  }

  Future<void> _loadOtherCityPosts() async {
    final profile = _profile;
    if (profile == null || _otherCityPostsLoading) return;
    if (mounted) setState(() => _otherCityPostsLoading = true);
    try {
      final res = await http.get(
        userPostsEndpoint(profile.username),
        headers: authGetHeaders(widget.token),
      );
      if (!mounted) return;
      if (res.statusCode == 200) {
        final decoded = jsonDecode(res.body) as Map<String, dynamic>;
        // The lean payload ships avatars once per author, keyed by username.
        // Re-attach them to each post the same way the feed parser does.
        final avatars = (decoded['avatars'] as Map<String, dynamic>? ?? const {});
        final posts = (decoded['posts'] as List<dynamic>? ?? const [])
            .whereType<Map<String, dynamic>>()
            .map((json) {
              final avatar = avatars[json['author']?.toString() ?? '']?.toString() ?? '';
              if (avatar.isNotEmpty) json['avatarUrl'] = avatar;
              return FeedPost.fromJson(json);
            })
            .toList();
        setState(() {
          _otherCityPosts = posts;
          _otherCityPostsLoading = false;
        });
      } else {
        setState(() { _otherCityPosts = []; _otherCityPostsLoading = false; });
      }
    } catch (_) {
      if (mounted) setState(() { _otherCityPosts ??= []; _otherCityPostsLoading = false; });
    }
  }

  Future<void> _loadGreecePosts({bool silent = false}) async {
    final profile = _profile;
    if (profile == null || _greecePostsLoading) return;
    if (!silent && mounted) setState(() => _greecePostsLoading = true);
    try {
      final res = await http.get(
        userPostsEndpoint(profile.username, scope: 'greece'),
        headers: authGetHeaders(widget.token),
      );
      if (!mounted) return;
      if (res.statusCode == 200) {
        final decoded = jsonDecode(res.body) as Map<String, dynamic>;
        final avatars = (decoded['avatars'] as Map<String, dynamic>? ?? const {});
        final posts = (decoded['posts'] as List<dynamic>? ?? const [])
            .whereType<Map<String, dynamic>>()
            .map((json) {
              final avatar = avatars[json['author']?.toString() ?? '']?.toString() ?? '';
              if (avatar.isNotEmpty) json['avatarUrl'] = avatar;
              return FeedPost.fromJson(json);
            })
            .toList();
        setState(() {
          _greecePosts = posts;
          _greecePostsLoading = false;
        });
      } else {
        setState(() { _greecePosts = []; _greecePostsLoading = false; });
      }
    } catch (_) {
      if (mounted) setState(() { _greecePosts ??= []; _greecePostsLoading = false; });
    }
  }

  void _openAvatarFullscreen(UserProfile profile) {
    if (profile.avatarUrl.isEmpty) return;
    final isSelf = profile.username == widget.currentUser.username;
    widget.onHideNavBar?.call();
    Navigator.of(context).push(
      PageRouteBuilder<void>(
        opaque: false,
        barrierDismissible: true,
        barrierColor: Colors.transparent,
        transitionDuration: const Duration(milliseconds: 220),
        pageBuilder: (_, a1, a2) => _AvatarFullscreenPage(
          // This is the one screen that paints an avatar at 240dp — 720px on
          // a 3x phone — so it takes the sharp copy when the server has one.
          avatarUrl: profile.avatarFullUrl.isNotEmpty
              ? profile.avatarFullUrl
              : profile.avatarUrl,
          fallbackAvatarUrl: profile.avatarUrl,
          username: profile.username,
          isSelf: isSelf,
          initialFollowing: _followingOverride ?? profile.isFollowing,
          onToggleFollow: (isSelf || _forceOtherCity || !widget.followEnabled) ? null : _toggleFollow,
        ),
        transitionsBuilder: (_, anim, a2, child) =>
            FadeTransition(opacity: anim, child: child),
      ),
    ).then((_) => widget.onShowNavBar?.call());
  }

  Future<void> _openEditProfile() async {
    final profile = _profile;
    if (profile == null) return;

    widget.onHideNavBar?.call();
    await showModalBottomSheet<void>(
      context: context,
      useRootNavigator: true,
      isScrollControlled: true,
      showDragHandle: false,
      backgroundColor: Colors.transparent,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (_) => _EditProfileSheet(
        token: widget.token,
        profile: profile,
        imagePicker: _imagePicker,
        onSaved: (updated) {
          if (!mounted) return;
          // Publish the new picture before anything rebuilds, so the feed,
          // your own posts, your comments and the chat list show it on this
          // frame rather than whenever each of them next refetches.
          AvatarStore.update(
            username: updated.username,
            previousUrl: _profile?.avatarUrl ?? '',
            url: updated.avatarUrl,
          );
          setState(() => _profile = updated);
          widget.onSessionUpdated(
            AuthSession(token: widget.token, user: updated),
          );
        },
        themeMode: widget.themeMode,
        onThemeModeChanged: widget.onThemeModeChanged,
      ),
    );
    widget.onShowNavBar?.call();
  }

  Future<void> _openUserList({int initialTab = 0}) async {
    final profile = _profile;
    if (profile == null || !mounted) return;
    widget.onHideNavBar?.call();
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => _UserListPage(
          profileUsername: profile.username,
          followerCount: profile.followers,
          followingCount: profile.following,
          currentUser: widget.currentUser,
          token: widget.token,
          themeMode: widget.themeMode,
          onSessionUpdated: widget.onSessionUpdated,
          onProfileRefresh: _load,
          onOpenProfile: widget.onOpenUserProfile,
          isOwn: profile.username == widget.currentUser.username,
          initialTab: initialTab,
          followEnabled: widget.followEnabled,
        ),
      ),
    );
    widget.onShowNavBar?.call();
  }

  @override
  Widget build(BuildContext context) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    final profile = _profile;
    if (_loading || profile == null) {
      return const Scaffold(body: NeatLoader());
    }
    final isOwn = profile.username == widget.currentUser.username;
    // followEnabled may be true even for an other-city profile (DM shared post).
    // _forceOtherCity overrides it after we load the profile and detect the city.
    final effectiveFollowEnabled = widget.followEnabled && !_forceOtherCity;
    final feedPosts = widget.posts.where((p) => p.author == profile.username && !_deletedPostIds.contains(p.id)).toList();
    final fetched = _otherCityPosts?.where((p) => !_deletedPostIds.contains(p.id)).toList();
    // Prefer the fetched list (from userPostsEndpoint) over whatever
    // happened to be in the feed — the feed only holds a partial window.
    // Fall back to feedPosts while loading or for own profile.
    final userPosts = (fetched != null && fetched.isNotEmpty)
        ? fetched
        : feedPosts;
    return AbsorbPointer(
      absorbing: _autoNavigating,
      child: Scaffold(
      backgroundColor: isLight ? Colors.white : const Color(0xff000000),
      bottomNavigationBar: widget.onNavTap == null
          ? null
          : LegacyNavBar(
              isLight: isLight,
              currentIndex: widget.activeNavIndex,
              onTap: widget.onNavTap!,
              avatarUrl: widget.currentUser.avatarUrl,
              username: widget.currentUser.username,
            ),
      appBar: AppBar(
        backgroundColor: isLight ? Colors.white : const Color(0xff000000),
        centerTitle: false,
        titleSpacing: 12,
        title: Text(
          profile.username,
          style: TextStyle(
            fontWeight: FontWeight.w800,
            color: isLight ? Colors.black : Colors.white,
          ),
        ),
        actions: [
          if (profile.username == widget.currentUser.username && widget.currentUser.isAdmin)
            IconButton(
              tooltip: AppLocalizations.of(context).adminPanel,
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => AdminPanelPage(token: widget.token),
                ),
              ),
              icon: Icon(Icons.admin_panel_settings_rounded, color: isLight ? Colors.black : Colors.white),
            ),
          if (profile.username == widget.currentUser.username) ...[
            IconButton(
              tooltip: AppLocalizations.of(context).settings,
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => SettingsPage(
                    themeMode: widget.themeMode,
                    onThemeModeChanged: widget.onThemeModeChanged,
                    onLogout: widget.onLogout,
                    token: widget.token,
                    hasPassword: widget.currentUser.hasPassword,
                  ),
                ),
              ),
              icon: Icon(Icons.settings_rounded, color: isLight ? Colors.black : Colors.white),
            ),
          ],
          if (!isOwn)
            IconButton(
              tooltip: AppLocalizations.of(context).moreOptions,
              onPressed: _openProfileMoreSheet,
              icon: Icon(Icons.more_vert, color: isLight ? Colors.black : Colors.white),
            ),
        ],
      ),
      body: NestedScrollView(
        key: _nestedScrollKey,
        headerSliverBuilder: (_, _) => [
          SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      GestureDetector(
                        onTap: (profile.avatarZoomable && profile.avatarUrl.isNotEmpty)
                            ? () => _openAvatarFullscreen(profile)
                            : null,
                        child: CircleAvatar(
                          radius: 48,
                          backgroundColor: isLight ? const Color(0xffe6e9ef) : const Color(0xff2a2a2a),
                          foregroundImage:
                              avatarProvider(profile.username, profile.avatarUrl),
                          child: avatarProvider(
                                      profile.username, profile.avatarUrl) ==
                                  null
                              ? Text(
                                  initialFor(profile.username),
                                  style: TextStyle(color: isLight ? Colors.black : Colors.white, fontSize: 20),
                                )
                              : null,
                        ),
                      ),
                      const SizedBox(width: 20),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  profile.fullName.isEmpty ? profile.username : profile.fullName,
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                    color: isLight ? Colors.black : Colors.white,
                                  ),
                                ),
                                if (profile.isVerified) ...[
                                  const SizedBox(width: 4),
                                  const Icon(Icons.verified_rounded, size: 14, color: Color(0xff0095f6)),
                                ],
                              ],
                            ),
                            const SizedBox(height: 8),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                _Metric(label: AppLocalizations.of(context).metricPosts, value: '${profile.postCount + (_greecePosts?.length ?? 0)}', onTap: null),
                                _Metric(
                                  label: AppLocalizations.of(context).metricFollowers,
                                  value: '${profile.followers}',
                                  onTap: () => _openUserList(initialTab: 0),
                                ),
                                _Metric(
                                  label: AppLocalizations.of(context).metricFollowing,
                                  value: '${profile.following}',
                                  onTap: () => _openUserList(initialTab: 1),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (profile.bio.isNotEmpty) ...[
                        Text(
                          profile.bio,
                          style: TextStyle(
                            color: isLight ? const Color(0xff616161) : const Color(0xffb3b3b3),
                          ),
                        ),
                      ] else if (isOwn) ...[
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: GestureDetector(
                            onTap: _openEditProfile,
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                              decoration: BoxDecoration(
                                border: Border.all(
                                  color: isLight ? Colors.black : Colors.white,
                                  width: 1.0,
                                ),
                                borderRadius: BorderRadius.circular(20),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(Icons.add, size: 13, color: isLight ? Colors.black : Colors.white),
                                  const SizedBox(width: 4),
                                  Text(
                                    AppLocalizations.of(context).addBio,
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w500,
                                      color: isLight ? Colors.black : Colors.white,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                      if (!isOwn && profile.mutualsCount > 0) ...[
                        const SizedBox(height: 8),
                        _MutualsRow(
                          mutuals: profile.mutuals,
                          mutualsCount: profile.mutualsCount,
                          isLight: isLight,
                          onTap: widget.onOpenUserProfile,
                        ),
                      ],
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                  child: profile.username == widget.currentUser.username
                      ? OutlinedButton(onPressed: _openEditProfile, child: Text(AppLocalizations.of(context).editProfile))
                      : profile.isBlocked
                          ? SizedBox(
                              width: double.infinity,
                              child: OutlinedButton(
                                onPressed: _toggleBlock,
                                style: OutlinedButton.styleFrom(
                                  side: const BorderSide(color: Color(0xfff66c6c)),
                                  foregroundColor: const Color(0xfff66c6c),
                                ),
                                child: Text(AppLocalizations.of(context).unblock, style: const TextStyle(fontWeight: FontWeight.w600)),
                              ),
                            )
                          : profile.hasBlockedYou
                              ? const SizedBox.shrink()
                              : Row(
                                  children: [
                                    Expanded(
                                      child: (_followingOverride ?? profile.isFollowing)
                                          ? OutlinedButton(
                                              onPressed: effectiveFollowEnabled ? _toggleFollow : null,
                                              style: OutlinedButton.styleFrom(
                                                side: BorderSide(color: isLight ? Colors.black : Colors.white),
                                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                                                foregroundColor: isLight ? Colors.black : Colors.white,
                                              ),
                                              child: Text(AppLocalizations.of(context).following, style: const TextStyle(fontWeight: FontWeight.w600)),
                                            )
                                          : FilledButton(onPressed: effectiveFollowEnabled ? _toggleFollow : null, child: Text(profile.followsYou ? AppLocalizations.of(context).followBack : AppLocalizations.of(context).follow)),
                                    ),
                                    if (effectiveFollowEnabled) ...[
                                    const SizedBox(width: 12),
                                    SizedBox(
                                      height: 42,
                                      width: 42,
                                      child: OutlinedButton(
                                        onPressed: _startDirectMessage,
                                        style: OutlinedButton.styleFrom(
                                          padding: EdgeInsets.zero,
                                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                                        ),
                                        child: PostShareIcon(color: isLight ? Colors.black : Colors.white, size: 18),
                                      ),
                                    ),
                                    ],
                                  ],
                                ),
                ),
              ],
            ),
          ),
          SliverPersistentHeader(
            pinned: true,
            delegate: _ProfileTabBarDelegate(
              TabBar(
                controller: _tabController,
                dividerColor: Colors.transparent,
                indicatorColor: isLight ? Colors.black : Colors.white,
                indicatorSize: TabBarIndicatorSize.tab,
                labelColor: isLight ? Colors.black : Colors.white,
                unselectedLabelColor: isLight ? const Color(0xff9e9e9e) : const Color(0xff666666),
                tabs: const [
                  Tab(icon: Icon(Icons.grid_on_rounded, size: 22)),
                  Tab(icon: Icon(Icons.favorite_border_rounded, size: 22)),
                  Tab(icon: Icon(Icons.bookmark_border_rounded, size: 22)),
                ],
              ),
              isLight ? Colors.white : const Color(0xff000000),
            ),
          ),
        ],
        body: TabBarView(
          controller: _tabController,
          children: [
            // Tab 0: Posts — with city/Ελλάδα scope switcher
            _buildPostsTab(
              isOwn: isOwn,
              effectiveFollowEnabled: effectiveFollowEnabled,
              userPosts: userPosts,
              feedPostsEmpty: feedPosts.isEmpty,
            ),
            // Tab 1: Liked
            _buildLikedTab(isOwn),
            // Tab 2: Saved
            _buildSavedTab(isOwn),
          ],
        ),
      ),
    )); // Scaffold + AbsorbPointer
  }

  Widget _buildPostsTab({
    required bool isOwn,
    required bool effectiveFollowEnabled,
    required List<FeedPost> userPosts,
    required bool feedPostsEmpty,
  }) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    final textColor = isLight ? Colors.black : Colors.white;
    final dimColor = isLight ? const Color(0xff9e9e9e) : const Color(0xff666666);

    // Scope switcher row — tapping opens a small popup menu.
    Widget scopeSwitcher = GestureDetector(
      onTapUp: (details) async {
        final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
        final tapPos = details.globalPosition;
        final selected = await showMenu<String>(
          context: context,
          position: RelativeRect.fromLTRB(
            tapPos.dx, tapPos.dy, overlay.size.width - tapPos.dx, 0,
          ),
          items: [
            PopupMenuItem(
              value: 'city',
              height: 38,
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                if (_postScope == 'city')
                  const Icon(Icons.check_rounded, size: 13, color: Color(0xff34C759))
                else
                  const SizedBox(width: 13),
                const SizedBox(width: 7),
                Text(AppLocalizations.of(context).profileCityPostsLabel, style: TextStyle(fontSize: 13, fontWeight: _postScope == 'city' ? FontWeight.w600 : FontWeight.w400, color: textColor)),
              ]),
            ),
            PopupMenuItem(
              value: 'greece',
              height: 38,
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                if (_postScope == 'greece')
                  const Icon(Icons.check_rounded, size: 13, color: Color(0xff34C759))
                else
                  const SizedBox(width: 13),
                const SizedBox(width: 7),
                Text(AppLocalizations.of(context).profileGreecePostsLabel, style: TextStyle(fontSize: 13, fontWeight: _postScope == 'greece' ? FontWeight.w600 : FontWeight.w400, color: textColor)),
              ]),
            ),
          ],
          color: isLight ? Colors.white : const Color(0xff1c1c1e),
          elevation: 2,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        );
        if (selected != null && selected != _postScope && mounted) {
          setState(() => _postScope = selected);
          if (selected == 'greece') _loadGreecePosts(silent: _greecePosts != null);
        }
      },
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
              Text(
                _postScope == 'greece' ? AppLocalizations.of(context).greeceWord : AppLocalizations.of(context).city,
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: textColor),
              ),
              const SizedBox(width: 4),
              CustomPaint(size: const Size(7, 4), painter: _ChevronPainter(dimColor)),
          ],
        ),
      ),
    );

    if (_postScope == 'greece') {
      // Greece posts list.
      Widget greeceContent;
      if (_greecePostsLoading && (_greecePosts == null || _greecePosts!.isEmpty)) {
        greeceContent = const Expanded(child: NeatLoader());
      } else {
        final posts = _greecePosts ?? [];
        greeceContent = posts.isEmpty
            ? Expanded(child: Center(child: Text(AppLocalizations.of(context).profileNoGreecePosts, style: TextStyle(color: dimColor))))
            : Expanded(
                child: ListView.builder(
                  key: const PageStorageKey('greece'),
                  // ignore: deprecated_member_use
                  cacheExtent: _autoNavigating ? 30000.0 : null,
                  padding: const EdgeInsets.only(bottom: 120),
                  itemCount: posts.length,
                  itemBuilder: (_, i) {
                    final post = posts[i];
                    final key = _postKeys.putIfAbsent(post.id, () => GlobalKey());
                    Widget card = _buildPostCard(post, key: key, showCity: true);
                    if (post.id == _bouncePostId) {
                      card = _BounceHighlight(child: card);
                    }
                    return card;
                  },
                ),
              );
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [scopeSwitcher, greeceContent],
      );
    }

    // City posts list.
    Widget cityContent;
    if (!effectiveFollowEnabled && _otherCityPostsLoading && feedPostsEmpty) {
      cityContent = const Expanded(child: Center(child: CircularProgressIndicator()));
    } else if (userPosts.isEmpty) {
      cityContent = Expanded(child: CustomScrollView(slivers: [SliverFillRemaining(hasScrollBody: false, child: Center(child: Text(AppLocalizations.of(context).noPostsYet, style: const TextStyle(color: Color(0xffb3b3b3)))))]));
    } else {
      cityContent = Expanded(
        child: ListView.builder(
          key: const PageStorageKey('posts'),
          // ignore: deprecated_member_use
          cacheExtent: _autoNavigating ? 30000.0 : null,
          padding: const EdgeInsets.only(bottom: 120),
          itemCount: userPosts.length,
          itemBuilder: (_, i) {
            final post = userPosts[i];
            final key = _postKeys.putIfAbsent(post.id, () => GlobalKey());
            Widget card = _buildPostCard(post, key: key);
            if (post.id == _bouncePostId) {
              card = _BounceHighlight(child: card);
            }
            return card;
          },
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [scopeSwitcher, cityContent],
    );
  }

  Widget _buildLikedTab(bool isOwn) {
    if (!isOwn) {
      return const Center(child: Icon(Icons.lock_outline, size: 48, color: Color(0xffb3b3b3)));
    }
    if (_likedLoading) return const NeatLoader();
    final all = _likedPosts;
    if (all == null) return const SizedBox.shrink();

    final isLight = Theme.of(context).brightness == Brightness.light;
    final textColor = isLight ? Colors.black : Colors.white;
    final dimColor = isLight ? const Color(0xff9e9e9e) : const Color(0xff666666);

    final isGreece = _likedScope == 'greece';
    final liked = all.where((p) => p.scope == _likedScope).toList();

    Widget scopeSwitcher = GestureDetector(
      onTapUp: (details) async {
        final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
        final tapPos = details.globalPosition;
        final selected = await showMenu<String>(
          context: context,
          position: RelativeRect.fromLTRB(
            tapPos.dx, tapPos.dy, overlay.size.width - tapPos.dx, 0,
          ),
          items: [
            PopupMenuItem(
              value: 'city',
              height: 38,
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                if (_likedScope == 'city')
                  const Icon(Icons.check_rounded, size: 13, color: Color(0xff34C759))
                else
                  const SizedBox(width: 13),
                const SizedBox(width: 7),
                Text(AppLocalizations.of(context).profileCityLikesLabel, style: TextStyle(fontSize: 13, fontWeight: _likedScope == 'city' ? FontWeight.w600 : FontWeight.w400, color: textColor)),
              ]),
            ),
            PopupMenuItem(
              value: 'greece',
              height: 38,
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                if (_likedScope == 'greece')
                  const Icon(Icons.check_rounded, size: 13, color: Color(0xff34C759))
                else
                  const SizedBox(width: 13),
                const SizedBox(width: 7),
                Text(AppLocalizations.of(context).profileGreeceLikesLabel, style: TextStyle(fontSize: 13, fontWeight: _likedScope == 'greece' ? FontWeight.w600 : FontWeight.w400, color: textColor)),
              ]),
            ),
          ],
          color: isLight ? Colors.white : const Color(0xff1c1c1e),
          elevation: 2,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        );
        if (selected != null && selected != _likedScope && mounted) {
          setState(() => _likedScope = selected);
        }
      },
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
              Text(
                isGreece ? AppLocalizations.of(context).greeceWord : AppLocalizations.of(context).city,
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: textColor),
              ),
              const SizedBox(width: 4),
              CustomPaint(size: const Size(7, 4), painter: _ChevronPainter(dimColor)),
          ],
        ),
      ),
    );

    Widget content;
    if (liked.isEmpty) {
      content = Expanded(child: Center(child: Text(AppLocalizations.of(context).noLikedPosts, style: TextStyle(color: dimColor))));
    } else {
      content = Expanded(
        child: ListView.builder(
          key: PageStorageKey('liked_$_likedScope'),
          padding: const EdgeInsets.only(bottom: 120),
          itemCount: liked.length,
          itemBuilder: (_, i) => _buildPostCard(
            liked[i],
            key: ValueKey(liked[i].id),
            showCity: isGreece,
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [scopeSwitcher, content],
    );
  }

  Widget _buildSavedTab(bool isOwn) {
    if (!isOwn) {
      return const Center(child: Icon(Icons.lock_outline, size: 48, color: Color(0xffb3b3b3)));
    }
    if (_savedLoading) return const NeatLoader();
    final all = _savedPosts;
    if (all == null) return const SizedBox.shrink();

    final isLight = Theme.of(context).brightness == Brightness.light;
    final textColor = isLight ? Colors.black : Colors.white;
    final dimColor = isLight ? const Color(0xff9e9e9e) : const Color(0xff666666);

    // Filter by scope.
    final saved = all.where((p) => p.scope == _savedScope).toList();
    final isGreece = _savedScope == 'greece';

    Widget scopeSwitcher = GestureDetector(
      onTapUp: (details) async {
        final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
        final tapPos = details.globalPosition;
        final selected = await showMenu<String>(
          context: context,
          position: RelativeRect.fromLTRB(
            tapPos.dx, tapPos.dy, overlay.size.width - tapPos.dx, 0,
          ),
          items: [
            PopupMenuItem(
              value: 'city',
              height: 38,
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                if (_savedScope == 'city')
                  const Icon(Icons.check_rounded, size: 13, color: Color(0xff34C759))
                else
                  const SizedBox(width: 13),
                const SizedBox(width: 7),
                Text(AppLocalizations.of(context).profileCitySavedLabel, style: TextStyle(fontSize: 13, fontWeight: _savedScope == 'city' ? FontWeight.w600 : FontWeight.w400, color: textColor)),
              ]),
            ),
            PopupMenuItem(
              value: 'greece',
              height: 38,
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                if (_savedScope == 'greece')
                  const Icon(Icons.check_rounded, size: 13, color: Color(0xff34C759))
                else
                  const SizedBox(width: 13),
                const SizedBox(width: 7),
                Text(AppLocalizations.of(context).profileGreeceSavedLabel, style: TextStyle(fontSize: 13, fontWeight: _savedScope == 'greece' ? FontWeight.w600 : FontWeight.w400, color: textColor)),
              ]),
            ),
          ],
          color: isLight ? Colors.white : const Color(0xff1c1c1e),
          elevation: 2,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        );
        if (selected != null && selected != _savedScope && mounted) {
          setState(() => _savedScope = selected);
        }
      },
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
              Text(
                isGreece ? AppLocalizations.of(context).greeceWord : AppLocalizations.of(context).city,
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: textColor),
              ),
              const SizedBox(width: 4),
              CustomPaint(size: const Size(7, 4), painter: _ChevronPainter(dimColor)),
          ],
        ),
      ),
    );

    Widget content;
    if (saved.isEmpty) {
      content = Expanded(child: Center(child: Text(AppLocalizations.of(context).noSavedPosts, style: TextStyle(color: dimColor))));
    } else {
      content = Expanded(
        child: ListView.builder(
          key: PageStorageKey('saved_$_savedScope'),
          padding: const EdgeInsets.only(bottom: 120),
          itemCount: saved.length,
          itemBuilder: (_, i) => _buildPostCard(
            saved[i],
            key: ValueKey(saved[i].id),
            showCity: isGreece,
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [scopeSwitcher, content],
    );
  }

}


Uint8List? _dataUrlBytes(String value) {
  if (!value.startsWith('data:')) return null;
  final comma = value.indexOf(',');
  if (comma < 0) return null;
  try {
    return base64Decode(value.substring(comma + 1));
  } catch (_) {
    return null;
  }
}

// ── Instagram-style avatar fullscreen ────────────────────────────────────────

class _AvatarFullscreenPage extends StatefulWidget {
  const _AvatarFullscreenPage({
    required this.avatarUrl,
    required this.username,
    required this.isSelf,
    required this.initialFollowing,
    this.fallbackAvatarUrl = '',
    this.onToggleFollow,
  });
  final String avatarUrl;

  /// Shown if [avatarUrl] fails to load — it may be a file on the server that
  /// this device cannot reach right now, while the small inline copy is
  /// already in the profile payload and cannot fail.
  final String fallbackAvatarUrl;
  final String username;
  final bool isSelf;
  final bool initialFollowing;
  final Future<void> Function()? onToggleFollow;

  @override
  State<_AvatarFullscreenPage> createState() => _AvatarFullscreenPageState();
}

class _AvatarFullscreenPageState extends State<_AvatarFullscreenPage> {
  late bool _following = widget.initialFollowing;
  bool _toggling = false;

  /// True once the sharp copy has failed, so the build stops asking for it.
  bool _fullFailed = false;

  ImageProvider _imageProvider() {
    final source = _fullFailed && widget.fallbackAvatarUrl.isNotEmpty
        ? widget.fallbackAvatarUrl
        : widget.avatarUrl;
    final bytes = _dataUrlBytes(source);
    if (bytes != null) return MemoryImage(bytes);
    final url = source.startsWith('/') ? '$apiBaseUrl$source' : source;
    final provider = CachedNetworkImageProvider(
      url,
      errorListener: (_) {
        if (mounted && !_fullFailed) setState(() => _fullFailed = true);
      },
    );
    return provider;
  }

  Future<void> _toggle() async {
    if (_toggling) return;
    setState(() { _toggling = true; _following = !_following; });
    try {
      await widget.onToggleFollow?.call();
    } finally {
      if (mounted) setState(() => _toggling = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final provider = _imageProvider();
    return GestureDetector(
      onTap: () => Navigator.of(context).pop(),
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: Stack(
          fit: StackFit.expand,
          children: [
            // Blur the underlying profile page (shows through via opaque: false route)
            BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
              child: Container(color: Colors.black.withValues(alpha: 0.35)),
            ),
            // Circle avatar + button
            SafeArea(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Spacer(),
                  // Circle PFP
                  Container(
                    width: 240,
                    height: 240,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      image: DecorationImage(image: provider, fit: BoxFit.cover),
                    ),
                  ),
                  const Spacer(),
                  // Follow button (other users in same city only)
                  if (!widget.isSelf && widget.onToggleFollow != null)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 0, 20, 40),
                      child: GestureDetector(
                        onTap: _toggle,
                        child: AnimatedContainer(
                          duration: const Duration(milliseconds: 200),
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(vertical: 9),
                          decoration: BoxDecoration(
                            color: _following
                                ? Colors.transparent
                                : const Color(0xff3897f0),
                            borderRadius: BorderRadius.circular(14),
                            border: _following
                                ? Border.all(color: Colors.white70, width: 1.5)
                                : null,
                          ),
                          child: Center(
                            child: _toggling
                                ? const SizedBox(
                                    width: 20,
                                    height: 20,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: Colors.white,
                                    ),
                                  )
                                : Text(
                                    _following ? AppLocalizations.of(context).following : AppLocalizations.of(context).follow,
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 16,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                          ),
                        ),
                      ),
                    )
                  else
                    const SizedBox(height: 40),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _BounceHighlight extends StatefulWidget {
  const _BounceHighlight({required this.child});
  final Widget child;
  @override
  State<_BounceHighlight> createState() => _BounceHighlightState();
}

class _BounceHighlightState extends State<_BounceHighlight>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 230),
  );
  late final Animation<double> _scale =
      Tween<double>(begin: 1.0, end: 1.025)
          .animate(CurvedAnimation(parent: _ctrl, curve: Curves.easeInOut));

  @override
  void initState() {
    super.initState();
    _ctrl.forward()
        .then((_) => _ctrl.reverse())
        .then((_) => _ctrl.forward())
        .then((_) => _ctrl.reverse());
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
        animation: _scale,
        builder: (_, child) => Transform.scale(scale: _scale.value, child: child),
        child: widget.child,
      );
}

class _Metric extends StatelessWidget {
  const _Metric({
    required this.label,
    required this.value,
    required this.onTap,
  });
  final String label;
  final String value;
  final VoidCallback? onTap;
  @override
  Widget build(BuildContext context) {
    final child = Column(
      children: [
        Text(
          value,
          style: TextStyle(
            fontWeight: FontWeight.w800,
            fontSize: 16,
            color: Theme.of(context).brightness == Brightness.light
                ? Colors.black
                : Colors.white,
          ),
        ),
        Text(
          label,
          style: TextStyle(
            color: Theme.of(context).brightness == Brightness.light
                ? const Color(0xff616161)
                : const Color(0xffb3b3b3),
          ),
        ),
      ],
    );
    return onTap == null ? child : InkWell(onTap: onTap, child: child);
  }
}

class _MutualsRow extends StatelessWidget {
  const _MutualsRow({
    required this.mutuals,
    required this.mutualsCount,
    required this.isLight,
    required this.onTap,
  });

  final List<MutualUser> mutuals;
  final int mutualsCount;
  final bool isLight;
  final ValueChanged<String> onTap;

  @override
  Widget build(BuildContext context) {
    final subClr = isLight ? const Color(0xff616161) : const Color(0xffb3b3b3);
    final boldClr = isLight ? Colors.black : Colors.white;

    // Build the label spans: "Followed by user1, user2 and 3 others"
    final preview = mutuals.take(3).toList();
    final extra = mutualsCount - preview.length;

    final l10n = AppLocalizations.of(context);
    final spans = <InlineSpan>[
      TextSpan(text: l10n.followedByPrefix, style: TextStyle(color: subClr, fontSize: 13)),
    ];
    for (var i = 0; i < preview.length; i++) {
      spans.add(
        WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: GestureDetector(
            onTap: () => onTap(preview[i].username),
            child: Text(
              preview[i].username,
              style: TextStyle(
                color: boldClr,
                fontWeight: FontWeight.w700,
                fontSize: 13,
              ),
            ),
          ),
        ),
      );
      if (i < preview.length - 1 || extra > 0) {
        final isLastPreview = i == preview.length - 1;
        final sep = isLastPreview ? l10n.listAnd : ', ';
        spans.add(TextSpan(text: sep, style: TextStyle(color: subClr, fontSize: 13)));
      }
    }
    if (extra > 0) {
      spans.add(
        TextSpan(
          text: l10n.likedByOthers(extra),
          style: TextStyle(color: boldClr, fontWeight: FontWeight.w700, fontSize: 13),
        ),
      );
    }

    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        // Overlapping mini avatars
        SizedBox(
          width: preview.length * 16.0 + 8,
          height: 22,
          child: Stack(
            children: [
              for (var i = 0; i < preview.length; i++)
                Positioned(
                  left: i * 16.0,
                  child: Container(
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: isLight ? Colors.white : const Color(0xff000000),
                        width: 1.5,
                      ),
                    ),
                    child: CircleAvatar(
                      radius: 9,
                      backgroundColor: isLight ? const Color(0xffe6e9ef) : const Color(0xff2a2a2a),
                      foregroundImage: avatarProvider(
                          preview[i].username, preview[i].avatarUrl),
                      child: avatarProvider(preview[i].username,
                                  preview[i].avatarUrl) ==
                              null
                          ? Text(
                              initialFor(preview[i].username),
                              style: TextStyle(
                                fontSize: 7,
                                color: isLight ? Colors.black : Colors.white,
                              ),
                            )
                          : null,
                    ),
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(width: 4),
        Expanded(
          child: Text.rich(TextSpan(children: spans)),
        ),
      ],
    );
  }
}

class _EditorField extends StatelessWidget {
  const _EditorField({
    required this.controller,
    required this.label,
    this.maxLines = 1,
    this.maxLength,
    this.readOnly = false,
    this.onTap,
    this.helper,
  });

  final TextEditingController controller;
  final String label;
  final int maxLines;
  final int? maxLength;
  final bool readOnly;

  /// Set when the value is chosen somewhere else — the city comes from the
  /// map, never from typing.
  final VoidCallback? onTap;
  final String? helper;

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: controller,
      // TextField defaults minLines to maxLines when it's left unset, which
      // is what kept bio permanently reserved at its full 3-line height even
      // empty — this lets it start as slim as the single-line fields above
      // it and only grow as the typed bio actually wraps.
      minLines: 1,
      maxLines: maxLines,
      maxLength: maxLength,
      readOnly: readOnly,
      onTap: onTap,
      // Centers the placeholder (and, for the single-line fields, the typed
      // value) within the field's now-shorter height — without this a tall
      // multi-line box like bio left its empty-state label pinned to the
      // top, floating in otherwise-empty space.
      textAlignVertical: TextAlignVertical.center,
      style: TextStyle(
        color: Theme.of(context).brightness == Brightness.light
            ? Colors.black
            : Colors.white,
      ),
      cursorColor: Theme.of(context).brightness == Brightness.light
          ? Colors.black
          : Colors.white,
      decoration: InputDecoration(
        labelText: label,
        helperText: helper,
        helperMaxLines: 2,
        // Tighter than the default filled-field padding, which read as
        // noticeably taller than it needed to be for a one-line value.
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        helperStyle: TextStyle(
          color: Theme.of(context).brightness == Brightness.light
              ? const Color(0xff6b7280)
              : const Color(0xff9c9c9c),
          fontSize: 12,
        ),
        suffixIcon: onTap == null
            ? null
            : Icon(
                Icons.chevron_right_rounded,
                color: Theme.of(context).brightness == Brightness.light
                    ? const Color(0xff9aa1ad)
                    : const Color(0xff6c6c6c),
              ),
        labelStyle: TextStyle(
          color: Theme.of(context).brightness == Brightness.light
              ? const Color(0xff6b7280)
              : const Color(0xff9c9c9c),
        ),
        filled: true,
        fillColor: Theme.of(context).brightness == Brightness.light
            ? Colors.white
            : const Color(0xff000000),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(18),
          borderSide: BorderSide(
            color: Theme.of(context).brightness == Brightness.light
                ? const Color(0xffd9dee6)
                : const Color(0xff2a2a2a),
          ),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(18),
          borderSide: BorderSide(
            color: Theme.of(context).brightness == Brightness.light
                ? Colors.black
                : Colors.white,
          ),
        ),
      ),
    );
  }
}

class _AvatarPreview extends StatelessWidget {
  const _AvatarPreview({required this.url, this.decodeWidth});

  final String url;

  /// Caps the decoded bitmap width (physical px). Sized to the display box so
  /// a full-res photo isn't decoded into a small thumbnail.
  final int? decodeWidth;

  @override
  Widget build(BuildContext context) {
    if (url.startsWith('data:')) {
      final comma = url.indexOf(',');
      if (comma > -1) {
        try {
          return Image.memory(
            base64Decode(url.substring(comma + 1)),
            fit: BoxFit.cover,
            cacheWidth: decodeWidth,
          );
        } catch (_) {}
      }
    }
    return CachedNetworkImage(
      imageUrl: url,
      cacheManager: imageCacheManager,
      fit: BoxFit.cover,
      memCacheWidth: decodeWidth,
      fadeInDuration: Duration.zero,
    );
  }
}

class _EditProfileSheet extends StatefulWidget {
  const _EditProfileSheet({
    required this.token,
    required this.profile,
    required this.imagePicker,
    required this.onSaved,
    required this.themeMode,
    required this.onThemeModeChanged,
  });

  final String token;
  final UserProfile profile;
  final ImagePicker imagePicker;
  final ValueChanged<UserProfile> onSaved;
  final ThemeMode themeMode;
  final ValueChanged<ThemeMode> onThemeModeChanged;

  @override
  State<_EditProfileSheet> createState() => _EditProfileSheetState();
}

class _EditProfileSheetState extends State<_EditProfileSheet> {
  late final TextEditingController _usernameController;
  late final TextEditingController _emailController;
  late final TextEditingController _nameController;
  late final TextEditingController _bioController;
  late final TextEditingController _cityController;
  String _avatarUrl = '';
  bool _saving = false;
  late bool _avatarZoomable;

  @override
  void initState() {
    super.initState();
    _usernameController = TextEditingController(text: widget.profile.username);
    _emailController = TextEditingController(text: widget.profile.email);
    _nameController = TextEditingController(text: widget.profile.fullName);
    _bioController = TextEditingController(text: widget.profile.bio);
    _cityController = TextEditingController(text: widget.profile.city);
    _avatarUrl = widget.profile.avatarUrl;
    _avatarZoomable = widget.profile.avatarZoomable;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Ensures the sheet repaints immediately when the theme toggles while open.
    setState(() {});
  }

  @override
  void dispose() {
    _usernameController.dispose();
    _emailController.dispose();
    _nameController.dispose();
    _bioController.dispose();
    _cityController.dispose();
    super.dispose();
  }

  /// True while the picked photo is still being decoded, rotated and cropped.
  ///
  /// Save is disabled for its duration. Without it, tapping Save during those
  /// seconds sent the *old* `_avatarUrl` — the request succeeded, the sheet
  /// closed, and the new picture was silently dropped. That looked like a
  /// slow-network bug because that is when the window is wide enough to hit.
  bool _preparingAvatar = false;

  /// Whether this sheet picked a new picture, as opposed to only editing text.
  ///
  /// The avatar rides in the save as ~240 KB of base64, and it used to be sent
  /// on every save -- so changing nothing but your bio re-uploaded your whole
  /// photo, which on a weak connection is the difference between a save that
  /// works and one that times out. The server keeps whatever it already has
  /// when the field is absent.
  bool _avatarChanged = false;

  /// The picked JPEG itself, so the save can send it as a binary file instead
  /// of base64 inside JSON — a third fewer bytes on the app's largest upload.
  /// The data URL in [_avatarUrl] is still what the UI draws from.
  Uint8List? _avatarBytes;

  Future<void> _pickAvatar() async {
    final picked = await widget.imagePicker.pickImage(
      source: ImageSource.gallery,
      imageQuality: 95,
    );
    if (picked == null || !mounted) return;
    setState(() => _preparingAvatar = true);
    try {
      final rawBytes = await picked.readAsBytes();
      if (!mounted) return;
      // Always decode+re-encode to bake EXIF rotation into pixels on all platforms.
      final fixed = await compute(_fixExifAndEncode, rawBytes);
      if (!mounted) return;
      Uint8List? cropped;
      await Navigator.of(context).push<void>(MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => _CropAvatarPage(
          bytes: fixed,
          onCrop: (b) => cropped = b,
        ),
      ));
      if (cropped == null || !mounted) return;
      setState(() {
        _avatarUrl = 'data:image/jpeg;base64,${base64Encode(cropped!)}';
        _avatarBytes = cropped;
        _avatarChanged = true;
      });
    } finally {
      if (mounted) setState(() => _preparingAvatar = false);
    }
  }

  Future<void> _save() async {
    if (_saving || _preparingAvatar) return;
    setState(() => _saving = true);
    try {
      final body = <String, dynamic>{
        'username': _usernameController.text.trim(),
        'fullName': _nameController.text.trim(),
        'bio': _bioController.text.trim(),
        'city': _cityController.text.trim(),
        'avatarZoomable': _avatarZoomable,
      };
      // Only when it actually changed. Omitting it leaves the server's copy
      // alone, and turns a text-only edit from a ~240 KB upload into a
      // fraction of a kilobyte — which is most saves, on the connection where
      // it matters most.
      // Only when there is no binary to send — a build talking to an older
      // server, or a crop that produced no bytes. Otherwise the picture rides
      // as a file part and this would duplicate it.
      if (_avatarChanged && _avatarBytes == null) body['avatarUrl'] = _avatarUrl;

      // Everything below happens without waiting for the network, and that is
      // the whole point. The bytes are already on this device, so showing them
      // needs no server; waiting for one is what made a bad connection look
      // like a broken app. See ProfileSaveQueue.
      final _newCity = _cityController.text.trim();
      final _cityChanged = _newCity.isNotEmpty && _newCity != widget.profile.city;
      final optimistic = widget.profile.copyWith(
        avatarUrl: _avatarChanged ? _avatarUrl : null,
        bio: _bioController.text.trim(),
        fullName: _nameController.text.trim(),
        city: _newCity,
        // Lock city change immediately so opening edit profile again right away
        // shows the picker disabled — no waiting for the server round-trip.
        canChangeCity: _cityChanged ? false : null,
      );
      if (_avatarChanged) {
        AvatarStore.update(
          username: widget.profile.username,
          previousUrl: widget.profile.avatarUrl,
          url: _avatarUrl,
        );
      }
      widget.onSaved(optimistic);

      await ProfileSaveQueue.enqueue(
        token: widget.token,
        body: body,
        username: widget.profile.username,
        previousAvatarUrl: widget.profile.avatarUrl,
        imageBytes: _avatarChanged ? _avatarBytes : null,
      );

      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      // Only reachable if the *local* work failed — encoding the body, or
      // writing the job. The upload itself cannot fail this far.
      debugPrint('[profile-save] could not queue: $e');
      if (mounted) {
        _reportSaveFailure(AppLocalizations.of(context).couldNotSaveProfile);
      }
    }
  }

  /// Leaves the sheet open with everything still filled in, so the fix is one
  /// more tap on Save rather than picking the photo again.
  void _reportSaveFailure(String message) {
    setState(() => _saving = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  /// The date the hold lifts, as the user would write it.
  String _formatCityUnlock(DateTime? when) {
    if (when == null) return '—';
    final local = when.toLocal();
    return '${local.day.toString().padLeft(2, '0')}/'
        '${local.month.toString().padLeft(2, '0')}/${local.year}';
  }

  /// Opens the map to pick a new home city.
  ///
  /// Refused politely when the month is not up. The server decides, so this
  /// only saves somebody choosing a city on a map and then being told no.
  Future<void> _changeCity() async {
    if (!widget.profile.canChangeCity) return;
    final picked = await Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (_) => CityPickPage(
          token: widget.token,
          username: widget.profile.username,
          homeCity: widget.profile.city, // hides current city pin on bio map
        ),
      ),
    );
    if (!mounted || picked == null || picked.isEmpty) return;
    if (picked == _cityController.text) return;
    // Shown in the field; it reaches the server with the rest of the form
    // when Save is pressed, like every other value here.
    setState(() => _cityController.text = picked);
  }

  @override
  Widget build(BuildContext context) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    // Not _dataUrlBytes: the server now sends avatars as URLs, and decoding
    // one as base64 returns nothing — which is why this sheet showed the
    // letter placeholder instead of the picture the profile behind it was
    // already displaying. avatarProvider handles both forms, including the
    // data URL this holds after a new photo is picked.
    final avatarImage = avatarProvider(widget.profile.username, _avatarUrl);
    return Container(
      decoration: BoxDecoration(
        color: isLight ? Colors.white : const Color(0xff000000),
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        border: isLight
            ? null
            : Border.all(color: const Color(0xff2a2a2a), width: 0.5),
      ),
      child: SafeArea(
        child: SingleChildScrollView(
          padding: EdgeInsets.only(
            left: 16,
            right: 16,
            top: 8,
            bottom: MediaQuery.viewInsetsOf(context).bottom + 16,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
            Row(
              children: [
                TextButton(
                  onPressed: _saving ? null : () => Navigator.of(context).pop(),
                  child: Text(AppLocalizations.of(context).cancel),
                ),
                const Spacer(),
                Text(
                  AppLocalizations.of(context).editProfile,
                  style: TextStyle(
                    color: Theme.of(context).brightness == Brightness.light
                        ? Colors.black
                        : Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const Spacer(),
                TextButton(
                  onPressed: (_saving || _preparingAvatar) ? null : _save,
                  child: Text(
                    _preparingAvatar
                        ? AppLocalizations.of(context).preparingPhoto
                        : AppLocalizations.of(context).save,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Center(
              child: Stack(
                children: [
                  CircleAvatar(
                    radius: 44,
                    backgroundColor: Theme.of(context).brightness == Brightness.light
                        ? const Color(0xffe6e9ef)
                        : const Color(0xff2a2a2a),
                    foregroundImage: avatarImage,
                    child: avatarImage == null
                        ? Text(
                            initialFor(widget.profile.username),
                            style: TextStyle(
                              color: Theme.of(context).brightness == Brightness.light
                                  ? Colors.black
                                  : Colors.white,
                            ),
                          )
                        : null,
                  ),
                  Positioned(
                    right: 0,
                    bottom: 0,
                    child: GestureDetector(
                      onTap: _saving ? null : _pickAvatar,
                      child: Container(
                        padding: const EdgeInsets.all(8),
                        decoration: const BoxDecoration(
                          color: Colors.white,
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(
                          Icons.photo_camera_outlined,
                          color: Colors.black,
                          size: 18,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            _EditorField(
              controller: _usernameController,
              label: AppLocalizations.of(context).username,
            ),
            const SizedBox(height: 12),
            _EditorField(
              controller: _nameController,
              label: AppLocalizations.of(context).fieldName,
            ),
            // Shown but not editable. Changing it is how somebody would take
            // an account away from its owner, and it is the address a provider
            // sign-in is matched against — so it is not a free-text field.
            // Empty only for an account created with no address at all.
            if (widget.profile.email.isNotEmpty) ...[
              const SizedBox(height: 12),
              _EditorField(
                controller: _emailController,
                label: AppLocalizations.of(context).email,
                readOnly: true,
              ),
            ],
            const SizedBox(height: 12),
            _EditorField(
              controller: _cityController,
              label: AppLocalizations.of(context).city,
              // Never typed: it has to be a city the app knows, so it is
              // picked on the same map as at sign-up.
              readOnly: true,
              onTap: _changeCity,
              helper: widget.profile.canChangeCity
                  ? AppLocalizations.of(context).cityChangeHint
                  : AppLocalizations.of(context).cityChangeLocked(
                      _formatCityUnlock(widget.profile.cityChangeAllowedAt),
                    ),
            ),
            const SizedBox(height: 12),
            _EditorField(
              controller: _bioController,
              label: AppLocalizations.of(context).fieldBio,
              maxLines: 3,
              maxLength: 150,
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: Text(
                    AppLocalizations.of(context).allowAvatarZoom,
                    style: TextStyle(
                      color: Theme.of(context).brightness == Brightness.light
                          ? Colors.black
                          : Colors.white,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                Switch(
                  value: _avatarZoomable,
                  onChanged: (v) => setState(() => _avatarZoomable = v),
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  );
  }
}

class _SavedPostsPage extends StatefulWidget {
  const _SavedPostsPage({
    required this.posts,
    required this.themeMode,
    required this.onOpenPost,
  });

  final List<FeedPost> posts;
  final ThemeMode themeMode;
  final void Function(String author, int postId) onOpenPost;

  @override
  State<_SavedPostsPage> createState() => _SavedPostsPageState();
}

class _SavedPostsPageState extends State<_SavedPostsPage> {
  final _search = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  List<FeedPost> get _filtered {
    if (_query.isEmpty) return widget.posts;
    final q = _query.toLowerCase();
    return widget.posts
        .where((p) =>
            p.author.toLowerCase().contains(q) ||
            p.text.toLowerCase().contains(q))
        .toList();
  }

  @override
  Widget build(BuildContext context) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    return Scaffold(
      backgroundColor:
          isLight ? Colors.white : const Color(0xff000000),
      appBar: AppBar(
        backgroundColor: isLight ? Colors.white : const Color(0xff000000),
        iconTheme: IconThemeData(color: isLight ? Colors.black : Colors.white),
        title: Text(
          AppLocalizations.of(context).savedTitle,
          style: TextStyle(
            fontWeight: FontWeight.w800,
            color: isLight ? Colors.black : Colors.white,
          ),
        ),
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
            child: TextField(
              controller: _search,
              onChanged: (v) => setState(() => _query = v.trim()),
              style:
                  TextStyle(color: isLight ? Colors.black : Colors.white),
              cursorColor: isLight ? Colors.black : Colors.white,
              decoration: InputDecoration(
                prefixIcon: Icon(
                  Icons.search,
                  color: isLight
                      ? const Color(0xff8b95a3)
                      : const Color(0xffa6a6a6),
                ),
                hintText: AppLocalizations.of(context).searchSavedPosts,
                hintStyle: TextStyle(
                  color: isLight
                      ? const Color(0xff8b95a3)
                      : const Color(0xff8f8f8f),
                ),
                filled: true,
                fillColor:
                    isLight ? Colors.white : const Color(0xff141414),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(16),
                  borderSide: BorderSide(
                    color: isLight
                        ? const Color(0xffd9dee6)
                        : const Color(0xff2a2a2a),
                  ),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(16),
                  borderSide: BorderSide(
                    color: isLight
                        ? const Color(0xffd9dee6)
                        : const Color(0xff2a2a2a),
                  ),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(16),
                  borderSide:
                      BorderSide(color: isLight ? Colors.black : Colors.white),
                ),
              ),
            ),
          ),
          Expanded(
            child: _filtered.isEmpty
                ? Center(
                    child: Text(
                      _query.isEmpty ? AppLocalizations.of(context).noSavedPosts : AppLocalizations.of(context).noResultsShort,
                      style: TextStyle(
                        color: isLight
                            ? const Color(0xff616161)
                            : const Color(0xffb7b7b7),
                      ),
                    ),
                  )
                : ListView.separated(
                    itemCount: _filtered.length,
                    separatorBuilder: (_, _) => Divider(
                      height: 1,
                      color: isLight
                          ? const Color(0xffd9dee6)
                          : const Color(0xff242424),
                    ),
                    itemBuilder: (context, index) {
                      final post = _filtered[index];
                      return InkWell(
                        onTap: () {
                          Navigator.of(context).pop();
                          widget.onOpenPost(post.author, post.id);
                        },
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 16, vertical: 12),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              CircleAvatar(
                                radius: 18,
                                backgroundColor: isLight
                                    ? const Color(0xffe6e9ef)
                                    : const Color(0xff2a2a2a),
                                child: Text(
                                  initialFor(post.author),
                                  style: TextStyle(
                                    color:
                                        isLight ? Colors.black : Colors.white,
                                    fontSize: 13,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      post.author,
                                      style: TextStyle(
                                        color: isLight
                                            ? Colors.black
                                            : Colors.white,
                                        fontWeight: FontWeight.w700,
                                        fontSize: 14,
                                      ),
                                    ),
                                    const SizedBox(height: 3),
                                    Text(
                                      post.text,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: isLight
                                            ? const Color(0xff444444)
                                            : const Color(0xffb3b3b3),
                                        fontSize: 13.5,
                                        height: 1.35,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              if (post.imageUrl.isNotEmpty)
                                Padding(
                                  padding: const EdgeInsets.only(left: 10),
                                  child: ClipRRect(
                                    borderRadius: BorderRadius.circular(8),
                                    child: SizedBox(
                                      width: 52,
                                      height: 52,
                                      child: _AvatarPreview(url: post.imageUrl, decodeWidth: 156),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class _UserListPage extends StatefulWidget {
  const _UserListPage({
    required this.profileUsername,
    required this.followerCount,
    required this.followingCount,
    required this.currentUser,
    required this.token,
    required this.themeMode,
    required this.onSessionUpdated,
    required this.onProfileRefresh,
    required this.onOpenProfile,
    required this.isOwn,
    this.initialTab = 0,
    this.followEnabled = true,
  });

  final String profileUsername;
  final int followerCount;
  final int followingCount;
  final UserProfile currentUser;
  final String token;
  final ThemeMode themeMode;
  final ValueChanged<AuthSession> onSessionUpdated;
  final Future<void> Function() onProfileRefresh;
  final ValueChanged<String> onOpenProfile;
  final bool isOwn;
  final int initialTab;
  final bool followEnabled;

  @override
  State<_UserListPage> createState() => _UserListPageState();
}

enum _SortMode { defaultOrder, newestFirst, oldestFirst }

class _UserListPageState extends State<_UserListPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabController;
  final _followersSearch = TextEditingController();
  final _followingSearch = TextEditingController();
  String _followersQuery = '';
  String _followingQuery = '';
  _SortMode _sortMode = _SortMode.defaultOrder;

  List<UserProfile> _followers = [];
  List<UserProfile> _following = [];
  bool _followersLoading = true;
  bool _followingLoading = true;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(
        length: 2, vsync: this, initialIndex: widget.initialTab);
    _loadFollowers();
    _loadFollowing();
  }

  @override
  void dispose() {
    _tabController.dispose();
    _followersSearch.dispose();
    _followingSearch.dispose();
    super.dispose();
  }

  Future<void> _loadFollowers() async {
    final res = await http.get(
      followersEndpoint(widget.profileUsername),
      headers: authGetHeaders(widget.token),
    );
    if (!mounted || res.statusCode != 200) {
      if (mounted) setState(() => _followersLoading = false);
      return;
    }
    final decoded = jsonDecode(res.body) as Map<String, dynamic>;
    final users = (decoded['users'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(UserProfile.fromJson)
        .toList();
    setState(() {
      _followers = widget.isOwn
          ? users.map((u) => u.copyWith(followsYou: true)).toList()
          : users;
      _followersLoading = false;
    });
  }

  Future<void> _loadFollowing() async {
    final res = await http.get(
      followingEndpoint(widget.profileUsername),
      headers: authGetHeaders(widget.token),
    );
    if (!mounted || res.statusCode != 200) {
      if (mounted) setState(() => _followingLoading = false);
      return;
    }
    final decoded = jsonDecode(res.body) as Map<String, dynamic>;
    setState(() {
      _following = (decoded['users'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(UserProfile.fromJson)
          .toList();
      _followingLoading = false;
    });
  }

  Future<void> _toggleFollow(UserProfile user) async {
    final res = await http.post(
      followEndpoint(user.username),
      headers: authJsonHeaders(widget.token),
      body: jsonEncode({'follow': !user.isFollowing}),
    );
    if (res.statusCode != 200 || !mounted) return;
    final decoded = jsonDecode(res.body) as Map<String, dynamic>;
    final updated =
        UserProfile.fromJson(decoded['user'] as Map<String, dynamic>);
    setState(() {
      final fi = _followers.indexWhere((u) => u.username == user.username);
      if (fi != -1) _followers[fi] = updated;
      final wi = _following.indexWhere((u) => u.username == user.username);
      if (wi != -1) _following[wi] = updated;
    });
    widget.onSessionUpdated(AuthSession(
      token: widget.token,
      user: UserProfile.fromJson(decoded['viewer'] as Map<String, dynamic>),
    ));
    await widget.onProfileRefresh();
  }

  List<UserProfile> _filterAndSort(List<UserProfile> list, String q) {
    var result = q.isEmpty
        ? List<UserProfile>.of(list)
        : list
            .where((u) =>
                u.username.toLowerCase().contains(q.toLowerCase()) ||
                u.fullName.toLowerCase().contains(q.toLowerCase()))
            .toList();
    switch (_sortMode) {
      case _SortMode.newestFirst:
        return result.reversed.toList();
      case _SortMode.oldestFirst:
        return result; // original API order = oldest first
      case _SortMode.defaultOrder:
        return result;
    }
  }

  void _showSortSheet(BuildContext context, bool isLight) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: isLight ? Colors.white : const Color(0xff141414),
      shape: sheetShape(radius: 16, isLight: isLight),
      builder: (_) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 8),
            Container(
              width: 36,
              height: 4,
              decoration: BoxDecoration(
                color: isLight
                    ? const Color(0xffd0d0d0)
                    : const Color(0xff4a4a4a),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const SizedBox(height: 16),
            for (final mode in _SortMode.values)
              ListTile(
                title: Text(
                  _sortLabel(mode, AppLocalizations.of(context)),
                  style: TextStyle(
                    color: isLight ? Colors.black : Colors.white,
                    fontWeight: _sortMode == mode
                        ? FontWeight.w700
                        : FontWeight.w400,
                    fontSize: 15,
                  ),
                ),
                trailing: _sortMode == mode
                    ? Icon(Icons.check,
                        color: isLight ? Colors.black : Colors.white, size: 20)
                    : null,
                onTap: () {
                  setState(() => _sortMode = mode);
                  Navigator.of(context).pop();
                },
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  String _sortLabel(_SortMode mode, AppLocalizations l10n) => switch (mode) {
        _SortMode.defaultOrder => l10n.sortDefault,
        _SortMode.newestFirst => l10n.sortNewest,
        _SortMode.oldestFirst => l10n.sortOldest,
      };

  @override
  Widget build(BuildContext context) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    final bg = isLight ? Colors.white : const Color(0xff000000);
    return Scaffold(
      backgroundColor: bg,
      appBar: AppBar(
        backgroundColor: bg,
        elevation: 0,
        surfaceTintColor: Colors.transparent,
        iconTheme: IconThemeData(color: isLight ? Colors.black : Colors.white),
        title: Text(
          widget.profileUsername,
          style: TextStyle(
            fontWeight: FontWeight.w700,
            fontSize: 18,
            color: isLight ? Colors.black : Colors.white,
          ),
        ),
        centerTitle: true,
      ),
      body: Column(
        children: [
          TabBar(
            controller: _tabController,
            labelColor: isLight ? Colors.black : Colors.white,
            unselectedLabelColor:
                isLight ? const Color(0xff8b95a3) : const Color(0xff666666),
            labelStyle:
                const TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
            unselectedLabelStyle:
                const TextStyle(fontWeight: FontWeight.w500, fontSize: 14),
            indicator: UnderlineTabIndicator(
              borderSide: BorderSide(
                width: 2.0,
                color: isLight ? Colors.black : Colors.white,
              ),
              insets: EdgeInsets.zero,
            ),
            indicatorSize: TabBarIndicatorSize.tab,
            dividerColor: Colors.transparent,
            tabs: [
              Tab(text: AppLocalizations.of(context).followersTitle(widget.followerCount)),
              Tab(text: AppLocalizations.of(context).followingTitle(widget.followingCount)),
            ],
          ),
          Expanded(
            child: TabBarView(
        controller: _tabController,
        children: [
          _buildTab(
            loading: _followersLoading,
            users: _filterAndSort(_followers, _followersQuery),
            searchCtrl: _followersSearch,
            onSearch: (v) => setState(() => _followersQuery = v.trim()),
            query: _followersQuery,
            isLight: isLight,
          ),
          _buildTab(
            loading: _followingLoading,
            users: _filterAndSort(_following, _followingQuery),
            searchCtrl: _followingSearch,
            onSearch: (v) => setState(() => _followingQuery = v.trim()),
            query: _followingQuery,
            isLight: isLight,
          ),
        ],
            ),
          ), // Expanded
        ], // Column children
      ), // Column / body
    ); // Scaffold
  }

  Widget _buildTab({
    required bool loading,
    required List<UserProfile> users,
    required TextEditingController searchCtrl,
    required ValueChanged<String> onSearch,
    required String query,
    required bool isLight,
  }) {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
          child: Container(
            height: 40,
            decoration: BoxDecoration(
              color: isLight ? const Color(0xfff4f6f8) : const Color(0xff141414),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: isLight ? const Color(0xffe8eaed) : const Color(0xff2a2a2a)),
            ),
            child: TextField(
              controller: searchCtrl,
              onChanged: onSearch,
              style: TextStyle(color: isLight ? Colors.black : Colors.white, fontSize: 15),
              cursorColor: const Color(0xff3897f0),
              decoration: InputDecoration(
                hintText: AppLocalizations.of(context).navSearch,
                hintStyle: TextStyle(
                    color: isLight ? const Color(0xff737373) : const Color(0xff8e8e8e),
                    fontSize: 15),
                prefixIcon: Icon(Icons.search_rounded,
                    color: isLight ? const Color(0xff737373) : const Color(0xff8e8e8e),
                    size: 19),
                contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 10),
                border: InputBorder.none,
              ),
            ),
          ),
        ),
        // Sort row — Instagram style
        InkWell(
          onTap: () => _showSortSheet(context, isLight),
          splashColor: Colors.transparent,
          highlightColor: Colors.transparent,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
            child: Row(
              children: [
                Text(
                  AppLocalizations.of(context).sortByLabel,
                  style: TextStyle(
                    color: isLight ? Colors.black : Colors.white,
                    fontSize: 13,
                    fontWeight: FontWeight.w400,
                  ),
                ),
                Text(
                  _sortLabel(_sortMode, AppLocalizations.of(context)),
                  style: TextStyle(
                    color: isLight ? Colors.black : Colors.white,
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const Spacer(),
                Icon(Icons.swap_vert_rounded,
                    size: 18,
                    color: isLight ? Colors.black : Colors.white),
              ],
            ),
          ),
        ),
        Expanded(
          child: loading
              ? const Center(child: CircularProgressIndicator())
              : users.isEmpty
                  ? Center(
                      child: Text(
                        query.isEmpty ? AppLocalizations.of(context).noUsersYet : AppLocalizations.of(context).noResultsShort,
                        style: TextStyle(
                            color: isLight
                                ? const Color(0xff8b95a3)
                                : const Color(0xff8f8f8f)),
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.only(top: 4),
                      itemCount: users.length,
                      itemBuilder: (_, i) => _buildRow(users[i], isLight),
                    ),
        ),
      ],
    );
  }

  Widget _buildRow(UserProfile user, bool isLight) {
    final avatar = avatarProvider(user.username, user.avatarUrl);
    final canToggle = user.username != widget.currentUser.username;
    final isFollowing = user.isFollowing;

    return GestureDetector(
      onTap: () => widget.onOpenProfile(user.username),
      behavior: HitTestBehavior.opaque,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Row(
          children: [
            CircleAvatar(
              radius: 26,
              backgroundColor: isLight
                  ? const Color(0xffe6e9ef)
                  : const Color(0xff2a2a2a),
              // avatarProvider already resolves data URL vs remote URL and
              // caps the decode, so this no longer has to do it by hand.
              foregroundImage: avatar,
              child: Text(initialFor(user.username),
                  style: TextStyle(
                      color: isLight ? Colors.black : Colors.white,
                      fontSize: 15)),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    user.username,
                    style: TextStyle(
                      color: isLight ? Colors.black : Colors.white,
                      fontWeight: FontWeight.w600,
                      fontSize: 14,
                    ),
                  ),
                  if (user.fullName.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      user.fullName,
                      style: TextStyle(
                        color: isLight
                            ? const Color(0xff8b95a3)
                            : const Color(0xff8f8f8f),
                        fontSize: 13,
                      ),
                    ),
                  ],
                  if (user.followsYou && !widget.isOwn) ...[
                    const SizedBox(height: 2),
                    Text(
                      AppLocalizations.of(context).followsYou,
                      style: TextStyle(
                        color: isLight
                            ? const Color(0xff8b95a3)
                            : const Color(0xff8f8f8f),
                        fontSize: 12,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (canToggle && widget.followEnabled) ...[
              const SizedBox(width: 8),
              GestureDetector(
                onTap: () => _toggleFollow(user),
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                  decoration: BoxDecoration(
                    color: isFollowing
                        ? (isLight
                            ? const Color(0xffefefef)
                            : const Color(0xff2a2a2a))
                        : (isLight ? Colors.black : Colors.white),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    isFollowing
                        ? AppLocalizations.of(context).following
                        : (user.followsYou ? AppLocalizations.of(context).followBack : AppLocalizations.of(context).follow),
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: isFollowing
                          ? (isLight ? Colors.black : Colors.white)
                          : (isLight ? Colors.white : Colors.black),
                      fontWeight: FontWeight.w600,
                      fontSize: 13,
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _ProfileTabBarDelegate extends SliverPersistentHeaderDelegate {
  const _ProfileTabBarDelegate(this.tabBar, this.bg);
  final TabBar tabBar;
  final Color bg;

  @override
  Widget build(context, _, _) => ColoredBox(color: bg, child: tabBar);

  @override
  double get minExtent => tabBar.preferredSize.height;

  @override
  double get maxExtent => tabBar.preferredSize.height;

  @override
  bool shouldRebuild(_ProfileTabBarDelegate old) =>
      old.tabBar != tabBar || old.bg != bg;
}

// ─── Avatar crop page ─────────────────────────────────────────────────────────

class _CropAvatarPage extends StatefulWidget {
  const _CropAvatarPage({required this.bytes, required this.onCrop});
  final Uint8List bytes;
  final ValueChanged<Uint8List> onCrop;
  @override
  State<_CropAvatarPage> createState() => _CropAvatarPageState();
}

class _CropAvatarPageState extends State<_CropAvatarPage> {
  final _transformCtrl = TransformationController();
  bool _processing = false;

  /// The picture's own aspect ratio (width / height), once decoded.
  ///
  /// Needed before anything can be drawn: the photo is laid out at the size
  /// that *covers* the crop square — wider than the square for a landscape
  /// shot, taller for a portrait one — and it is that overflow which gives
  /// the drag something to move. Sizing it to the square instead centre-crops
  /// the picture during layout, so there was nothing left outside the frame
  /// and dragging an unzoomed photo did nothing at all.
  double? _aspect;

  @override
  void initState() {
    super.initState();
    _measure();
  }

  Future<void> _measure() async {
    try {
      final image = await decodeImageFromList(widget.bytes);
      if (!mounted) return;
      final aspect = image.width / image.height;
      image.dispose();
      // Framed before the first build that shows the viewer, so the photo is
      // never seen sitting in the corner on its way to the middle.
      final cropSize = _cropSizeOf(context);
      _centre(_childSizeFor(aspect, cropSize), cropSize);
      setState(() => _aspect = aspect);
    } catch (_) {
      // Undecodable here means Image.memory can't draw it either; fall back to
      // a square so the page still comes up rather than spinning forever.
      if (mounted) setState(() => _aspect = 1.0);
    }
  }

  static double _cropSizeOf(BuildContext context) =>
      MediaQuery.sizeOf(context).width * 0.88;

  /// The photo at the size that just covers the square crop frame: the long
  /// side overflows, and that overflow is what there is to drag.
  static Size _childSizeFor(double aspect, double cropSize) => aspect >= 1
      ? Size(cropSize * aspect, cropSize)
      : Size(cropSize, cropSize / aspect);

  /// Centres the photo in the crop square — the framing everyone expects to
  /// start from, and the one BoxFit.cover used to give for free.
  void _centre(Size child, double cropSize) {
    _transformCtrl.value = Matrix4.identity()
      ..translateByDouble(
        -(child.width - cropSize) / 2,
        -(child.height - cropSize) / 2,
        0,
        1,
      );
  }

  @override
  void dispose() {
    _transformCtrl.dispose();
    super.dispose();
  }

  Future<void> _confirm() async {
    if (_processing || !mounted) return;
    setState(() => _processing = true);
    try {
      final m = _transformCtrl.value;
      final scale = m.getMaxScaleOnAxis();
      final t = m.getTranslation();
      final cropSize = _cropSizeOf(context);
      final jpeg = await compute(
        _cropAndEncode,
        _CropParams(
          bytes: widget.bytes,
          cropSize: cropSize,
          scale: scale,
          tx: t.x,
          ty: t.y,
        ),
      );
      if (!mounted) return;
      Navigator.of(context).pop();
      widget.onCrop(jpeg);
    } catch (_) {
      if (mounted) setState(() => _processing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cropSize = _cropSizeOf(context);
    final aspect = _aspect;
    final child = aspect == null
        ? Size.square(cropSize)
        : _childSizeFor(aspect, cropSize);
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          // Square crop area — InteractiveViewer transform is read on confirm
          Center(
            child: ClipRect(
              child: SizedBox.square(
                dimension: cropSize,
                child: aspect == null
                    ? const ColoredBox(color: Colors.black)
                    : InteractiveViewer(
                        // Unconstrained, so the child keeps its own
                        // (oversized) dimensions instead of being squeezed
                        // into the viewport. Panning is still fenced by the
                        // child's edges, so the frame can never show a gap.
                        constrained: false,
                        transformationController: _transformCtrl,
                        minScale: 1.0,
                        maxScale: 8.0,
                        child: Image.memory(
                          widget.bytes,
                          fit: BoxFit.fill,
                          width: child.width,
                          height: child.height,
                          gaplessPlayback: true,
                        ),
                      ),
              ),
            ),
          ),
          // Dark overlay with circular hole
          Positioned.fill(
            child: IgnorePointer(
              child: CustomPaint(
                painter: _CropOverlayPainter(cropSize: cropSize),
              ),
            ),
          ),
          // Buttons
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  IconButton(
                    icon: const Icon(Icons.close, color: Colors.white, size: 28),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                  _processing
                      ? const Padding(
                          padding: EdgeInsets.all(10),
                          child: SizedBox(
                            width: 24,
                            height: 24,
                            child: CircularProgressIndicator(
                                color: Colors.white, strokeWidth: 2),
                          ),
                        )
                      : GestureDetector(
                          onTap: _confirm,
                          child: Container(
                            width: 44,
                            height: 44,
                            decoration: const BoxDecoration(
                              color: Colors.white,
                              shape: BoxShape.circle,
                            ),
                            child: const Icon(Icons.check_rounded,
                                color: Colors.black, size: 24),
                          ),
                        ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _CropOverlayPainter extends CustomPainter {
  const _CropOverlayPainter({required this.cropSize});
  final double cropSize;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final r = cropSize / 2;
    final path = Path()
      ..addRect(Rect.fromLTWH(0, 0, size.width, size.height))
      ..addOval(Rect.fromCircle(center: center, radius: r))
      ..fillType = PathFillType.evenOdd;
    canvas.drawPath(path, Paint()..color = Colors.black.withValues(alpha: 0.65));
    canvas.drawCircle(
      center,
      r,
      Paint()
        ..color = Colors.white.withValues(alpha: 0.4)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );
  }

  @override
  bool shouldRepaint(_CropOverlayPainter old) => old.cropSize != cropSize;
}

// Font-independent downward chevron — safe for Shorebird OTA patches.
class _ChevronPainter extends CustomPainter {
  const _ChevronPainter(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()
      ..moveTo(0, 0)
      ..lineTo(size.width, 0)
      ..lineTo(size.width / 2, size.height)
      ..close();
    canvas.drawPath(path, Paint()..color = color..isAntiAlias = true);
  }

  @override
  bool shouldRepaint(_ChevronPainter old) => old.color != color;
}

