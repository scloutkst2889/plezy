import 'dart:async';
import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:drift/drift.dart';

import '../database/app_database.dart';
import '../services/credential_vault.dart';
import '../utils/app_logger.dart';
import 'connection.dart';

/// CRUD over the persisted [Connections] table (Plex-only edition).
class ConnectionRegistry {
  ConnectionRegistry(this._db);

  final AppDatabase _db;
  static const DeepCollectionEquality _configEquality = DeepCollectionEquality();

  final Expando<Map<String, Object?>> _decryptedConfigs = Expando<Map<String, Object?>>(
    'ConnectionRegistry.decryptedConfigs',
  );

  bool hasSameConfig(Connection a, Connection b) {
    final aConfig = _decryptedConfigs[a] ??= a.toConfigJson();
    final bConfig = _decryptedConfigs[b] ??= b.toConfigJson();
    return _configEquality.equals(aConfig, bConfig);
  }

  Stream<List<Connection>> watchConnections() {
    return (_db.select(_db.connections)..orderBy([(t) => OrderingTerm.asc(t.createdAt)])).watch().asyncMap(
      (rows) async => (await Future.wait(rows.map(_rowToConnection))).whereType<Connection>().toList(),
    );
  }

  Future<List<Connection>> list() async {
    final rows = await (_db.select(_db.connections)..orderBy([(t) => OrderingTerm.asc(t.createdAt)])).get();
    return (await Future.wait(rows.map(_rowToConnection))).whereType<Connection>().toList();
  }

  Future<Connection?> get(String id) async {
    final row = await (_db.select(_db.connections)..where((t) => t.id.equals(id))).getSingleOrNull();
    if (row == null) return null;
    return _rowToConnection(row);
  }

  Future<void> upsert(Connection connection, {Connection? expected, void Function()? checkCurrent}) async {
    await _db.runIdentityMutation(() async {
      final existing = await (_db.select(_db.connections)..where((t) => t.id.equals(connection.id))).getSingleOrNull();
      checkCurrent?.call();
      if (expected != null) {
        final current = existing == null ? null : await _rowToConnection(existing);
        checkCurrent?.call();
        if (current == null || !hasSameConfig(current, expected)) {
          throw StateError('The connection changed after validation.');
        }
      }
      final createdAt = existing?.createdAt ?? connection.createdAt.millisecondsSinceEpoch;
      final protectedConfig = await CredentialVault.protectConnectionConfig(
        connection.kind.id,
        connection.toConfigJson(),
      );
      final row = ConnectionsCompanion(
        id: Value(connection.id),
        kind: Value(connection.kind.id),
        displayName: Value(connection.displayName),
        configJson: Value(jsonEncode(protectedConfig)),
        createdAt: Value(createdAt),
        lastAuthenticatedAt: Value(connection.lastAuthenticatedAt?.millisecondsSinceEpoch),
      );
      checkCurrent?.call();
      await _db.into(_db.connections).insertOnConflictUpdate(row);
    });
    appLogger.d('ConnectionRegistry: upserted ${connection.kind.id}/${connection.id}');
  }

  Future<void> remove(String id) async {
    await _db.runIdentityMutation(() async {
      await (_db.delete(_db.connections)..where((t) => t.id.equals(id))).go();
    });
    appLogger.d('ConnectionRegistry: removed $id');
  }

  Future<void> clear() async {
    await _db.runIdentityMutation(() async {
      await _db.delete(_db.connections).go();
    });
  }

  Future<List<PlexAccountConnection>> listPlexAccounts() async {
    final all = await list();
    return all.whereType<PlexAccountConnection>().toList();
  }

  Future<PlexAccountConnection?> getPlexAccount(String id) async {
    final c = await get(id);
    return c is PlexAccountConnection ? c : null;
  }

  Future<Connection?> _rowToConnection(ConnectionRow row) async {
    if (row.kind != 'plex') {
      appLogger.w('ConnectionRegistry: ignoring non-Plex connection row ${row.id} (${row.kind})');
      return null;
    }
    try {
      final json = jsonDecode(row.configJson) as Map<String, dynamic>;
      final revealed = await CredentialVault.revealConnectionConfig('plex', json);
      final createdAt = DateTime.fromMillisecondsSinceEpoch(row.createdAt);
      final lastAuth = row.lastAuthenticatedAt == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(row.lastAuthenticatedAt!);
      final connection = PlexAccountConnection.fromConfigJson(
        id: row.id,
        json: revealed.config,
        createdAt: createdAt,
        lastAuthenticatedAt: lastAuth,
      );
      _decryptedConfigs[connection] = revealed.config;
      if (revealed.migrated) {
        await upsert(connection);
      }
      return connection;
    } catch (e, st) {
      appLogger.e('ConnectionRegistry: failed to decode connection ${row.id}', error: e, stackTrace: st);
      return null;
    }
  }
}
