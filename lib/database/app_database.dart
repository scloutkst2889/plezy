import 'dart:async';
import 'dart:convert';
import 'dart:io';
import '../media/ids.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;

import 'tables.dart';
import 'tvos_database_recovery_store.dart';
import '../services/base_shared_preferences_service.dart';
import '../services/credential_vault.dart';
import '../utils/app_logger.dart';
import '../utils/serial_future_queue.dart';
import '../utils/global_key_utils.dart';

part 'app_database.g.dart';

enum OfflineActionType {
  progress,
  watched,
  unwatched;

  String get id => switch (this) {
    OfflineActionType.progress => 'progress',
    OfflineActionType.watched => 'watched',
    OfflineActionType.unwatched => 'unwatched',
  };
}

final class AppDatabaseBootstrap {
  const AppDatabaseBootstrap({required this.database, required this.recoveryOutcome});

  final AppDatabase database;
  final TvosDatabaseRecoveryOutcome recoveryOutcome;
}

@DriftDatabase(
  tables: [
    ApiCache,
    OfflineWatchProgress,
    Connections,
    Profiles,
    ProfileConnections,
    MusicSessions,
  ],
)
class AppDatabase extends _$AppDatabase {
  AppDatabase._(QueryExecutor executor, {TvosDatabaseRecoveryStore? recoveryStore})
    : this._withRecovery(executor, recoveryStore);

  @visibleForTesting
  AppDatabase.forTesting(QueryExecutor executor, {TvosDatabaseRecoveryStore? recoveryStore})
    : this._withRecovery(executor, recoveryStore);
  AppDatabase._withRecovery(super.e, this._recoveryStore);

  final TvosDatabaseRecoveryStore? _recoveryStore;
  static final Object _durabilityZoneKey = Object();
  static final SerialFutureQueue _tvosRecoveryQueue = SerialFutureQueue();

  static Future<AppDatabaseBootstrap> open({
    bool isTvos = const bool.fromEnvironment('TVOS_BUILD'),
    File? databaseFile,
    SharedPreferencesWithCache? preferences,
    QueryExecutor Function(File file)? executorFactory,
    TvosDatabaseRecoveryStore? recoveryStore,
    TvosDatabaseRecoveryPriorInstallEvidence? priorInstallEvidence,
  }) async {
    final file = databaseFile ?? await _resolveProductionDatabaseFile();
    if (!await file.parent.exists()) {
      await file.parent.create(recursive: true);
    }
    if (databaseFile == null && !Platform.isAndroid && !Platform.isIOS && !await file.exists()) {
      await migrateLegacyDesktopDatabase(target: file);
    }

    final databaseExisted = await file.exists();
    if (!databaseExisted) {
      await _removeOrphanedDatabaseSidecars(file);
    }

    final prefs = preferences ?? await BaseSharedPreferencesService.sharedCache();
    final store = recoveryStore ?? TvosDatabaseRecoveryStore(prefs, isTvos: isTvos);
    final database = AppDatabase._((executorFactory ?? _createNativeDatabase)(file), recoveryStore: store);
    try {
      if (!isTvos) {
        await database.customSelect('SELECT 1').get();
      }
      final outcome = await _tvosRecoveryQueue.run(
        () => store.reconcile(
          databaseExisted: databaseExisted,
          readIdentity: database._readProtectedIdentityRecoveryRows,
          readPending: database._readPendingRecoveryRows,
          restore: database._restoreRecoverySnapshot,
          hasPriorInstallEvidence:
              priorInstallEvidence ??
              () async {
                return (prefs.getString('active_app_profile_id')?.isNotEmpty ?? false) ||
                    (prefs.getBool('profile_migration_v1_done') ?? false) ||
                    (prefs.getString('credential_vault_key_v1')?.isNotEmpty ?? false);
              },
        ),
      );
      return AppDatabaseBootstrap(database: database, recoveryOutcome: outcome);
    } catch (_) {
      await database.close();
      rethrow;
    }
  }

  Future<T> runIdentityMutation<T>(Future<T> Function() mutation) {
    return _runDurableMutation(TvosDatabaseRecoveryGroup.identity, mutation);
  }

  Future<void> acknowledgeTvosDatabaseRecoveryRequired() {
    final store = _recoveryStore;
    if (store == null || !store.isTvos) return Future<void>.value();

    return _tvosRecoveryQueue.run(
      () => store.acknowledgeRecoveryRequired(
        readIdentity: _readProtectedIdentityRecoveryRows,
        readPending: _readPendingRecoveryRows,
      ),
    );
  }

  Future<T> _runPendingMutation<T>(Future<T> Function() mutation) {
    return _runDurableMutation(TvosDatabaseRecoveryGroup.pending, mutation);
  }

  Future<T> _runDurableMutation<T>(TvosDatabaseRecoveryGroup group, Future<T> Function() mutation) {
    final store = _recoveryStore;
    if (store == null || !store.isTvos) return mutation();
    if (Zone.current[_durabilityZoneKey] == this) return mutation();

    return _tvosRecoveryQueue.run(
      () => runZoned(
        () => store.runDurableMutation(
          group: group,
          mutation: mutation,
          readIdentity: _readProtectedIdentityRecoveryRows,
          readPending: _readPendingRecoveryRows,
        ),
        zoneValues: {_durabilityZoneKey: this},
      ),
    );
  }

  Future<Map<String, Object?>> _readProtectedIdentityRecoveryRows() async {
    await _migrateLegacyCredentialsBeforeRecoverySnapshot();
    return _readIdentityRecoveryRows();
  }

  Future<void> _migrateLegacyCredentialsBeforeRecoverySnapshot() async {
    final connectionUpdates = <(String, String)>[];
    for (final row in await select(connections).get()) {
      final decoded = jsonDecode(row.configJson);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Invalid connection configuration');
      }
      if (!_containsPlaintextConnectionCredential(row.kind, decoded)) continue;
      final protected = await CredentialVault.protectConnectionConfig(row.kind, decoded);
      connectionUpdates.add((row.id, jsonEncode(protected)));
    }

    final tokenUpdates = <(String, String, String)>[];
    for (final row in await select(profileConnections).get()) {
      if (row.userToken.isEmpty || CredentialVault.isProtected(row.userToken)) continue;
      tokenUpdates.add((row.profileId, row.connectionId, await CredentialVault.protect(row.userToken)));
    }
    if (connectionUpdates.isEmpty && tokenUpdates.isEmpty) return;

    await transaction(() async {
      for (final (id, configJson) in connectionUpdates) {
        await (update(
          connections,
        )..where((table) => table.id.equals(id))).write(ConnectionsCompanion(configJson: Value(configJson)));
      }
      for (final (profileId, connectionId, token) in tokenUpdates) {
        await (update(profileConnections)
              ..where((table) => table.profileId.equals(profileId) & table.connectionId.equals(connectionId)))
            .write(ProfileConnectionsCompanion(userToken: Value(token)));
      }
    });
  }

  static bool _containsPlaintextConnectionCredential(String kind, Map<String, dynamic> config) {
    bool isPlaintext(Object? value) => value is String && value.isNotEmpty && !CredentialVault.isProtected(value);
    if (kind != 'plex') return false;
    if (isPlaintext(config['accountToken'])) return true;
    final servers = config['servers'];
    return servers is List && servers.any((server) => server is Map && isPlaintext(server['accessToken']));
  }

  Future<Map<String, Object?>> _readIdentityRecoveryRows() async {
    final connectionRows = await (select(connections)..orderBy([(t) => OrderingTerm.asc(t.id)])).get();
    final profileRows = await (select(profiles)..orderBy([(t) => OrderingTerm.asc(t.id)])).get();
    final joinRows = await (select(
      profileConnections,
    )..orderBy([(t) => OrderingTerm.asc(t.profileId), (t) => OrderingTerm.asc(t.connectionId)])).get();
    return {
      'connections': [for (final row in connectionRows) row.toJson()],
      'profiles': [for (final row in profileRows) row.toJson()],
      'profileConnections': [for (final row in joinRows) row.toJson()],
    };
  }

  Future<Map<String, Object?>> _readPendingRecoveryRows() async {
    final rows = await (select(offlineWatchProgress)..orderBy([(t) => OrderingTerm.asc(t.id)])).get();
    return {
      'offlineWatchProgress': [for (final row in rows) row.toJson()],
    };
  }

  Future<void> _restoreRecoverySnapshot(TvosDatabaseRecoverySnapshot snapshot) async {
    final connectionRows = _decodeRecoveryRows(snapshot.identity, 'connections', ConnectionRow.fromJson);
    final profileRows = _decodeRecoveryRows(snapshot.identity, 'profiles', ProfileRow.fromJson);
    final joinRows = _decodeRecoveryRows(snapshot.identity, 'profileConnections', ProfileConnectionRow.fromJson);
    final pendingRows = _decodeRecoveryRows(
      snapshot.pending,
      'offlineWatchProgress',
      OfflineWatchProgressItem.fromJson,
    );

    for (var index = 0; index < connectionRows.length; index++) {
      final row = connectionRows[index];
      final decoded = jsonDecode(row.configJson);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Invalid connection configuration');
      }
      if (_containsPlaintextConnectionCredential(row.kind, decoded)) {
        connectionRows[index] = row.copyWith(
          configJson: jsonEncode(await CredentialVault.protectConnectionConfig(row.kind, decoded)),
        );
      }
    }
    for (var index = 0; index < joinRows.length; index++) {
      final row = joinRows[index];
      if (row.userToken.isNotEmpty && !CredentialVault.isProtected(row.userToken)) {
        joinRows[index] = row.copyWith(userToken: await CredentialVault.protect(row.userToken));
      }
    }

    await transaction(() async {
      await delete(profileConnections).go();
      await delete(profiles).go();
      await delete(connections).go();
      await delete(offlineWatchProgress).go();
      for (final row in connectionRows) {
        await into(connections).insert(row.toCompanion(false));
      }
      for (final row in profileRows) {
        await into(profiles).insert(row.toCompanion(false));
      }
      for (final row in joinRows) {
        await into(profileConnections).insert(row.toCompanion(false));
      }
      for (final row in pendingRows) {
        await into(offlineWatchProgress).insert(row.toCompanion(false));
      }
    });
  }

  static const Map<String, Set<String>> _retiredRecoveryColumns = {
    'connections': {'isDefault'},
  };

  static List<T> _decodeRecoveryRows<T extends DataClass>(
    Map<String, Object?> group,
    String key,
    T Function(Map<String, dynamic> json) fromJson,
  ) {
    final value = group[key];
    if (value is! List) throw _invalidRecoveryImage;
    final retired = _retiredRecoveryColumns[key];
    return [
      for (final row in value)
        if (row is Map<String, dynamic>)
          _decodeRecoveryRow(
            retired == null
                ? row
                : {
                    for (final entry in row.entries)
                      if (!retired.contains(entry.key)) entry.key: entry.value,
                  },
            fromJson,
          )
        else
          throw _invalidRecoveryImage,
    ];
  }

  static T _decodeRecoveryRow<T extends DataClass>(
    Map<String, dynamic> row,
    T Function(Map<String, dynamic> json) fromJson,
  ) {
    final T decoded;
    try {
      decoded = fromJson(row);
    } catch (_) {
      throw _invalidRecoveryImage;
    }
    if (!mapEquals(decoded.toJson(), row)) throw _invalidRecoveryImage;
    return decoded;
  }

  static const FormatException _invalidRecoveryImage = FormatException('Invalid tvOS database recovery image');

  /// Kept at schemaVersion 25 for 100% bidirectional compatibility with
  /// existing `~/.local/share/com.edde746.plezy/plezy_downloads.db` installs.
  @override
  int get schemaVersion => 25;

  @override
  MigrationStrategy get migration {
    return MigrationStrategy(
      beforeOpen: (details) async {
        await customStatement('PRAGMA foreign_keys = ON');
      },
      onCreate: (Migrator m) async {
        await m.createAll();
      },
      onUpgrade: (Migrator m, int from, int to) async {
        if (from < 7) {
          await _ignoreAlreadyExists('OfflineWatchProgress table', () => m.createTable(offlineWatchProgress));
        }
        if (from < 14) {
          await _ignoreAlreadyExists('Connections table', () => m.createTable(connections));
          await _ignoreAlreadyExists('Index idx_connections_kind', () => m.create(idxConnectionsKind));
          await _ignoreAlreadyExists('Profiles table', () => m.createTable(profiles));
          await _ignoreAlreadyExists('Index idx_profiles_kind', () => m.create(idxProfilesKind));
          await _ignoreAlreadyExists('ProfileConnections table', () => m.createTable(profileConnections));
          await _ignoreAlreadyExists(
            'Index idx_profile_connections_connection_id',
            () => m.create(idxProfileConnectionsConnectionId),
          );
          await _ignoreAlreadyExists(
            'Index idx_profile_connections_profile_id',
            () => m.create(idxProfileConnectionsProfileId),
          );
          await _ignoreAlreadyExists(
            'OfflineWatchProgress.clientScopeId column',
            () => m.addColumn(offlineWatchProgress, offlineWatchProgress.clientScopeId),
          );
          await _ignoreAlreadyExists(
            'OfflineWatchProgress.profileId column',
            () => m.addColumn(offlineWatchProgress, offlineWatchProgress.profileId),
          );
          await _ignoreAlreadyExists(
            'Index idx_offline_watch_progress_server',
            () => m.create(idxOfflineWatchProgressServer),
          );
          await _ignoreAlreadyExists(
            'Index idx_offline_watch_progress_profile',
            () => m.create(idxOfflineWatchProgressProfile),
          );
        }
        if (from < 21) {
          await m.alterTable(TableMigration(connections));
        }
        if (from < 22) {
          await _ignoreAlreadyExists('MusicSessions table', () => m.createTable(musicSessions));
        }
      },
    );
  }

  Future<void> _ignoreAlreadyExists(String label, Future<void> Function() operation) async {
    try {
      await operation();
    } catch (e) {
      final message = e.toString().toLowerCase();
      if (message.contains('already exists') || message.contains('duplicate column name')) {
        appLogger.w('$label already exists during migration: $e');
        return;
      }
      rethrow;
    }
  }

  Expression<bool> _nullableTextPredicate(GeneratedColumn<String> column, String? value) {
    return value == null ? column.isNull() : column.equals(value);
  }

  Future<List<OfflineWatchProgressItem>> getPendingWatchActions({String? profileId}) {
    final query = select(offlineWatchProgress)..orderBy([(t) => OrderingTerm.asc(t.createdAt)]);
    if (profileId != null) {
      query.where((t) => t.profileId.equals(profileId));
    }
    return query.get();
  }

  Future<void> adoptLegacyOfflineWatchActionsForProfile(String profileId) async {
    if (profileId.isEmpty) return;
    await _runPendingMutation(
      () => (update(
        offlineWatchProgress,
      )..where((t) => t.profileId.isNull())).write(OfflineWatchProgressCompanion(profileId: Value(profileId))),
    );
  }

  @visibleForTesting
  Future<List<OfflineWatchProgressItem>> getPendingWatchActionsForServer(ServerId serverId, {String? profileId}) {
    return (select(offlineWatchProgress)
          ..where(
            (t) =>
                t.serverId.equals(serverId) &
                (profileId == null ? const Constant(true) : t.profileId.equals(profileId)),
          )
          ..orderBy([(t) => OrderingTerm.asc(t.createdAt)]))
        .get();
  }

  SimpleSelectStatement<$OfflineWatchProgressTable, OfflineWatchProgressItem> _watchActionsQuery(
    Expression<bool> Function($OfflineWatchProgressTable table) matchesKey, {
    String? profileId,
    bool filterProfile = false,
    String? clientScopeId,
    bool filterClientScope = false,
  }) {
    return select(offlineWatchProgress)
      ..where(
        (t) =>
            matchesKey(t) &
            (filterProfile ? _nullableTextPredicate(t.profileId, profileId) : const Constant(true)) &
            (filterClientScope ? _nullableTextPredicate(t.clientScopeId, clientScopeId) : const Constant(true)),
      )
      ..orderBy([(t) => OrderingTerm.desc(t.updatedAt), (t) => OrderingTerm.desc(t.id)]);
  }

  @visibleForTesting
  Future<OfflineWatchProgressItem?> getLatestWatchAction(
    String globalKey, {
    String? profileId,
    bool filterProfile = false,
    String? clientScopeId,
    bool filterClientScope = false,
  }) {
    return (_watchActionsQuery(
      (t) => t.globalKey.equals(globalKey),
      profileId: profileId,
      filterProfile: filterProfile,
      clientScopeId: clientScopeId,
      filterClientScope: filterClientScope,
    )..limit(1)).getSingleOrNull();
  }

  Future<List<OfflineWatchProgressItem>> getWatchActionsForKey(
    String globalKey, {
    String? profileId,
    bool filterProfile = false,
    String? clientScopeId,
    bool filterClientScope = false,
  }) {
    return _watchActionsQuery(
      (t) => t.globalKey.equals(globalKey),
      profileId: profileId,
      filterProfile: filterProfile,
      clientScopeId: clientScopeId,
      filterClientScope: filterClientScope,
    ).get();
  }

  Future<Map<String, List<OfflineWatchProgressItem>>> getWatchActionsForKeys(
    Set<String> globalKeys, {
    String? profileId,
    bool filterProfile = false,
    Map<String, String?>? clientScopeIdsByGlobalKey,
  }) async {
    if (globalKeys.isEmpty) return const {};
    final rows = await _watchActionsQuery(
      (t) => t.globalKey.isIn(globalKeys),
      profileId: profileId,
      filterProfile: filterProfile,
    ).get();

    final result = <String, List<OfflineWatchProgressItem>>{};
    for (final action in rows) {
      if (clientScopeIdsByGlobalKey != null && clientScopeIdsByGlobalKey.containsKey(action.globalKey)) {
        final expectedScope = clientScopeIdsByGlobalKey[action.globalKey];
        if (!_clientScopeValuesMatch(action.clientScopeId, expectedScope)) continue;
      }
      result.putIfAbsent(action.globalKey, () => <OfflineWatchProgressItem>[]).add(action);
    }
    return result;
  }

  Future<Map<String, OfflineWatchProgressItem>> getLatestWatchActionsForKeys(
    Set<String> globalKeys, {
    String? profileId,
    bool filterProfile = false,
    Map<String, String?>? clientScopeIdsByGlobalKey,
  }) async {
    final actionsByKey = await getWatchActionsForKeys(
      globalKeys,
      profileId: profileId,
      filterProfile: filterProfile,
      clientScopeIdsByGlobalKey: clientScopeIdsByGlobalKey,
    );
    return {for (final entry in actionsByKey.entries) entry.key: entry.value.first};
  }

  bool _clientScopeValuesMatch(String? actual, String? expected) {
    final normalizedActual = actual == null || actual.isEmpty ? null : actual;
    final normalizedExpected = expected == null || expected.isEmpty ? null : expected;
    return normalizedActual == normalizedExpected;
  }

  Future<({int rowId, int revision})> upsertProgressAction({
    String? profileId,
    required ServerId serverId,
    String? clientScopeId,
    required String ratingKey,
    required int viewOffset,
    required int? duration,
    required bool shouldMarkWatched,
  }) async {
    return _runPendingMutation(() async {
      final globalKey = buildGlobalKey(ServerId(serverId), ratingKey);
      final now = DateTime.now().millisecondsSinceEpoch;

      return transaction(() async {
        final existing =
            await (select(offlineWatchProgress)
                  ..where(
                    (t) =>
                        t.globalKey.equals(globalKey) &
                        _nullableTextPredicate(t.profileId, profileId) &
                        _nullableTextPredicate(t.clientScopeId, clientScopeId) &
                        t.actionType.equals(OfflineActionType.progress.id),
                  )
                  ..orderBy([(t) => OrderingTerm.asc(t.id)]))
                .get();

        final keep = existing.isEmpty ? null : existing.first;
        if (keep != null) {
          final nextRevision = keep.updatedAt + 1;
          final revision = now > nextRevision ? now : nextRevision;
          await (update(offlineWatchProgress)..where((t) => t.id.equals(keep.id))).write(
            OfflineWatchProgressCompanion(
              viewOffset: Value(viewOffset),
              duration: Value(duration),
              shouldMarkWatched: Value(shouldMarkWatched),
              profileId: Value(profileId),
              clientScopeId: Value(clientScopeId),
              updatedAt: Value(revision),
              syncAttempts: const Value(0),
              lastError: const Value<String?>(null),
            ),
          );
          final duplicateIds = existing.skip(1).map((row) => row.id).toList(growable: false);
          if (duplicateIds.isNotEmpty) {
            await (delete(offlineWatchProgress)..where((t) => t.id.isIn(duplicateIds))).go();
          }
          return (rowId: keep.id, revision: revision);
        }

        final rowId = await into(offlineWatchProgress).insert(
          OfflineWatchProgressCompanion.insert(
            serverId: serverId,
            profileId: Value(profileId),
            clientScopeId: Value(clientScopeId),
            ratingKey: ratingKey,
            globalKey: globalKey,
            actionType: OfflineActionType.progress.id,
            viewOffset: Value(viewOffset),
            duration: Value(duration),
            shouldMarkWatched: Value(shouldMarkWatched),
            createdAt: now,
            updatedAt: now,
          ),
        );
        return (rowId: rowId, revision: now);
      });
    });
  }

  Future<({int rowId, int revision})> insertWatchAction({
    String? profileId,
    required ServerId serverId,
    String? clientScopeId,
    required String ratingKey,
    required String actionType,
  }) async {
    return _runPendingMutation(() async {
      final globalKey = buildGlobalKey(ServerId(serverId), ratingKey);
      final now = DateTime.now().millisecondsSinceEpoch;

      return transaction(() async {
        await (delete(offlineWatchProgress)..where(
              (t) =>
                  t.globalKey.equals(globalKey) &
                  _nullableTextPredicate(t.profileId, profileId) &
                  _nullableTextPredicate(t.clientScopeId, clientScopeId),
            ))
            .go();

        final rowId = await into(offlineWatchProgress).insert(
          OfflineWatchProgressCompanion.insert(
            serverId: serverId,
            profileId: Value(profileId),
            clientScopeId: Value(clientScopeId),
            ratingKey: ratingKey,
            globalKey: globalKey,
            actionType: actionType,
            createdAt: now,
            updatedAt: now,
          ),
        );
        return (rowId: rowId, revision: now);
      });
    });
  }

  Future<int> deleteQueuedProgressForItem({
    String? profileId,
    required ServerId serverId,
    String? clientScopeId,
    required String ratingKey,
    int? beforeRevision,
  }) {
    return _runPendingMutation(() async {
      final globalKey = buildGlobalKey(ServerId(serverId), ratingKey);
      return (delete(offlineWatchProgress)..where(
            (t) =>
                t.globalKey.equals(globalKey) &
                _nullableTextPredicate(t.profileId, profileId) &
                _nullableTextPredicate(t.clientScopeId, clientScopeId) &
                t.actionType.equals(OfflineActionType.progress.id) &
                (beforeRevision == null ? const Constant(true) : t.updatedAt.isSmallerThanValue(beforeRevision)),
          ))
          .go();
    });
  }

  Future<bool> deleteWatchActionIfUnchanged(int id, int revision) {
    return _runPendingMutation(() async {
      final deleted = await (delete(
        offlineWatchProgress,
      )..where((t) => t.id.equals(id) & t.updatedAt.equals(revision))).go();
      return deleted != 0;
    });
  }

  Future<bool> updateSyncAttemptIfUnchanged(int id, int revision, String? errorMessage) {
    return _runPendingMutation(() async {
      final updated = await customUpdate(
        'UPDATE offline_watch_progress SET sync_attempts = sync_attempts + 1, last_error = ? '
        'WHERE id = ? AND updated_at = ?',
        variables: [Variable<String>(errorMessage), Variable<int>(id), Variable<int>(revision)],
        updates: {offlineWatchProgress},
      );
      return updated != 0;
    });
  }

  Future<int> getPendingSyncCount({String? profileId, int? maxSyncAttempts}) async {
    final query = selectOnly(offlineWatchProgress)..addColumns([offlineWatchProgress.id.count()]);
    if (profileId != null) {
      query.where(offlineWatchProgress.profileId.equals(profileId));
    }
    if (maxSyncAttempts != null) {
      query.where(offlineWatchProgress.syncAttempts.isSmallerThanValue(maxSyncAttempts));
    }
    final count = await query.map((row) => row.read(offlineWatchProgress.id.count())).getSingle();
    return count ?? 0;
  }

  Future<void> clearAllWatchActions() {
    return _runPendingMutation(() async {
      await delete(offlineWatchProgress).go();
    });
  }

  Future<void> deleteWatchActionsForProfile(String profileId) async {
    await _runPendingMutation(() async {
      await (delete(offlineWatchProgress)..where((t) => t.profileId.equals(profileId))).go();
    });
  }

  Future<void> upsertMusicSession(MusicSessionRow row) {
    return into(musicSessions).insertOnConflictUpdate(row);
  }

  Future<void> updateMusicSessionProgress({
    required String profileId,
    required int cursor,
    required int positionMs,
    required int updatedAt,
  }) async {
    await (update(musicSessions)..where((t) => t.profileId.equals(profileId))).write(
      MusicSessionsCompanion(cursor: Value(cursor), positionMs: Value(positionMs), updatedAt: Value(updatedAt)),
    );
  }

  Future<MusicSessionRow?> getMusicSession(String profileId) {
    return (select(musicSessions)..where((t) => t.profileId.equals(profileId))).getSingleOrNull();
  }

  Future<void> deleteMusicSessionForProfile(String profileId) async {
    await (delete(musicSessions)..where((t) => t.profileId.equals(profileId))).go();
  }

  Future<void> clearAllMusicSessions() async {
    await delete(musicSessions).go();
  }
}

Future<File> _resolveProductionDatabaseFile() async {
  final dbFolder = (Platform.isAndroid || Platform.isIOS)
      ? await getApplicationDocumentsDirectory()
      : await getApplicationSupportDirectory();
  return File(p.join(dbFolder.path, 'plezy_downloads.db'));
}

Future<void> _removeOrphanedDatabaseSidecars(File databaseFile) async {
  for (final suffix in const ['-wal', '-shm']) {
    final sidecar = File('${databaseFile.path}$suffix');
    try {
      if (await sidecar.exists()) await sidecar.delete();
    } on FileSystemException catch (error, stackTrace) {
      appLogger.w('Unable to remove orphaned database sidecar ${sidecar.path}', error: error, stackTrace: stackTrace);
    }
  }
}

QueryExecutor _createNativeDatabase(File file) {
  return NativeDatabase.createInBackground(
    file,
    setup: (db) {
      db.execute('PRAGMA journal_mode=WAL');
      db.execute('PRAGMA synchronous=NORMAL');
      db.execute('PRAGMA foreign_keys = ON');
    },
  );
}

Future<void> migrateLegacyDesktopDatabase({
  required File target,
  File? sourceOverride,
  Future<void> Function(File source, String targetPath)? renameOverride,
  Future<void> Function(File source, File temporary)? copyOverride,
  Future<void> Function(File temporary, File target)? publishOverride,
}) async {
  final File oldFile;
  try {
    if (sourceOverride != null) {
      oldFile = sourceOverride;
    } else {
      final oldFolder = await getApplicationDocumentsDirectory();
      oldFile = File(p.join(oldFolder.path, 'plezy_downloads.db'));
    }
    if (!await oldFile.exists()) return;
  } catch (e, st) {
    appLogger.w('Legacy DB migration skipped before source lookup completed', error: e, stackTrace: st);
    return;
  }

  try {
    final moved = await _withLegacyDatabasePublishLock(target, () async {
      if (await target.exists()) {
        appLogger.w('Legacy DB migration skipped because ${target.path} now exists');
        return false;
      }
      if (renameOverride != null) {
        await renameOverride(oldFile, target.path);
      } else {
        await oldFile.rename(target.path);
      }
      return true;
    });
    if (!moved) return;
    appLogger.i('Moved legacy DB from ${oldFile.path} → ${target.path}');
    return;
  } on FileSystemException catch (e) {
    appLogger.w('Legacy DB rename failed (osError=${e.osError?.errorCode}); falling back to copy', error: e);
  }

  final temporary = File(
    p.join(
      target.parent.path,
      '.${p.basename(target.path)}.legacy-migration-$pid-${DateTime.now().microsecondsSinceEpoch}.tmp',
    ),
  );
  try {
    if (copyOverride != null) {
      await copyOverride(oldFile, temporary);
    } else {
      await _copyFileAndSync(oldFile, temporary);
    }

    final published = await _withLegacyDatabasePublishLock(target, () async {
      if (await target.exists()) {
        appLogger.w('Legacy DB migration skipped because ${target.path} now exists');
        return false;
      }
      if (publishOverride != null) {
        await publishOverride(temporary, target);
      } else {
        await temporary.rename(target.path);
      }
      return true;
    });
    if (!published) return;
    try {
      await oldFile.delete();
    } catch (e) {
      appLogger.w('Legacy DB copied but old file delete failed: $e');
    }
    appLogger.i('Copied legacy DB from ${oldFile.path} → ${target.path}');
  } catch (e, st) {
    appLogger.e('Legacy DB migration failed entirely', error: e, stackTrace: st);
  } finally {
    try {
      if (await temporary.exists()) await temporary.delete();
    } catch (e, st) {
      appLogger.w('Failed to clean legacy DB migration temporary file', error: e, stackTrace: st);
    }
  }
}

Future<T> _withLegacyDatabasePublishLock<T>(File target, Future<T> Function() action) async {
  final lockFile = File(p.join(target.parent.path, '.${p.basename(target.path)}.legacy-migration.lock'));
  final handle = await lockFile.open(mode: FileMode.append);
  var locked = false;
  try {
    await handle.lock(FileLock.blockingExclusive);
    locked = true;
    return await action();
  } finally {
    try {
      if (locked) await handle.unlock();
    } finally {
      await handle.close();
    }
  }
}

Future<void> _copyFileAndSync(File source, File destination) async {
  final input = await source.open();
  try {
    final output = await destination.open(mode: FileMode.writeOnly);
    try {
      final buffer = Uint8List(64 * 1024);
      while (true) {
        final bytesRead = await input.readInto(buffer);
        if (bytesRead == 0) break;
        await output.writeFrom(buffer, 0, bytesRead);
      }
      await output.flush();
    } finally {
      await output.close();
    }
  } finally {
    await input.close();
  }
}
