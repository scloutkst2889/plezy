import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plezy/database/app_database.dart';
import 'package:plezy/database/tvos_database_recovery_store.dart';
import 'package:plezy/media/ids.dart';
import 'package:plezy/services/base_shared_preferences_service.dart';
import 'package:plezy/services/credential_vault.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

import '../test_helpers/prefs.dart';

void main() {
  final suite = _AppDatabaseTestSuite();
  suite.registerTests();
}

class _AppDatabaseTestSuite {
  late AppDatabase db;

  void registerTests() {
    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    _registerSchemaTests();
    _registerApiCacheTests();
    _registerOfflineWatchProgressTests();
  }

  void _registerSchemaTests() {
    group('schema', () {
      test('all tables are accessible and start empty', () async {
        expect(await db.select(db.apiCache).get(), isEmpty);
        expect(await db.select(db.offlineWatchProgress).get(), isEmpty);
        expect(await db.select(db.connections).get(), isEmpty);
        expect(await db.select(db.profiles).get(), isEmpty);
        expect(await db.select(db.profileConnections).get(), isEmpty);
        expect(await db.select(db.musicSessions).get(), isEmpty);
      });

      test('ProfileConnections has no profile_id FK (virtual plex_home profiles)', () async {
        // v20 dropped the profile_id FK so virtual Plex Home profiles can
        // persist join rows without a parent `profiles` row. Profile deletion
        // instead cleans up join rows explicitly (via the teardown flow's
        // ProfileConnectionCleanup.removeAllProfileConnections) before deleting
        // the profile, so the cascade isn't needed.
        final now = DateTime.now().millisecondsSinceEpoch;
        await db
            .into(db.connections)
            .insert(
              ConnectionsCompanion.insert(id: 'c1', kind: 'plex', displayName: 'C1', configJson: '{}', createdAt: now),
            );
        // No `profiles` row inserted — this would have failed pre-v20.
        await db
            .into(db.profileConnections)
            .insert(
              ProfileConnectionsCompanion.insert(
                profileId: 'plex-home-c1-uuid',
                connectionId: 'c1',
                userIdentifier: 'uuid',
              ),
            );
        expect(await db.select(db.profileConnections).get(), hasLength(1));
      });

      test('ProfileConnections FK cascades when a Connection is deleted', () async {
        final now = DateTime.now().millisecondsSinceEpoch;
        await db
            .into(db.connections)
            .insert(
              ConnectionsCompanion.insert(id: 'c2', kind: 'plex', displayName: 'C2', configJson: '{}', createdAt: now),
            );
        await db
            .into(db.profiles)
            .insert(
              ProfilesCompanion.insert(id: 'p2', kind: 'local', displayName: 'P2', configJson: '{}', createdAt: now),
            );
        await db
            .into(db.profileConnections)
            .insert(ProfileConnectionsCompanion.insert(profileId: 'p2', connectionId: 'c2', userIdentifier: 'u2'));

        await (db.delete(db.connections)..where((t) => t.id.equals('c2'))).go();
        expect(await db.select(db.profileConnections).get(), isEmpty);
      });

      test('hot-query indices exist in sqlite_master', () async {
        // sqlite_master rows let us assert the indices physically exist
        // without depending on Drift's `Migrator` having run them.
        final rows = await db.customSelect("SELECT name FROM sqlite_master WHERE type = 'index'").get();
        final names = rows.map((r) => r.read<String>('name')).toSet();
        expect(
          names,
          containsAll(['idx_profiles_kind', 'idx_profile_connections_profile_id', 'idx_offline_watch_progress_server']),
        );
      });

      test('desktop open removes orphaned sidecars when the main database is absent', () async {
        await db.close();
        resetSharedPreferencesForTest();
        final tempDir = await Directory.systemTemp.createTemp('plezy_db_orphaned_sidecars_test_');
        final file = File('${tempDir.path}/plezy_downloads.db');
        final wal = File('${file.path}-wal');
        final shm = File('${file.path}-shm');
        AppDatabase? opened;

        try {
          await wal.writeAsBytes([1, 2, 3]);
          await shm.writeAsBytes([4, 5, 6]);
          final prefs = await BaseSharedPreferencesService.sharedCache();

          final bootstrap = await AppDatabase.open(
            isTvos: false,
            databaseFile: file,
            preferences: prefs,
            executorFactory: (_) => NativeDatabase.memory(),
          );
          opened = bootstrap.database;

          expect(await wal.exists(), isFalse);
          expect(await shm.exists(), isFalse);
        } finally {
          await opened?.close();
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
          db = AppDatabase.forTesting(NativeDatabase.memory());
        }
      });

      test('desktop open preserves sidecars when the main database exists', () async {
        await db.close();
        resetSharedPreferencesForTest();
        final tempDir = await Directory.systemTemp.createTemp('plezy_db_live_sidecars_test_');
        final file = File('${tempDir.path}/plezy_downloads.db');
        final wal = File('${file.path}-wal');
        final shm = File('${file.path}-shm');
        AppDatabase? opened;

        try {
          await file.writeAsBytes([0x50, 0x4c, 0x45, 0x5a, 0x59]);
          await wal.writeAsBytes([1, 2, 3]);
          await shm.writeAsBytes([4, 5, 6]);
          final prefs = await BaseSharedPreferencesService.sharedCache();

          final bootstrap = await AppDatabase.open(
            isTvos: false,
            databaseFile: file,
            preferences: prefs,
            executorFactory: (_) => NativeDatabase.memory(),
          );
          opened = bootstrap.database;

          expect(await wal.readAsBytes(), [1, 2, 3]);
          expect(await shm.readAsBytes(), [4, 5, 6]);
        } finally {
          await opened?.close();
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
          db = AppDatabase.forTesting(NativeDatabase.memory());
        }
      });

      test('retried v14 migration tolerates an existing connections table', () async {
        await db.close();
        final tempDir = await Directory.systemTemp.createTemp('plezy_db_existing_connections_test_');
        final file = File('${tempDir.path}/plezy_downloads.db');
        AppDatabase? seeded;
        AppDatabase? reopened;

        try {
          seeded = AppDatabase.forTesting(NativeDatabase(file));
          await seeded.select(seeded.apiCache).get();
          final connectionTableSql =
              (await seeded
                      .customSelect("SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'connections'")
                      .getSingle())
                  .read<String>('sql');
          await _createSchemaV13Fixture(seeded);
          await seeded.customStatement(connectionTableSql);
          await seeded.close();
          seeded = null;

          reopened = AppDatabase.forTesting(NativeDatabase(file));
          expect(await reopened.select(reopened.connections).get(), isEmpty);
        } finally {
          await reopened?.close();
          await seeded?.close();
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
          db = AppDatabase.forTesting(NativeDatabase.memory());
        }
      });

      test('retried v14 migration tolerates existing indices', () async {
        await db.close();
        final tempDir = await Directory.systemTemp.createTemp('plezy_db_migration_test_');
        final file = File('${tempDir.path}/plezy_downloads.db');
        AppDatabase? seeded;
        AppDatabase? reopened;

        try {
          seeded = AppDatabase.forTesting(NativeDatabase(file));
          await seeded.select(seeded.connections).get();
          await seeded.customStatement('PRAGMA user_version = 13');
          await seeded.close();
          seeded = null;

          reopened = AppDatabase.forTesting(NativeDatabase(file));
          expect(await reopened.select(reopened.connections).get(), isEmpty);
          final rows = await reopened
              .customSelect("SELECT name FROM sqlite_master WHERE type = 'index' AND name = 'idx_connections_kind'")
              .get();
          expect(rows, hasLength(1));
        } finally {
          await reopened?.close();
          await seeded?.close();
          await tempDir.delete(recursive: true);
          db = AppDatabase.forTesting(NativeDatabase.memory());
        }
      });
      test('tvOS protects legacy connection and profile tokens before the first recovery snapshot', () async {
        await db.close();
        resetSharedPreferencesForTest();
        CredentialVault.resetKeyForTesting();
        final tempDir = await Directory.systemTemp.createTemp('plezy_db_credential_recovery_test_');
        final file = File('${tempDir.path}/plezy_downloads.db');
        final prefs = await BaseSharedPreferencesService.sharedCache();
        AppDatabase? seeded;
        AppDatabase? opened;
        const accountToken = 'legacy-account-token-canary';
        const serverToken = 'legacy-server-token-canary';
        const profileToken = 'legacy-profile-token-canary';

        Future<void> expectProtectedConfig(String configJson) async {
          final config = jsonDecode(configJson) as Map<String, dynamic>;
          final protectedAccountToken = config['accountToken'] as String;
          final protectedServerToken =
              ((config['servers'] as List).single as Map<String, dynamic>)['accessToken'] as String;
          expect(CredentialVault.isProtected(protectedAccountToken), isTrue);
          expect(CredentialVault.isProtected(protectedServerToken), isTrue);
          expect(await CredentialVault.reveal(protectedAccountToken), accountToken);
          expect(await CredentialVault.reveal(protectedServerToken), serverToken);
        }

        try {
          seeded = AppDatabase.forTesting(NativeDatabase(file));
          await seeded.select(seeded.connections).get();
          await seeded
              .into(seeded.connections)
              .insert(
                ConnectionsCompanion.insert(
                  id: 'plex-account',
                  kind: 'plex',
                  displayName: 'Legacy Plex',
                  configJson: jsonEncode({
                    'accountToken': accountToken,
                    'servers': [
                      {'machineIdentifier': 'plex-server', 'accessToken': serverToken},
                    ],
                  }),
                  createdAt: 1000,
                ),
              );
          await seeded
              .into(seeded.profiles)
              .insert(
                ProfilesCompanion.insert(
                  id: 'profile-a',
                  kind: 'local',
                  displayName: 'Profile A',
                  configJson: '{}',
                  createdAt: 1000,
                ),
              );
          await seeded
              .into(seeded.profileConnections)
              .insert(
                ProfileConnectionsCompanion.insert(
                  profileId: 'profile-a',
                  connectionId: 'plex-account',
                  userToken: const Value(profileToken),
                  userIdentifier: 'plex-user',
                ),
              );
          await seeded.close();
          seeded = null;

          final bootstrap = await AppDatabase.open(isTvos: true, databaseFile: file, preferences: prefs);
          opened = bootstrap.database;
          expect(bootstrap.recoveryOutcome, TvosDatabaseRecoveryOutcome.adoptedExistingDatabase);

          final connectionRow = await opened.select(opened.connections).getSingle();
          final profileConnectionRow = await opened.select(opened.profileConnections).getSingle();
          await expectProtectedConfig(connectionRow.configJson);
          expect(CredentialVault.isProtected(profileConnectionRow.userToken), isTrue);
          expect(await CredentialVault.reveal(profileConnectionRow.userToken), profileToken);

          final identityRaw = prefs.getString(TvosDatabaseRecoveryStore.identityKey);
          expect(identityRaw, isNotNull);
          expect(identityRaw, isNot(contains(accountToken)));
          expect(identityRaw, isNot(contains(serverToken)));
          expect(identityRaw, isNot(contains(profileToken)));
          final envelope = jsonDecode(identityRaw!) as Map<String, dynamic>;
          final recoveryRows = envelope['rows'] as Map<String, dynamic>;
          final snapshotConnection = (recoveryRows['connections'] as List).single as Map<String, dynamic>;
          final snapshotJoin = (recoveryRows['profileConnections'] as List).single as Map<String, dynamic>;
          await expectProtectedConfig(snapshotConnection['configJson'] as String);
          final snapshotProfileToken = snapshotJoin['userToken'] as String;
          expect(CredentialVault.isProtected(snapshotProfileToken), isTrue);
          expect(await CredentialVault.reveal(snapshotProfileToken), profileToken);
        } finally {
          await opened?.close();
          await seeded?.close();
          CredentialVault.resetKeyForTesting();
          await tempDir.delete(recursive: true);
          db = AppDatabase.forTesting(NativeDatabase.memory());
        }
      });
      test('v21 migration drops connections.is_default without touching api_cache.cached_at', () async {
        await db.close();
        final tempDir = await Directory.systemTemp.createTemp('plezy_db_v21_migration_test_');
        final file = File('${tempDir.path}/plezy_downloads.db');
        AppDatabase? seeded;
        AppDatabase? reopened;

        try {
          seeded = AppDatabase.forTesting(NativeDatabase(file));
          await seeded.select(seeded.connections).get();
          await seeded
              .into(seeded.connections)
              .insert(
                ConnectionsCompanion.insert(
                  id: 'c1',
                  kind: 'plex',
                  displayName: 'C1',
                  configJson: '{}',
                  createdAt: 1000,
                ),
              );
          await seeded.customStatement(
            'INSERT INTO api_cache (cache_key, data, pinned, cached_at) VALUES (?, ?, 1, 12345)',
            ['srv:/library/metadata/1', '{}'],
          );
          await seeded.customStatement('ALTER TABLE connections ADD COLUMN is_default INTEGER NOT NULL DEFAULT 1');
          await seeded.customStatement('PRAGMA user_version = 20');
          await seeded.close();
          seeded = null;

          reopened = AppDatabase.forTesting(NativeDatabase(file));
          final connectionColumns = (await reopened.customSelect("PRAGMA table_info('connections')").get())
              .map((row) => row.read<String>('name'))
              .toSet();
          final cacheColumns = (await reopened.customSelect("PRAGMA table_info('api_cache')").get())
              .map((row) => row.read<String>('name'))
              .toSet();
          expect(connectionColumns, isNot(contains('is_default')));
          // cached_at is load-bearing (ApiCacheSingleton.getIfFresh); the
          // migration must leave it, and its values, alone.
          expect(cacheColumns, contains('cached_at'));

          final connection = await reopened.select(reopened.connections).getSingle();
          expect(connection.id, 'c1');
          expect(connection.createdAt, 1000);
          final cacheRow = await reopened.select(reopened.apiCache).getSingle();
          expect(cacheRow.cacheKey, 'srv:/library/metadata/1');
          expect(cacheRow.pinned, isTrue);
          expect(cacheRow.cachedAt.millisecondsSinceEpoch ~/ 1000, 12345);

          // The drift table recreation must restore the kind index.
          final indexRows = await reopened
              .customSelect("SELECT name FROM sqlite_master WHERE type = 'index' AND name = 'idx_connections_kind'")
              .get();
          expect(indexRows, hasLength(1));
        } finally {
          await reopened?.close();
          await seeded?.close();
          await tempDir.delete(recursive: true);
          db = AppDatabase.forTesting(NativeDatabase.memory());
        }
      });
      test('v22 migration adds the music_sessions table', () async {
        await db.close();
        final tempDir = await Directory.systemTemp.createTemp('plezy_db_v22_migration_test_');
        final file = File('${tempDir.path}/plezy_downloads.db');
        AppDatabase? seeded;
        AppDatabase? reopened;

        try {
          // Build a v21-shaped database: current schema minus the table this
          // migration adds.
          seeded = AppDatabase.forTesting(NativeDatabase(file));
          await seeded.select(seeded.connections).get();
          await seeded.customStatement('DROP TABLE music_sessions');
          await seeded.customStatement('PRAGMA user_version = 21');
          await seeded.close();
          seeded = null;

          reopened = AppDatabase.forTesting(NativeDatabase(file));
          await reopened.upsertMusicSession(
            MusicSessionRow(
              profileId: 'p1',
              queueJson: '[]',
              orderJson: '[]',
              cursor: 0,
              shuffled: false,
              repeatMode: 'off',
              contextTitle: null,
              contextKind: null,
              positionMs: 1234,
              updatedAt: 1,
            ),
          );
          final row = await reopened.getMusicSession('p1');
          expect(row?.positionMs, 1234);
          await reopened.deleteMusicSessionForProfile('p1');
          expect(await reopened.getMusicSession('p1'), isNull);
        } finally {
          await reopened?.close();
          await seeded?.close();
          await tempDir.delete(recursive: true);
          db = AppDatabase.forTesting(NativeDatabase.memory());
        }
      });
    });

    _registerLegacyDesktopMigrationTests();
  }

  void _registerLegacyDesktopMigrationTests() {
    group('legacy desktop DB migration', () {
      late Directory tempDir;

      setUp(() async {
        tempDir = await Directory.systemTemp.createTemp('plezy_legacy_migration_test_');
      });

      tearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      test('no-op when source does not exist', () async {
        final source = File('${tempDir.path}/Documents/plezy_downloads.db');
        final target = File('${tempDir.path}/AppData/plezy_downloads.db');
        await target.parent.create(recursive: true);

        await migrateLegacyDesktopDatabase(sourceOverride: source, target: target);

        expect(await source.exists(), isFalse);
        expect(await target.exists(), isFalse);
      });

      test('rename happy path moves the file and preserves content', () async {
        final source = File('${tempDir.path}/Documents/plezy_downloads.db');
        final target = File('${tempDir.path}/AppData/plezy_downloads.db');
        await source.parent.create(recursive: true);
        await target.parent.create(recursive: true);
        await source.writeAsBytes([1, 2, 3, 4, 5]);

        await migrateLegacyDesktopDatabase(sourceOverride: source, target: target);

        expect(await source.exists(), isFalse);
        expect(await target.exists(), isTrue);
        expect(await target.readAsBytes(), [1, 2, 3, 4, 5]);
      });

      test('cross-drive rename failure falls back to copy + delete', () async {
        // Simulate Windows ERROR_NOT_SAME_DEVICE by throwing the same
        // exception shape `File.rename` would emit when source and target
        // live on different volumes.
        final source = File('${tempDir.path}/Documents/plezy_downloads.db');
        final target = File('${tempDir.path}/AppData/plezy_downloads.db');
        await source.parent.create(recursive: true);
        await target.parent.create(recursive: true);
        await source.writeAsBytes([9, 8, 7]);

        await migrateLegacyDesktopDatabase(
          sourceOverride: source,
          target: target,
          renameOverride: (_, _) => throw const FileSystemException(
            'Cannot rename file across drives',
            '',
            OSError('The system cannot move the file to a different disk drive', 17),
          ),
        );

        expect(await source.exists(), isFalse, reason: 'source should be deleted after successful copy');
        expect(await target.exists(), isTrue);
        expect(await target.readAsBytes(), [9, 8, 7]);
      });

      test('interrupted fallback copy leaves no canonical partial file and retry succeeds', () async {
        final source = File('${tempDir.path}/Documents/plezy_downloads.db');
        final target = File('${tempDir.path}/AppData/plezy_downloads.db');
        const sourceBytes = [0xAA, 0xBB, 0xCC, 0xDD];
        await source.parent.create(recursive: true);
        await target.parent.create(recursive: true);
        await source.writeAsBytes(sourceBytes);

        File? partialTemporary;
        await expectLater(
          migrateLegacyDesktopDatabase(
            sourceOverride: source,
            target: target,
            renameOverride: (_, _) => throw const FileSystemException('cross-drive', ''),
            copyOverride: (_, temporary) async {
              partialTemporary = temporary;
              final output = await temporary.open(mode: FileMode.writeOnly);
              try {
                await output.writeFrom(sourceBytes, 0, 2);
                await output.flush();
              } finally {
                await output.close();
              }
              throw const FileSystemException('interrupted copy', '');
            },
          ),
          completes,
        );

        expect(await source.exists(), isTrue, reason: 'the intact legacy database must remain retryable');
        expect(await source.readAsBytes(), sourceBytes);
        expect(await target.exists(), isFalse, reason: 'a partial copy must never become canonical');
        expect(partialTemporary, isNotNull);
        expect(await partialTemporary!.exists(), isFalse, reason: 'failed temporary copies must be cleaned');

        await migrateLegacyDesktopDatabase(
          sourceOverride: source,
          target: target,
          renameOverride: (_, _) => throw const FileSystemException('cross-drive', ''),
        );

        expect(await source.exists(), isFalse, reason: 'successful retry removes the legacy database');
        expect(await target.readAsBytes(), sourceBytes);
      });

      test('overlapping fallback publisher cannot replace canonical updates with its stale copy', () async {
        final staleSource = File('${tempDir.path}/Documents/stale.db');
        final winnerSource = File('${tempDir.path}/Documents/winner.db');
        final target = File('${tempDir.path}/AppData/plezy_downloads.db');
        const staleBytes = [0x10, 0x20, 0x30];
        const winnerBytes = [0x40, 0x50, 0x60];
        const updatedCanonicalBytes = [0x70, 0x80, 0x90];
        await staleSource.parent.create(recursive: true);
        await target.parent.create(recursive: true);
        await staleSource.writeAsBytes(staleBytes);
        await winnerSource.writeAsBytes(winnerBytes);

        final staleCopyReady = Completer<void>();
        final releaseStaleCopy = Completer<void>();
        final staleCopyReleased = Completer<void>();
        final winnerPublished = Completer<void>();
        var stalePublishAttempted = false;

        Future<void> failCrossDriveRename(File _, String _) async {
          throw const FileSystemException('cross-drive', '');
        }

        final staleMigration = migrateLegacyDesktopDatabase(
          sourceOverride: staleSource,
          target: target,
          renameOverride: failCrossDriveRename,
          copyOverride: (source, temporary) async {
            await temporary.writeAsBytes(await source.readAsBytes(), flush: true);
            staleCopyReady.complete();
            await releaseStaleCopy.future;
            staleCopyReleased.complete();
          },
          publishOverride: (temporary, canonical) async {
            stalePublishAttempted = true;
            await temporary.rename(canonical.path);
          },
        );
        await staleCopyReady.future;

        final winnerMigration = migrateLegacyDesktopDatabase(
          sourceOverride: winnerSource,
          target: target,
          renameOverride: failCrossDriveRename,
          publishOverride: (temporary, canonical) async {
            await temporary.rename(canonical.path);
            winnerPublished.complete();
            await staleCopyReleased.future;
            await canonical.writeAsBytes(updatedCanonicalBytes, flush: true);
          },
        );
        await winnerPublished.future;

        releaseStaleCopy.complete();
        await Future.wait([winnerMigration, staleMigration]);

        expect(stalePublishAttempted, isFalse);
        expect(await target.readAsBytes(), updatedCanonicalBytes);
        expect(await winnerSource.exists(), isFalse, reason: 'the winning source is removed after publication');
        expect(await staleSource.readAsBytes(), staleBytes, reason: 'the skipped stale source remains retryable');
        final leakedTemporaries = target.parent.listSync().whereType<File>().where(
          (file) => file.path.endsWith('.tmp'),
        );
        expect(leakedTemporaries, isEmpty, reason: 'both publishers clean their sibling temporary copies');
      });

      test('documents directory lookup failure is a silent no-op', () async {
        final previousPathProvider = PathProviderPlatform.instance;
        final target = File('${tempDir.path}/AppData/plezy_downloads.db');
        PathProviderPlatform.instance = _ThrowingDocumentsPathProvider();

        try {
          await expectLater(migrateLegacyDesktopDatabase(target: target), completes);
        } finally {
          PathProviderPlatform.instance = previousPathProvider;
        }

        expect(await target.exists(), isFalse);
      });
    });
  }

  void _registerApiCacheTests() {
    group('ApiCache', () {
      test('default pinned=false, custom pinned=true is honored', () async {
        await db.into(db.apiCache).insert(ApiCacheCompanion.insert(cacheKey: 'k1', data: 'a'));
        await db
            .into(db.apiCache)
            .insert(ApiCacheCompanion.insert(cacheKey: 'k2', data: 'b', pinned: const Value(true)));

        final rows = await (db.select(db.apiCache)..orderBy([(t) => OrderingTerm.asc(t.cacheKey)])).get();
        expect(rows.map((r) => r.pinned).toList(), [false, true]);
      });

      test('cacheKey is the primary key (duplicate insert without replace fails)', () async {
        await db.into(db.apiCache).insert(ApiCacheCompanion.insert(cacheKey: 'dup', data: 'first'));
        expect(
          () => db.into(db.apiCache).insert(ApiCacheCompanion.insert(cacheKey: 'dup', data: 'second')),
          throwsA(isA<Exception>()),
        );
      });
    });
  }

  void _registerOfflineWatchProgressTests() {
    group('OfflineWatchProgress', () {
      Future<int> insertAction({
        String serverId = 's',
        required String ratingKey,
        String? profileId,
        String? clientScopeId,
        required String actionType,
        required int updatedAt,
      }) {
        return db
            .into(db.offlineWatchProgress)
            .insert(
              OfflineWatchProgressCompanion.insert(
                serverId: serverId,
                profileId: Value(profileId),
                clientScopeId: Value(clientScopeId),
                ratingKey: ratingKey,
                globalKey: '$serverId:$ratingKey',
                actionType: actionType,
                createdAt: updatedAt,
                updatedAt: updatedAt,
              ),
            );
      }

      test('upsertProgressAction inserts a new progress row', () async {
        await db.upsertProgressAction(
          serverId: ServerId('srv'),
          ratingKey: '42',
          viewOffset: 5000,
          duration: 10000,
          shouldMarkWatched: false,
        );

        final rows = await db.select(db.offlineWatchProgress).get();
        expect(rows, hasLength(1));
        expect(rows.first.globalKey, 'srv:42');
        expect(rows.first.clientScopeId, isNull);
        expect(rows.first.actionType, OfflineActionType.progress.id);
        expect(rows.first.viewOffset, 5000);
        expect(rows.first.duration, 10000);
        expect(rows.first.shouldMarkWatched, isFalse);
        expect(rows.first.syncAttempts, 0);
      });

      test('upsertProgressAction merges into the existing progress row', () async {
        await db.upsertProgressAction(
          serverId: ServerId('srv'),
          ratingKey: '42',
          viewOffset: 1000,
          duration: 10000,
          shouldMarkWatched: false,
        );
        await db.upsertProgressAction(
          serverId: ServerId('srv'),
          ratingKey: '42',
          viewOffset: 9500,
          duration: 10000,
          shouldMarkWatched: true,
        );

        final rows = await db.select(db.offlineWatchProgress).get();
        expect(rows, hasLength(1));
        expect(rows.first.viewOffset, 9500);
        expect(rows.first.shouldMarkWatched, isTrue);
      });

      test('upsertProgressAction keeps scoped Jellyfin users separate', () async {
        await db.upsertProgressAction(
          serverId: ServerId('srv'),
          clientScopeId: 'srv/user-a',
          ratingKey: '42',
          viewOffset: 1000,
          duration: 10000,
          shouldMarkWatched: false,
        );
        await db.upsertProgressAction(
          serverId: ServerId('srv'),
          clientScopeId: 'srv/user-b',
          ratingKey: '42',
          viewOffset: 9000,
          duration: 10000,
          shouldMarkWatched: true,
        );

        final rows = await (db.select(
          db.offlineWatchProgress,
        )..orderBy([(t) => OrderingTerm.asc(t.clientScopeId)])).get();
        expect(rows, hasLength(2));
        expect(rows.map((r) => r.clientScopeId), ['srv/user-a', 'srv/user-b']);
        expect(rows.map((r) => r.viewOffset), [1000, 9000]);
      });

      test('insertWatchAction (watched) clears prior progress + insert single row', () async {
        // Existing progress row for the same item
        await db.upsertProgressAction(
          serverId: ServerId('srv'),
          ratingKey: '42',
          viewOffset: 5000,
          duration: 10000,
          shouldMarkWatched: false,
        );

        await db.insertWatchAction(
          serverId: ServerId('srv'),
          ratingKey: '42',
          actionType: OfflineActionType.watched.id,
        );

        final rows = await db.select(db.offlineWatchProgress).get();
        expect(rows, hasLength(1));
        expect(rows.first.actionType, OfflineActionType.watched.id);
        expect(rows.first.viewOffset, isNull);
      });

      test('insertWatchAction clears only matching clientScopeId conflicts', () async {
        await db.upsertProgressAction(
          serverId: ServerId('srv'),
          clientScopeId: 'srv/user-a',
          ratingKey: '42',
          viewOffset: 1000,
          duration: 10000,
          shouldMarkWatched: false,
        );
        await db.upsertProgressAction(
          serverId: ServerId('srv'),
          clientScopeId: 'srv/user-b',
          ratingKey: '42',
          viewOffset: 2000,
          duration: 10000,
          shouldMarkWatched: false,
        );

        await db.insertWatchAction(
          serverId: ServerId('srv'),
          clientScopeId: 'srv/user-a',
          ratingKey: '42',
          actionType: OfflineActionType.watched.id,
        );

        final rows = await (db.select(
          db.offlineWatchProgress,
        )..orderBy([(t) => OrderingTerm.asc(t.clientScopeId), (t) => OrderingTerm.asc(t.actionType)])).get();
        expect(rows, hasLength(2));
        expect(rows.map((r) => (r.clientScopeId, r.actionType)).toList(), [
          ('srv/user-a', OfflineActionType.watched.id),
          ('srv/user-b', OfflineActionType.progress.id),
        ]);
      });

      test('getPendingWatchActions returns rows ordered by createdAt asc', () async {
        // Inject deterministic createdAt by raw inserts
        final now = DateTime.now().millisecondsSinceEpoch;
        await db
            .into(db.offlineWatchProgress)
            .insert(
              OfflineWatchProgressCompanion.insert(
                serverId: 's',
                ratingKey: '1',
                globalKey: 's:1',
                actionType: OfflineActionType.watched.id,
                createdAt: now + 100,
                updatedAt: now + 100,
              ),
            );
        await db
            .into(db.offlineWatchProgress)
            .insert(
              OfflineWatchProgressCompanion.insert(
                serverId: 's',
                ratingKey: '2',
                globalKey: 's:2',
                actionType: OfflineActionType.watched.id,
                createdAt: now + 50,
                updatedAt: now + 50,
              ),
            );

        final pending = await db.getPendingWatchActions();
        expect(pending.map((p) => p.ratingKey).toList(), ['2', '1']);
      });

      test('adoptLegacyOfflineWatchActionsForProfile claims null-profile rows', () async {
        await db.insertWatchAction(serverId: ServerId('s'), ratingKey: '1', actionType: OfflineActionType.watched.id);
        await db.insertWatchAction(
          profileId: 'profile-existing',
          serverId: ServerId('s'),
          ratingKey: '2',
          actionType: OfflineActionType.watched.id,
        );

        await db.adoptLegacyOfflineWatchActionsForProfile('profile-a');

        expect((await db.getPendingWatchActions(profileId: 'profile-a')).map((r) => r.ratingKey), ['1']);
        expect((await db.getPendingWatchActions(profileId: 'profile-existing')).map((r) => r.ratingKey), ['2']);
      });

      test('getPendingWatchActionsForServer filters by serverId', () async {
        await db.insertWatchAction(serverId: ServerId('a'), ratingKey: '1', actionType: OfflineActionType.watched.id);
        await db.insertWatchAction(serverId: ServerId('b'), ratingKey: '2', actionType: OfflineActionType.watched.id);
        await db.insertWatchAction(serverId: ServerId('a'), ratingKey: '3', actionType: OfflineActionType.unwatched.id);

        final aRows = await db.getPendingWatchActionsForServer(ServerId('a'));
        expect(aRows.map((r) => r.ratingKey).toSet(), {'1', '3'});

        final bRows = await db.getPendingWatchActionsForServer(ServerId('b'));
        expect(bRows.map((r) => r.ratingKey).toSet(), {'2'});
      });

      test('getLatestWatchAction picks the most recently updated row', () async {
        final now = DateTime.now().millisecondsSinceEpoch;
        await db
            .into(db.offlineWatchProgress)
            .insert(
              OfflineWatchProgressCompanion.insert(
                serverId: 's',
                ratingKey: '1',
                globalKey: 's:1',
                actionType: OfflineActionType.progress.id,
                createdAt: now,
                updatedAt: now - 100,
              ),
            );
        await db
            .into(db.offlineWatchProgress)
            .insert(
              OfflineWatchProgressCompanion.insert(
                serverId: 's',
                ratingKey: '1',
                globalKey: 's:1',
                actionType: OfflineActionType.watched.id,
                createdAt: now,
                updatedAt: now + 50,
              ),
            );

        final latest = await db.getLatestWatchAction('s:1');
        expect(latest, isNotNull);
        expect(latest!.actionType, OfflineActionType.watched.id);
      });

      test('getLatestWatchAction returns null when no rows', () async {
        expect(await db.getLatestWatchAction('nope:nope'), isNull);
      });

      test('single and batched watch-action reads preserve newest-first ordering', () async {
        final oldestId = await insertAction(
          ratingKey: 'ordered',
          actionType: OfflineActionType.progress.id,
          updatedAt: 100,
        );
        final olderTieId = await insertAction(
          ratingKey: 'ordered',
          actionType: OfflineActionType.watched.id,
          updatedAt: 200,
        );
        final newerTieId = await insertAction(
          ratingKey: 'ordered',
          actionType: OfflineActionType.unwatched.id,
          updatedAt: 200,
        );
        final expectedIds = [newerTieId, olderTieId, oldestId];

        final single = await db.getWatchActionsForKey('s:ordered');
        final batched = await db.getWatchActionsForKeys({'s:ordered'});

        expect(single.map((action) => action.id), expectedIds);
        expect(batched['s:ordered']!.map((action) => action.id), expectedIds);
        expect((await db.getLatestWatchAction('s:ordered'))!.id, newerTieId);
        expect((await db.getLatestWatchActionsForKeys({'s:ordered'}))['s:ordered']!.id, newerTieId);
      });

      test('single and batched watch-action reads distinguish null and compound scopes', () async {
        final nullScopeId = await insertAction(
          ratingKey: 'scoped',
          actionType: OfflineActionType.unwatched.id,
          updatedAt: 100,
        );
        final compoundScopeId = await insertAction(
          ratingKey: 'scoped',
          clientScopeId: 's/user-a',
          actionType: OfflineActionType.watched.id,
          updatedAt: 200,
        );

        final singleNull = await db.getWatchActionsForKey('s:scoped', filterClientScope: true);
        final singleCompound = await db.getWatchActionsForKey(
          's:scoped',
          clientScopeId: 's/user-a',
          filterClientScope: true,
        );
        final batchedNull = await db.getWatchActionsForKeys(
          {'s:scoped'},
          clientScopeIdsByGlobalKey: {'s:scoped': null},
        );
        final batchedCompound = await db.getWatchActionsForKeys(
          {'s:scoped'},
          clientScopeIdsByGlobalKey: {'s:scoped': 's/user-a'},
        );

        expect(singleNull.map((action) => action.id), [nullScopeId]);
        expect(singleCompound.map((action) => action.id), [compoundScopeId]);
        expect(batchedNull['s:scoped']!.map((action) => action.id), [nullScopeId]);
        expect(batchedCompound['s:scoped']!.map((action) => action.id), [compoundScopeId]);
        expect((await db.getLatestWatchAction('s:scoped', filterClientScope: true))!.id, nullScopeId);
        expect(
          (await db.getLatestWatchAction('s:scoped', clientScopeId: 's/user-a', filterClientScope: true))!.id,
          compoundScopeId,
        );
        expect(
          (await db.getLatestWatchActionsForKeys(
            {'s:scoped'},
            clientScopeIdsByGlobalKey: {'s:scoped': null},
          ))['s:scoped']!.id,
          nullScopeId,
        );
        expect(
          (await db.getLatestWatchActionsForKeys(
            {'s:scoped'},
            clientScopeIdsByGlobalKey: {'s:scoped': 's/user-a'},
          ))['s:scoped']!.id,
          compoundScopeId,
        );
      });

      test('single and batched watch-action reads isolate profiles', () async {
        final profileAId = await insertAction(
          ratingKey: 'profiled',
          profileId: 'profile-a',
          actionType: OfflineActionType.unwatched.id,
          updatedAt: 100,
        );
        await insertAction(
          ratingKey: 'profiled',
          profileId: 'profile-b',
          actionType: OfflineActionType.watched.id,
          updatedAt: 200,
        );

        final single = await db.getWatchActionsForKey('s:profiled', profileId: 'profile-a', filterProfile: true);
        final batched = await db.getWatchActionsForKeys({'s:profiled'}, profileId: 'profile-a', filterProfile: true);

        expect(single.map((action) => action.id), [profileAId]);
        expect(batched['s:profiled']!.map((action) => action.id), [profileAId]);
        expect(
          (await db.getLatestWatchAction('s:profiled', profileId: 'profile-a', filterProfile: true))!.id,
          profileAId,
        );
        expect(
          (await db.getLatestWatchActionsForKeys(
            {'s:profiled'},
            profileId: 'profile-a',
            filterProfile: true,
          ))['s:profiled']!.id,
          profileAId,
        );
      });

      test('watch-action query values treat wildcard characters literally', () async {
        final exactId = await insertAction(
          serverId: 'server_%',
          ratingKey: 'item%_',
          profileId: 'profile_%',
          clientScopeId: 'server_%/user_1',
          actionType: OfflineActionType.watched.id,
          updatedAt: 100,
        );
        await insertAction(
          serverId: 'server_%',
          ratingKey: 'item%_',
          profileId: 'profile_abc',
          clientScopeId: 'server_%/user_1',
          actionType: OfflineActionType.unwatched.id,
          updatedAt: 400,
        );
        await insertAction(
          serverId: 'server_%',
          ratingKey: 'item%_',
          profileId: 'profile_%',
          clientScopeId: 'server_abc/user_a',
          actionType: OfflineActionType.unwatched.id,
          updatedAt: 300,
        );
        await insertAction(
          serverId: 'server_abc',
          ratingKey: 'itemZZZx',
          profileId: 'profile_%',
          clientScopeId: 'server_%/user_1',
          actionType: OfflineActionType.unwatched.id,
          updatedAt: 200,
        );
        const globalKey = 'server_%:item%_';
        const scopes = {globalKey: 'server_%/user_1'};

        final single = await db.getWatchActionsForKey(
          globalKey,
          profileId: 'profile_%',
          filterProfile: true,
          clientScopeId: 'server_%/user_1',
          filterClientScope: true,
        );
        final batched = await db.getWatchActionsForKeys(
          {globalKey},
          profileId: 'profile_%',
          filterProfile: true,
          clientScopeIdsByGlobalKey: scopes,
        );

        expect(single.map((action) => action.id), [exactId]);
        expect(single.single.serverId, 'server_%');
        expect(single.single.ratingKey, 'item%_');
        expect(batched[globalKey]!.map((action) => action.id), [exactId]);
        expect(
          (await db.getLatestWatchAction(
            globalKey,
            profileId: 'profile_%',
            filterProfile: true,
            clientScopeId: 'server_%/user_1',
            filterClientScope: true,
          ))!.id,
          exactId,
        );
        expect(
          (await db.getLatestWatchActionsForKeys(
            {globalKey},
            profileId: 'profile_%',
            filterProfile: true,
            clientScopeIdsByGlobalKey: scopes,
          ))[globalKey]!.id,
          exactId,
        );
      });

      test('getLatestWatchActionsForKeys batches lookups, latest per key', () async {
        final now = DateTime.now().millisecondsSinceEpoch;
        await db
            .into(db.offlineWatchProgress)
            .insert(
              OfflineWatchProgressCompanion.insert(
                serverId: 's',
                ratingKey: '1',
                globalKey: 's:1',
                actionType: OfflineActionType.progress.id,
                createdAt: now,
                updatedAt: now,
              ),
            );
        await db
            .into(db.offlineWatchProgress)
            .insert(
              OfflineWatchProgressCompanion.insert(
                serverId: 's',
                ratingKey: '1',
                globalKey: 's:1',
                actionType: OfflineActionType.watched.id,
                createdAt: now,
                updatedAt: now + 100,
              ),
            );
        await db
            .into(db.offlineWatchProgress)
            .insert(
              OfflineWatchProgressCompanion.insert(
                serverId: 's',
                ratingKey: '2',
                globalKey: 's:2',
                actionType: OfflineActionType.unwatched.id,
                createdAt: now,
                updatedAt: now,
              ),
            );

        final result = await db.getLatestWatchActionsForKeys({'s:1', 's:2', 's:3-missing'});
        expect(result.keys.toSet(), {'s:1', 's:2'});
        expect(result['s:1']!.actionType, OfflineActionType.watched.id);
        expect(result['s:2']!.actionType, OfflineActionType.unwatched.id);
      });

      test('getLatestWatchActionsForKeys filters by expected clientScopeId', () async {
        final now = DateTime.now().millisecondsSinceEpoch;
        await db
            .into(db.offlineWatchProgress)
            .insert(
              OfflineWatchProgressCompanion.insert(
                serverId: 'jf',
                clientScopeId: const Value('jf/user-a'),
                ratingKey: '1',
                globalKey: 'jf:1',
                actionType: OfflineActionType.unwatched.id,
                createdAt: now,
                updatedAt: now,
              ),
            );
        await db
            .into(db.offlineWatchProgress)
            .insert(
              OfflineWatchProgressCompanion.insert(
                serverId: 'jf',
                clientScopeId: const Value('jf/user-b'),
                ratingKey: '1',
                globalKey: 'jf:1',
                actionType: OfflineActionType.watched.id,
                createdAt: now,
                updatedAt: now + 100,
              ),
            );

        final userA = await db.getLatestWatchActionsForKeys({'jf:1'}, clientScopeIdsByGlobalKey: {'jf:1': 'jf/user-a'});
        final userB = await db.getLatestWatchActionsForKeys({'jf:1'}, clientScopeIdsByGlobalKey: {'jf:1': 'jf/user-b'});

        expect(userA['jf:1']!.actionType, OfflineActionType.unwatched.id);
        expect(userB['jf:1']!.actionType, OfflineActionType.watched.id);
      });

      test('getLatestWatchActionsForKeys filters by profile when requested', () async {
        final now = DateTime.now().millisecondsSinceEpoch;
        await db
            .into(db.offlineWatchProgress)
            .insert(
              OfflineWatchProgressCompanion.insert(
                serverId: 's',
                profileId: const Value('profile-a'),
                ratingKey: '1',
                globalKey: 's:1',
                actionType: OfflineActionType.unwatched.id,
                createdAt: now,
                updatedAt: now,
              ),
            );
        await db
            .into(db.offlineWatchProgress)
            .insert(
              OfflineWatchProgressCompanion.insert(
                serverId: 's',
                profileId: const Value('profile-b'),
                ratingKey: '1',
                globalKey: 's:1',
                actionType: OfflineActionType.watched.id,
                createdAt: now,
                updatedAt: now + 100,
              ),
            );

        final profileA = await db.getLatestWatchActionsForKeys({'s:1'}, profileId: 'profile-a', filterProfile: true);
        final profileB = await db.getLatestWatchActionsForKeys({'s:1'}, profileId: 'profile-b', filterProfile: true);
        final globalLatest = await db.getLatestWatchActionsForKeys({'s:1'});

        expect(profileA['s:1']!.actionType, OfflineActionType.unwatched.id);
        expect(profileB['s:1']!.actionType, OfflineActionType.watched.id);
        expect(globalLatest['s:1']!.actionType, OfflineActionType.watched.id);
      });

      test('getLatestWatchActionsForKeys with empty input returns empty map (no query)', () async {
        expect(await db.getLatestWatchActionsForKeys({}), isEmpty);
      });

      test('updateSyncAttemptIfUnchanged increments syncAttempts and stores lastError', () async {
        await db.insertWatchAction(serverId: ServerId('s'), ratingKey: '1', actionType: OfflineActionType.watched.id);
        final inserted = (await db.select(db.offlineWatchProgress).get()).single;

        expect(await db.updateSyncAttemptIfUnchanged(inserted.id, inserted.updatedAt, 'boom'), isTrue);
        var row = (await db.select(db.offlineWatchProgress).get()).single;
        expect(row.syncAttempts, 1);
        expect(row.lastError, 'boom');

        expect(await db.updateSyncAttemptIfUnchanged(row.id, row.updatedAt, null), isTrue);
        row = (await db.select(db.offlineWatchProgress).get()).single;
        expect(row.syncAttempts, 2);
        expect(row.lastError, isNull);
      });

      test('updateSyncAttemptIfUnchanged is a no-op when id does not exist', () async {
        expect(await db.updateSyncAttemptIfUnchanged(999, 0, 'irrelevant'), isFalse);
        expect(await db.select(db.offlineWatchProgress).get(), isEmpty);
      });

      test('deleteWatchActionIfUnchanged removes only the matching row', () async {
        await db.insertWatchAction(serverId: ServerId('s'), ratingKey: '1', actionType: OfflineActionType.watched.id);
        await db.insertWatchAction(serverId: ServerId('s'), ratingKey: '2', actionType: OfflineActionType.watched.id);
        final rows = await db.select(db.offlineWatchProgress).get();
        expect(rows, hasLength(2));

        expect(await db.deleteWatchActionIfUnchanged(rows.first.id, rows.first.updatedAt), isTrue);
        expect(await db.select(db.offlineWatchProgress).get(), hasLength(1));
      });

      test('getPendingSyncCount counts every row', () async {
        expect(await db.getPendingSyncCount(), 0);

        await db.insertWatchAction(serverId: ServerId('s'), ratingKey: '1', actionType: OfflineActionType.watched.id);
        await db.insertWatchAction(serverId: ServerId('s'), ratingKey: '2', actionType: OfflineActionType.unwatched.id);
        expect(await db.getPendingSyncCount(), 2);
      });

      test('clearAllWatchActions empties the table', () async {
        await db.insertWatchAction(serverId: ServerId('s'), ratingKey: '1', actionType: OfflineActionType.watched.id);
        await db.insertWatchAction(serverId: ServerId('s'), ratingKey: '2', actionType: OfflineActionType.unwatched.id);

        await db.clearAllWatchActions();
        expect(await db.select(db.offlineWatchProgress).get(), isEmpty);
      });
    });
  }
}

Future<void> _createSchemaV13Fixture(AppDatabase database) async {
  await database.select(database.apiCache).get();
  await database.customStatement('DROP INDEX IF EXISTS idx_offline_watch_progress_profile');
  await database.customStatement('DROP INDEX IF EXISTS idx_offline_watch_progress_server');
  await database.customStatement('DROP TABLE IF EXISTS profile_connections');
  await database.customStatement('DROP TABLE IF EXISTS profiles');
  await database.customStatement('DROP TABLE IF EXISTS connections');
  await database.customStatement('ALTER TABLE offline_watch_progress DROP COLUMN client_scope_id');
  await database.customStatement('ALTER TABLE offline_watch_progress DROP COLUMN profile_id');
  await database.customStatement('PRAGMA user_version = 13');
}

class _ThrowingDocumentsPathProvider extends PathProviderPlatform with MockPlatformInterfaceMixin {
  @override
  Future<String?> getApplicationDocumentsPath() async => throw Exception('documents unavailable');
}
