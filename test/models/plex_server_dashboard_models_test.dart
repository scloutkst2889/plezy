import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:plezy/database/app_database.dart';
import 'package:plezy/media/ids.dart';
import 'package:plezy/models/plex/plex_config.dart';
import 'package:plezy/models/plex/plex_server_dashboard_models.dart';
import 'package:plezy/services/plex_api_cache.dart';
import 'package:plezy/services/plex_client.dart';
import 'package:plezy/utils/active_client_scope.dart';

void main() {
  PlexClient buildAdminTestClient(Future<http.Response> Function(http.Request request) handler) {
    final serverId = ServerId('koyomi-pms-1');
    return PlexClient.forTesting(
      config: PlexConfig(
        baseUrl: 'http://127.0.0.1:32400',
        token: 'test-owner-token',
        clientIdentifier: 'plezy-test-client',
        product: 'Plezy',
        version: '1.37.0',
      ),
      serverId: serverId,
      profileScopeId: buildPlexProfileScopeId(serverId: serverId, profileId: 'owner'),
      serverName: 'Koyomi PMS',
      httpClient: MockClient(handler),
    );
  }

  group('PlexServerDashboardModels', () {
    test('parses PlexServerIdentityInfo from root MediaContainer', () {
      final info = PlexServerIdentityInfo.fromJson({
        'friendlyName': 'Koyomi Anime Vault',
        'machineIdentifier': 'abc123machine',
        'version': '1.43.1.9284',
        'platform': 'Linux',
        'platformVersion': '6.19.0-cachyos',
        'myPlexUsername': 'araragi',
        'myPlexSigninState': 'ok',
        'transcoderActiveVideoSessions': '2',
        'allowMediaDeletion': '1',
        'updatedAt': 1766700000,
      });

      expect(info.friendlyName, 'Koyomi Anime Vault');
      expect(info.machineIdentifier, 'abc123machine');
      expect(info.version, '1.43.1.9284');
      expect(info.platform, 'Linux');
      expect(info.platformVersion, '6.19.0-cachyos');
      expect(info.myPlexUsername, 'araragi');
      expect(info.transcoderActiveVideoSessions, 2);
      expect(info.allowMediaDeletion, isTrue);
      expect(info.updatedAt, 1766700000);
    });

    test('parses PlexActiveSession for HW transcode and Direct Play', () {
      final hwSession = PlexActiveSession.fromJson({
        'sessionKey': '42',
        'ratingKey': '9001',
        'type': 'episode',
        'title': 'Hitagi Crab, Part One',
        'grandparentTitle': 'Bakemonogatari',
        'parentIndex': 1,
        'index': 1,
        'duration': 1440000,
        'viewOffset': 720000,
        'grandparentThumb': '/library/metadata/9000/thumb/1',
        'User': {'title': 'araragi'},
        'Player': {
          'title': 'Sony OLED',
          'product': 'Plezy',
          'platform': 'Linux',
          'state': 'playing',
          'local': 1,
        },
        'Session': {'id': 'sess-uuid-42', 'location': 'lan', 'bandwidth': 24500},
        'Media': [
          {
            'videoResolution': '1080',
            'container': 'mkv',
            'bitrate': 22000,
            'Part': [
              {'decision': 'transcode'},
            ],
          },
        ],
        'TranscodeSession': {
          'videoDecision': 'transcode',
          'audioDecision': 'copy',
          'videoCodec': 'hevc',
          'audioCodec': 'flac',
          'container': 'mp4',
          'speed': 4.8,
          'progress': 55.2,
          'transcodeHwDecoding': 1,
          'transcodeHwEncoding': true,
          'transcodeHwDecodeTitle': 'NVDEC',
          'transcodeHwEncodeTitle': 'NVENC',
        },
      });

      expect(hwSession.sessionId, 'sess-uuid-42');
      expect(hwSession.displayTitle, 'Bakemonogatari · S01E01 · Hitagi Crab, Part One');
      expect(hwSession.isTranscoding, isTrue);
      expect(hwSession.decisionSummaryLabel, 'Transcode (HW)');
      expect(hwSession.progressFraction, closeTo(0.5, 1e-6));
      expect(hwSession.resolution, '1080p');
      expect(hwSession.transcodeSpeed, closeTo(4.8, 1e-6));
      expect(hwSession.transcodeHwDecodeTitle, 'NVDEC');
      expect(hwSession.transcodeHwEncodeTitle, 'NVENC');

      final directSession = PlexActiveSession.fromJson({
        'sessionKey': '43',
        'ratingKey': '9002',
        'type': 'movie',
        'title': 'Kizumonogatari I: Tekketsu',
        'year': 2016,
        'duration': 3840000,
        'viewOffset': 960000,
        'User': {'title': 'shinobu'},
        'Player': {'title': 'Koyomi Desktop', 'state': 'paused', 'local': true},
        'Media': [
          {
            'videoResolution': '4k',
            'videoCodec': 'hevc',
            'audioCodec': 'truehd',
            'container': 'mkv',
            'Part': [
              {'decision': 'directplay'},
            ],
          },
        ],
      });

      expect(directSession.sessionId, '43');
      expect(directSession.displayTitle, 'Kizumonogatari I: Tekketsu (2016)');
      expect(directSession.isTranscoding, isFalse);
      expect(directSession.decisionSummaryLabel, 'Direct Play');
      expect(directSession.resolution, '4K');
    });

    test('parses resource, bandwidth, butler, and /:/prefs models', () {
      final resource = PlexResourceSample.fromJson({
        'at': 1766700100,
        'hostCpuUtilization': 18.4,
        'processCpuUtilization': 6.2,
        'hostMemoryUtilization': 41.5,
        'processMemoryUtilization': 3.1,
      });
      expect(resource.hostCpuUtilization, closeTo(18.4, 1e-6));
      expect(resource.processMemoryUtilization, closeTo(3.1, 1e-6));

      final bw = PlexBandwidthSample.fromJson({
        'at': 1766700100,
        'accountID': 1,
        'deviceID': 7,
        'timespan': 6,
        'lan': 1,
        'bytes': 15000000, // 15 MB over 6s = 20 Mbps
      });
      expect(bw.lan, isTrue);
      expect(bw.megabitsPerSecond, closeTo(20.0, 1e-6));

      final butler = PlexButlerTask.fromJson({
        'name': 'OptimizeDatabase',
        'title': 'Optimize Database',
        'description': 'Defragment SQLite tables.',
        'interval': '7',
        'scheduleRandomized': 1,
        'enabled': true,
      });
      expect(butler.name, 'OptimizeDatabase');
      expect(butler.intervalDays, 7);
      expect(butler.scheduleRandomized, isTrue);

      final enumPref = PlexServerPref.fromJson({
        'id': 'TranscoderQuality',
        'label': 'Transcoder quality',
        'summary': 'Quality profile for video transcodes',
        'type': 'int',
        'default': 0,
        'value': 2,
        'group': 'transcoder',
        'advanced': true,
        'hidden': false,
        'enumValues': '0:Automatic|1:Prefer higher speed|2:Prefer higher quality',
      });
      expect(enumPref.isModified, isTrue);
      expect(enumPref.advanced, isTrue);
      expect(enumPref.enumOptions.length, 3);
      expect(enumPref.enumOptions[2].value, '2');
      expect(enumPref.enumOptions[2].label, 'Prefer higher quality');

      final boolPref = PlexServerPref.fromJson({
        'id': 'HardwareAcceleratedCodecs',
        'label': 'Use hardware acceleration',
        'type': 'bool',
        'default': '1',
        'value': true,
        'group': 'transcoder',
      });
      expect(boolPref.isBool, isTrue);
      expect(boolPref.boolValue, isTrue);
      expect(boolPref.isModified, isFalse);
    });
  });

  group('PlexClient server_admin endpoints', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
      PlexApiCache.initialize(db);
    });

    tearDown(() async {
      await db.close();
    });

    test('hits expected PMS admin paths, verbs, and query parameters', () async {
      final seen = <({String method, String path, Map<String, String> query})>[];
      final client = buildAdminTestClient((request) async {
        seen.add((method: request.method, path: request.url.path, query: request.url.queryParameters));
        switch ((request.method, request.url.path)) {
          case ('GET', '/'):
            return http.Response(
              jsonEncode({
                'MediaContainer': {
                  'friendlyName': 'Koyomi PMS',
                  'machineIdentifier': 'mach-99',
                  'version': '1.43.1',
                },
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          case ('GET', '/status/sessions'):
            return http.Response(
              jsonEncode({
                'MediaContainer': {
                  'Metadata': [
                    {
                      'sessionKey': '1',
                      'ratingKey': '55',
                      'type': 'movie',
                      'title': 'Your Name.',
                      'Session': {'id': 'stream-abc'},
                    },
                  ],
                },
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          case ('GET', '/butler'):
            return http.Response(
              jsonEncode({
                'ButlerTasks': {
                  'ButlerTask': [
                    {'name': 'BackupDatabase', 'title': 'Backup Database', 'interval': 3},
                  ],
                },
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          case ('GET', '/:/prefs'):
            return http.Response(
              jsonEncode({
                'MediaContainer': {
                  'Setting': [
                    {
                      'id': 'FriendlyName',
                      'label': 'Friendly name',
                      'type': 'text',
                      'default': '',
                      'value': 'Koyomi PMS',
                      'group': 'general',
                      'hidden': false,
                    },
                    {
                      'id': 'SecretTokenPref',
                      'type': 'text',
                      'default': '',
                      'value': 'hidden',
                      'hidden': true,
                    },
                  ],
                },
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          default:
            return http.Response('{}', 200, headers: {'content-type': 'application/json'});
        }
      });

      final identity = await client.fetchServerIdentityInfo();
      expect(identity.friendlyName, 'Koyomi PMS');
      expect(
        client.buildPlexWebAdminUrl(identity.machineIdentifier),
        'http://127.0.0.1:32400/web/index.html#!/settings/server/mach-99',
      );

      final sessions = await client.fetchActiveSessions();
      expect(sessions.single.sessionId, 'stream-abc');

      await client.terminateSession(sessionId: 'stream-abc', reason: 'Rebooting server');
      final tasks = await client.fetchButlerTasks();
      expect(tasks.single.name, 'BackupDatabase');

      await client.startButlerTask('BackupDatabase');
      await client.optimizeServerDatabase();
      await client.cleanServerBundles();
      await client.analyzeLibrarySection('2');

      final prefs = await client.fetchAllServerPreferences();
      expect(prefs.map((p) => p.id), ['FriendlyName']);

      await client.updateServerPreferences({'FriendlyName': 'Koyomi Zen5 PMS'});

      expect(
        seen.any(
          (r) =>
              r.method == 'GET' &&
              r.path == '/status/sessions/terminate' &&
              r.query['sessionId'] == 'stream-abc' &&
              r.query['reason'] == 'Rebooting server',
        ),
        isTrue,
      );
      expect(seen.any((r) => r.method == 'POST' && r.path == '/butler/BackupDatabase'), isTrue);
      expect(seen.any((r) => r.method == 'PUT' && r.path == '/library/optimize' && r.query['async'] == '1'), isTrue);
      expect(
        seen.any((r) => r.method == 'PUT' && r.path == '/library/clean/bundles' && r.query['async'] == '1'),
        isTrue,
      );
      expect(seen.any((r) => r.method == 'PUT' && r.path == '/library/sections/2/analyze'), isTrue);
      expect(
        seen.any((r) => r.method == 'PUT' && r.path == '/:/prefs' && r.query['FriendlyName'] == 'Koyomi Zen5 PMS'),
        isTrue,
      );
    });

    test('parseEnumValues handles leading-colon empty keys (:Any) and deduplicates option values', () {
      final opts = PlexServerPref.parseEnumValues(':Any|eth0:Ethernet 0|eth0:Duplicate|wlan0:');
      expect(opts.map((o) => (o.value, o.label)).toList(), [
        ('', 'Any'),
        ('eth0', 'Ethernet 0'),
        ('wlan0', 'wlan0'),
      ]);
    });

    test('PlexServerPref numeric isModified equivalence and sensitive masking detection', () {
      final sameDouble = PlexServerPref.fromJson({
        'id': 'TranscoderToneMappingPeak',
        'type': 'double',
        'default': '0',
        'value': '0.0',
      });
      expect(sameDouble.isModified, isFalse);

      final changedDouble = sameDouble.copyWith(value: '1.5');
      expect(changedDouble.isModified, isTrue);

      final sensitive = PlexServerPref.fromJson({
        'id': 'CustomCertificateKey',
        'type': 'text',
        'default': '',
        'value': 'super-secret',
      });
      expect(sensitive.isSensitive, isTrue);
    });

    test('PlexResourceSample and PlexBandwidthSample clamp NaN/Infinity and negative counter wraparound', () {
      final res = PlexResourceSample.fromJson({
        'at': 100,
        'hostCpuUtilization': 'NaN',
        'processCpuUtilization': 'Infinity',
        'hostMemoryUtilization': -12.0,
        'processMemoryUtilization': 140.0,
      });
      expect(res.hostCpuUtilization, 0.0);
      expect(res.processCpuUtilization, 0.0);
      expect(res.hostMemoryUtilization, 0.0);
      expect(res.processMemoryUtilization, 100.0);

      final bw = PlexBandwidthSample.fromJson({
        'at': 100,
        'timespan': 0,
        'lan': true,
        'bytes': -50000,
      });
      expect(bw.timespanSeconds, 6);
      expect(bw.bytes, 0);
      expect(bw.megabitsPerSecond, 0.0);
    });

    test('PlexActiveSession distinguishes missing Session.id from terminatable stream id', () {
      final localNoSession = PlexActiveSession.fromJson({
        'sessionKey': '77',
        'ratingKey': '500',
        'type': 'track',
        'title': 'Renai Circulation',
        'grandparentTitle': 'Kana Hanazawa',
      });
      expect(localNoSession.sessionId, '77');
      expect(localNoSession.hasTerminatableSessionId, isFalse);
      expect(localNoSession.displayTitle, 'Kana Hanazawa — Renai Circulation');
    });
  });
}
