import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/media/ids.dart';
import 'package:plezy/media/media_backend.dart';

import 'package:plezy/media/media_item.dart';
import 'package:plezy/media/media_kind.dart';
import 'package:plezy/media/media_server_client.dart';
import 'package:plezy/media/media_version.dart';
import 'package:plezy/models/transcode_quality_preset.dart';
import 'package:plezy/mpv/player/player_native.dart';
import 'package:plezy/providers/multi_server_provider.dart';
import 'package:plezy/services/offline_watch_sync_service.dart';
import 'package:plezy/services/playback_initialization_types.dart';
import 'package:plezy/services/settings_service.dart';
import 'package:plezy/utils/video_player_navigation.dart';
import 'package:openwatchparty/openwatchparty.dart' as owp;
import 'package:plezy/watch_together/models/watch_copy.dart';
import 'package:plezy/watch_together/providers/watch_together_provider.dart';
import 'package:provider/provider.dart';

import '../test_helpers/prefs.dart';
import '../test_helpers/media_items.dart';
import '../test_helpers/mock_player_channels.dart';
import '../test_helpers/multi_server_fixtures.dart';
import '../test_helpers/pump.dart';

void main() {
  testWidgets('replacement releases the native owner and Back never exposes an abandoned player', (tester) async {
    final navigator = GlobalKey<NavigatorState>();
    final pages = <_PlaybackPageState>[];
    int? nativeOwner;
    await withMockPlayerChannels(
      methodChannelName: 'com.plezy/mpv_player',
      eventChannelName: 'com.plezy/mpv_player/events',
      methodHandler: (call) async {
        if (call.method == 'initialize') {
          if (nativeOwner != null) throw PlatformException(code: 'owner_still_active');
          nativeOwner = (call.arguments as Map)['instanceId'] as int;
          return true;
        }
        if (call.method == 'dispose') {
          if (nativeOwner == (call.arguments as Map)['instanceId']) nativeOwner = null;
        }
        return null;
      },
      testBody: () async {
        Future<bool?> launch(String name) => VideoPlayerRoute(
          builder: (_) => _PlaybackPage(name: name, onCreate: pages.add),
        ).push(navigator.currentState!);

        try {
          await tester.pumpWidget(
            MaterialApp(
              navigatorKey: navigator,
              home: const Scaffold(body: Text('Browse')),
            ),
          );
          final first = launch('First');
          await pumpUntil(tester, () => find.text('First ready').evaluate().isNotEmpty);

          unawaited(launch('Second'));
          await pumpUntil(tester, () => find.text('Second ready').evaluate().isNotEmpty);
          expect(await first, isTrue, reason: 'the original caller must refresh its watch state after replacement');
          expect(find.byType(_PlaybackPage, skipOffstage: false), findsOneWidget);

          // A settings/detail route above the player is not ours to remove.
          unawaited(
            navigator.currentState!.push(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('Cover')))),
          );
          await tester.pumpAndSettle();
          unawaited(launch('Third'));
          await pumpUntil(tester, () => find.text('Third ready').evaluate().isNotEmpty);
          expect(find.byType(_PlaybackPage, skipOffstage: false), findsOneWidget);

          // Neither incoming page has reached initState at the second commit.
          unawaited(launch('Superseded'));
          unawaited(launch('Latest'));
          await pumpUntil(tester, () => find.text('Latest ready').evaluate().isNotEmpty);
          expect(find.byType(_PlaybackPage, skipOffstage: false), findsOneWidget);

          await tester.binding.handlePopRoute();
          await tester.pumpAndSettle();
          expect(find.text('Cover'), findsOneWidget);
          expect(find.byType(_PlaybackPage, skipOffstage: false), findsNothing);
          await tester.binding.handlePopRoute();
          await tester.pumpAndSettle();
          expect(find.text('Browse'), findsOneWidget);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await pumpUntil(tester, () => pages.every((page) => page.retired));
        }
        expect(nativeOwner, isNull);
      },
    );
  });

  group('video player launch identity', () {
    final plexA = testMediaItem(
      id: '123',
      backend: MediaBackend.plex,
      kind: MediaKind.episode,
      title: 'Plex A',
      serverId: 'plex-a',
    );
    final plexB = testMediaItem(
      id: '123',
      backend: MediaBackend.plex,
      kind: MediaKind.episode,
      title: 'Plex B',
      serverId: 'plex-b',
    );
    final plexC = testMediaItem(
      id: '456',
      backend: MediaBackend.plex,
      kind: MediaKind.episode,
      title: 'Plex C',
      serverId: 'plex-a',
    );

    VideoPlayerLaunchIdentity identity(
      MediaItem item, {
      int mediaIndex = 0,
      String? sourceId,
      TranscodeQualityPreset? quality,
      bool isOffline = false,
      VideoPlayerRouteKind routeKind = VideoPlayerRouteKind.vod,
    }) {
      return VideoPlayerLaunchIdentity(
        metadata: item,
        mediaIndex: mediaIndex,
        selectedMediaSourceId: sourceId,
        selectedQualityPreset: quality,
        isOffline: isOffline,
        routeKind: routeKind,
      );
    }

    test('active guard blocks only the complete server-qualified route target', () {
      final guard = VideoPlayerActiveRouteGuard();
      final owner = Object();
      final target = identity(plexA);
      guard.activate(owner, target);

      expect(guard.activeGlobalKey, 'plex-a:123');
      expect(guard.blocks(target), isTrue);
      expect(guard.blocks(identity(plexB)), isFalse);
      expect(guard.blocks(identity(plexC)), isFalse);
      expect(guard.blocks(identity(plexA, mediaIndex: 1)), isFalse);
      expect(guard.blocks(identity(plexA, sourceId: 'source-b')), isFalse);
      expect(guard.blocks(identity(plexA, quality: TranscodeQualityPreset.p720_4mbps)), isFalse);
      expect(guard.blocks(identity(plexA, isOffline: true)), isFalse);
      expect(guard.blocks(identity(plexA, routeKind: VideoPlayerRouteKind.liveTv)), isFalse);
    });

    test('blank and null source IDs identify the same route target', () {
      expect(identity(plexA, sourceId: ''), identity(plexA));
      expect(identity(plexA, sourceId: '   '), identity(plexA));
    });

    test('owner checks preserve a replacement and support exact rollback', () {
      final guard = VideoPlayerActiveRouteGuard();
      final ownerA = Object();
      final ownerB = Object();
      final initial = identity(plexA, sourceId: 'source-a');
      final replacement = identity(plexB, quality: TranscodeQualityPreset.p1080_8mbps);
      guard.activate(ownerA, initial);
      guard.activate(ownerB, replacement);

      expect(guard.clear(ownerA), isFalse);
      expect(guard.update(ownerA, identity(plexC)), isFalse);
      expect(guard.blocks(replacement), isTrue);

      final beforeReload = guard.identityFor(ownerB);
      final reloadTarget = identity(plexB, sourceId: 'source-b', quality: TranscodeQualityPreset.p720_4mbps);
      expect(guard.update(ownerB, reloadTarget), isTrue);
      expect(guard.blocks(reloadTarget), isTrue);
      expect(guard.update(ownerB, beforeReload!), isTrue);
      expect(guard.blocks(replacement), isTrue);

      expect(guard.clear(ownerB), isTrue);
      expect(guard.activeGlobalKey, isNull);
    });
  });

  group('media version preference persistence', () {
    const versions = [
      MediaVersion(id: '101', videoResolution: '1080', videoCodec: 'h264', container: 'mkv'),
      MediaVersion(id: '102', videoResolution: '4k', videoCodec: 'hevc', container: 'mkv'),
    ];

    final episode = testMediaItem(
      id: 'ep-1',
      backend: MediaBackend.plex,
      kind: MediaKind.episode,
      title: 'Episode 1',
      serverId: 'srv-1',
      grandparentId: 'show-1',
      mediaVersions: versions,
    );

    setUp(() {
      resetSharedPreferencesForTest();
      SettingsService.resetForTesting();
    });

    test('save writes under the server-scoped series key', () async {
      await saveMediaVersionPreferenceFor(episode, index: 1, versions: versions);

      final settings = await SettingsService.getInstance();
      final prefs = settings.read(SettingsService.mediaVersionPreferences);
      expect(prefs.keys, ['srv-1:show-1']);
      expect(prefs['srv-1:show-1']!.versionId, '102');
      expect(prefs['srv-1:show-1']!.signature, '4k:hevc:mkv');
      expect(prefs['srv-1:show-1']!.index, 1);
    });

    test('reads legacy unscoped-key int entries and migrates them on write', () async {
      resetSharedPreferencesForTest(
        initialAsync: {
          'media_version_preferences': jsonEncode({'show-1': 1}),
        },
      );
      SettingsService.resetForTesting();

      final saved = await savedMediaVersionPreferenceFor(episode);
      expect(saved, isNotNull);
      expect(saved!.index, 1);
      expect(saved.versionId, isNull);

      await saveMediaVersionPreferenceFor(episode, index: 0, versions: versions);
      final settings = await SettingsService.getInstance();
      final prefs = settings.read(SettingsService.mediaVersionPreferences);
      expect(prefs.keys, ['srv-1:show-1']);
      expect(prefs['srv-1:show-1']!.versionId, '101');
    });

    test('resolveSavedMediaVersionFor verifies against populated mediaVersions', () async {
      // Stored index points at 0, but the id pins version 102 → index 1.
      resetSharedPreferencesForTest(
        initialAsync: {
          'media_version_preferences': jsonEncode({
            'srv-1:show-1': {'id': '102', 'sig': '4k:hevc:mkv', 'idx': 0},
          }),
        },
      );
      SettingsService.resetForTesting();

      final resolved = await resolveSavedMediaVersionFor(episode);
      expect(resolved, isNotNull);
      expect(resolved!.index, 1);
      expect(resolved.sourceId, '102');
      expect(resolved.signature, '4k:hevc:mkv');
    });

    test('resolveSavedMediaVersionFor passes stored index/signature through without versions', () async {
      resetSharedPreferencesForTest(
        initialAsync: {
          'media_version_preferences': jsonEncode({
            'srv-1:show-1': {'id': '102', 'sig': '4k:hevc:mkv', 'idx': 1},
          }),
        },
      );
      SettingsService.resetForTesting();

      final bare = testMediaItem(
        id: 'ep-2',
        backend: MediaBackend.plex,
        kind: MediaKind.episode,
        title: 'Episode 2',
        serverId: 'srv-1',
        grandparentId: 'show-1',
      );
      final resolved = await resolveSavedMediaVersionFor(bare);
      expect(resolved, isNotNull);
      expect(resolved!.index, 1);
      // An id from another item must not be forwarded as an explicit pick.
      expect(resolved.sourceId, isNull);
      expect(resolved.signature, '4k:hevc:mkv');
    });

    test('resolveSavedMediaVersionFor returns null when nothing is stored', () async {
      expect(await resolveSavedMediaVersionFor(episode), isNull);
    });
  });

  group('the Watch Together room version (#2536)', () {
    const versions = [
      MediaVersion(id: 'v0', videoResolution: '4k', videoCodec: 'hevc', container: 'mkv'),
      MediaVersion(id: 'v1', videoResolution: '1080', videoCodec: 'h264', container: 'mkv'),
    ];
    final movie = testMediaItem(
      id: 'movie-1',
      backend: MediaBackend.plex,
      kind: MediaKind.movie,
      serverId: 'srv',
      mediaVersions: versions,
    );
    WatchCopy copyOf(String versionId) =>
        WatchCopy(serverId: 'srv', itemId: 'movie-1', versionId: versionId, item: movie);

    test('opens the version the room chose', () {
      expect(watchTogetherVersionOf(movie, copyOf('v1')), (index: 1, sourceId: 'v1'));
    });

    test("yields to the viewer's own version when the copy names none or the item no longer lists it", () {
      expect(watchTogetherVersionOf(movie, copyOf('')), isNull);
      expect(watchTogetherVersionOf(movie, copyOf('replaced')), isNull);
    });

    test('passes the source through when the item lists no versions', () {
      final bare = testMediaItem(id: 'movie-1', backend: MediaBackend.plex, kind: MediaKind.movie, serverId: 'srv');
      expect(watchTogetherVersionOf(bare, copyOf('v1')), (index: 0, sourceId: 'v1'));
    });

    group('launching the room item', () {
      const urlLauncherChannel = MethodChannel('plugins.flutter.io/url_launcher');
      late List<String> externalLaunches;
      late _ExternalUrlClient client;

      setUp(() async {
        resetSharedPreferencesForTest();
        SettingsService.resetForTesting();
        await (await SettingsService.getInstance()).write(SettingsService.useExternalPlayer, true);
        externalLaunches = [];
        client = _ExternalUrlClient();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(urlLauncherChannel, (
          call,
        ) async {
          if (call.method != 'launch') return null;
          externalLaunches.add((call.arguments as Map)['url'] as String);
          return true;
        });
      });

      tearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
          urlLauncherChannel,
          null,
        );
        SettingsService.resetForTesting();
      });

      testWidgets('a launch for a file the room no longer plays opens nothing', (tester) async {
        final watchTogether = _RoomCopyProvider(copyOf('v0'));
        final servers = testMultiServer(clients: [client]);
        final offlineWatch = _OfflineWatchSync();
        addTearDown(() {
          watchTogether.dispose();
          offlineWatch.dispose();
        });
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<MultiServerProvider>.value(value: servers.provider),
              ChangeNotifierProvider<OfflineWatchSyncService>.value(value: offlineWatch),
              ChangeNotifierProvider<WatchTogetherProvider>.value(value: watchTogether),
            ],
            child: const MaterialApp(home: Scaffold(body: Text('Detail'))),
          ),
        );

        final opened = await navigateToVideoPlayer(
          tester.element(find.text('Detail')),
          metadata: movie,
          watchTogetherCopy: copyOf('v1'),
          resolveWatchState: false,
        );
        await tester.pump();

        expect(opened, isNull);
        expect(externalLaunches, isEmpty);
        expect(client.resolvedMediaIndexes, isEmpty, reason: 'a stale room launch must not reach the server');
      });
    });
  });
}

/// A route-owned real Dart player: native calls are mocked, but ownership
/// acquisition, event-channel handoff and asynchronous disposal are not.
class _PlaybackPage extends StatefulWidget {
  const _PlaybackPage({required this.name, required this.onCreate});

  final String name;
  final ValueChanged<_PlaybackPageState> onCreate;

  @override
  State<_PlaybackPage> createState() => _PlaybackPageState();
}

class _PlaybackPageState extends State<_PlaybackPage> {
  late final PlayerNative player;
  String status = 'loading';
  bool retired = false;

  @override
  void initState() {
    super.initState();
    player = PlayerNative();
    widget.onCreate(this);
    unawaited(() async {
      try {
        await player.setProperty('pause', 'no');
        if (mounted) setState(() => status = 'ready');
      } catch (_) {
        if (mounted) setState(() => status = 'failed');
      }
    }());
  }

  @override
  void dispose() {
    unawaited(player.dispose().whenComplete(() => retired = true));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(body: Text('${widget.name} $status'));
}

class _ExternalUrlClient implements MediaServerClient {
  final resolvedMediaIndexes = <int>[];

  @override
  ServerId get serverId => ServerId('srv');

  @override
  MediaBackend get backend => MediaBackend.plex;

  @override
  Future<ExternalPlaybackTarget?> resolveExternalPlayback(
    MediaItem item, {
    int mediaIndex = 0,
    String? mediaSourceId,
    Duration? position,
  }) async {
    resolvedMediaIndexes.add(mediaIndex);
    return ExternalPlaybackTarget(url: 'https://server/stream/$mediaIndex');
  }

  @override
  void close() {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A Watch Together room whose file to open is [copy].
class _RoomCopyProvider extends WatchTogetherProvider {
  _RoomCopyProvider(this.copy);

  final WatchCopy copy;

  @override
  owp.Candidate<WatchCopy>? get roomCopy => owp.Candidate(id: 'match', ref: copy, durationMs: 7200000);
}

class _OfflineWatchSync extends ChangeNotifier implements OfflineWatchSyncService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
