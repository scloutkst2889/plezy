import 'package:drift/native.dart';
import 'package:plezy/media/ids.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/database/app_database.dart';
import 'package:plezy/media/media_backend.dart';

import 'package:plezy/media/media_kind.dart';
import 'package:plezy/media/media_server_client.dart';
import 'package:plezy/models/transcode_quality_preset.dart';
import 'package:plezy/services/multi_server_manager.dart';
import 'package:plezy/services/playback_context.dart';
import 'package:plezy/services/playback_initialization_types.dart';
import 'package:plezy/services/playback_source_resolver.dart';
import '../test_helpers/media_items.dart';

class _PlaybackClient implements MediaServerClient {
  _PlaybackClient({PlaybackInitializationResult? result})
    : result =
          result ??
          PlaybackInitializationResult(availableVersions: const [], videoUrl: 'https://example.com/video.mp4');

  final PlaybackInitializationResult result;

  @override
  ServerId get serverId => ServerId('srv');

  @override
  MediaBackend get backend => MediaBackend.plex;

  @override
  double get watchedThreshold => 0.9;

  @override
  Map<String, String> get streamHeaders => const {'X-Test': 'token'};

  @override
  void close() {}

  @override
  Future<PlaybackInitializationResult> getPlaybackInitialization(PlaybackInitializationOptions options) async => result;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('online playback uses registered client even when status is stale offline', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final manager = MultiServerManager();
    addTearDown(() async {
      manager.dispose();
      await db.close();
    });

    final client = _PlaybackClient();
    manager.debugRegisterClientForTesting(client, online: false);

    final context = await PlaybackSourceResolver(serverManager: manager, database: db).resolve(
      PlaybackInitializationOptions(
        metadata: testMediaItem(id: 'item-1', backend: MediaBackend.plex, kind: MediaKind.movie, serverId: 'srv'),
        selectedMediaIndex: 0,
        qualityPreset: TranscodeQualityPreset.original,
      ),
      offlineLibraryMode: false,
    );

    expect(context.result.videoUrl, 'https://example.com/video.mp4');
    expect(context.reportingClient, same(client));
    expect(context.reportingMode, PlaybackReportingMode.online);
  });

  test('offline launch cannot fall through to a live server when the download is missing', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final manager = MultiServerManager();
    addTearDown(() async {
      manager.dispose();
      await db.close();
    });
    manager.debugRegisterClientForTesting(_PlaybackClient(), online: true);
    await expectLater(
      PlaybackSourceResolver(serverManager: manager, database: db).resolve(
        PlaybackInitializationOptions(
          metadata: testMediaItem(
            id: 'missing-download',
            backend: MediaBackend.plex,
            kind: MediaKind.movie,
            serverId: 'srv',
          ),
          selectedMediaIndex: 0,
          qualityPreset: TranscodeQualityPreset.original,
        ),
        offlineLibraryMode: true,
      ),
      throwsA(
        isA<PlaybackException>().having((error) => error.reason, 'reason', PlaybackFailureReason.noPlayableSource),
      ),
    );
  });

  test('plex direct playback adds playback session header to stream headers', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final manager = MultiServerManager();
    addTearDown(() async {
      manager.dispose();
      await db.close();
    });

    final client = _PlaybackClient();
    manager.debugRegisterClientForTesting(client, online: true);

    final context = await PlaybackSourceResolver(serverManager: manager, database: db).resolve(
      PlaybackInitializationOptions(
        metadata: testMediaItem(id: 'item-1', backend: MediaBackend.plex, kind: MediaKind.movie, serverId: 'srv'),
        selectedMediaIndex: 0,
        qualityPreset: TranscodeQualityPreset.original,
        sessionIdentifier: 'playback-session-id',
      ),
      offlineLibraryMode: false,
    );

    expect(context.sourceKind, PlaybackSourceKind.remoteDirect);
    expect(context.streamHeaders, containsPair('X-Test', 'token'));
    expect(context.streamHeaders, containsPair('X-Plex-Session-Identifier', 'playback-session-id'));
  });

  group('plex track session', () {
    Future<Map<String, String>?> trackStreamHeaders(String videoUrl) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final manager = MultiServerManager();
      addTearDown(() async {
        manager.dispose();
        await db.close();
      });
      manager.debugRegisterClientForTesting(
        _PlaybackClient(
          result: PlaybackInitializationResult(availableVersions: const [], videoUrl: videoUrl),
        ),
        online: true,
      );

      final context = await PlaybackSourceResolver(serverManager: manager, database: db).resolve(
        PlaybackInitializationOptions(
          metadata: testMediaItem(id: 'track-1', backend: MediaBackend.plex, kind: MediaKind.track, serverId: 'srv'),
          selectedMediaIndex: 0,
          qualityPreset: TranscodeQualityPreset.original,
          sessionIdentifier: 'playback-session-id',
        ),
        offlineLibraryMode: false,
      );
      return context.streamHeaders;
    }

    test('a track that names its session in the stream URL gets no session header', () async {
      // Gapless playback sends the playing track's headers with the next
      // track's request; PMS refuses a music transcode start whose header
      // names another active session with HTTP 400.
      final headers = await trackStreamHeaders(
        'https://example.com/music/:/transcode/universal/start.mp3'
        '?session=transcode-id&X-Plex-Session-Identifier=playback-session-id',
      );

      expect(headers, {'X-Test': 'token'});
    });

    test('a track whose stream URL does not name its session keeps the session header', () async {
      final headers = await trackStreamHeaders('https://example.com/library/parts/1/file.flac');

      expect(headers, containsPair('X-Plex-Session-Identifier', 'playback-session-id'));
    });
  });
}
