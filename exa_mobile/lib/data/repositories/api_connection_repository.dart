import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../database/app_database.dart';
import '../models/api_connection.dart';
import '../secure_storage.dart';

/// Where connection secrets live. An interface so tests (and the desktop)
/// can hold them in memory; the app uses [SecureApiSecretStore].
abstract class ApiSecretStore {
  Future<String?> read(String connectionId);
  Future<void> write(String connectionId, String secret);
  Future<void> delete(String connectionId);
}

class SecureApiSecretStore implements ApiSecretStore {
  SecureApiSecretStore([FlutterSecureStorage? storage])
      : _storage = storage ?? appSecureStorage;

  final FlutterSecureStorage _storage;

  static String _key(String connectionId) => 'api_secret_$connectionId';

  @override
  Future<String?> read(String connectionId) async {
    try {
      return await _storage.read(key: _key(connectionId));
    } catch (error) {
      if (isDecryptionFailure(error)) throw const CredentialsUnreadable();
      rethrow;
    }
  }

  @override
  Future<void> write(String connectionId, String secret) =>
      _storage.write(key: _key(connectionId), value: secret);

  @override
  Future<void> delete(String connectionId) =>
      _storage.delete(key: _key(connectionId));
}

class InMemoryApiSecretStore implements ApiSecretStore {
  final Map<String, String> _secrets = {};

  @override
  Future<String?> read(String connectionId) async => _secrets[connectionId];

  @override
  Future<void> write(String connectionId, String secret) async =>
      _secrets[connectionId] = secret;

  @override
  Future<void> delete(String connectionId) async =>
      _secrets.remove(connectionId);
}

class ApiConnectionException implements Exception {
  const ApiConnectionException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Connected business systems and their operations.
class ApiConnectionRepository {
  ApiConnectionRepository(this._database, {ApiSecretStore? secrets})
      : secrets = secrets ?? SecureApiSecretStore();

  final AppDatabase _database;
  final ApiSecretStore secrets;
  static const _uuid = Uuid();

  // ------------------------------------------------------- connections --

  Future<List<ApiConnection>> listConnections({bool enabledOnly = false}) async {
    final rows = await _database.db.query(
      'api_connections',
      where: enabledOnly ? 'enabled = 1' : null,
      orderBy: 'title COLLATE NOCASE ASC',
    );
    return rows.map(ApiConnection.fromRow).toList();
  }

  Future<ApiConnection?> getConnection(String id) async {
    final rows = await _database.db
        .query('api_connections', where: 'id = ?', whereArgs: [id], limit: 1);
    return rows.isEmpty ? null : ApiConnection.fromRow(rows.first);
  }

  Future<ApiConnection?> getConnectionByName(String name) async {
    final rows = await _database.db.query('api_connections',
        where: 'name = ?', whereArgs: [name.trim().toLowerCase()], limit: 1);
    return rows.isEmpty ? null : ApiConnection.fromRow(rows.first);
  }

  /// Creates a connection. [secret] goes to secure storage, never the row.
  Future<ApiConnection> createConnection({
    required String name,
    required String title,
    required String baseUrl,
    String description = '',
    ApiAuthType authType = ApiAuthType.none,
    String authKeyName = '',
    String username = '',
    Map<String, String> defaultHeaders = const {},
    bool trusted = false,
    String? secret,
  }) async {
    final slug = name.trim().toLowerCase();
    _checkSlug(slug, 'Connection name');
    final url = normalizeBaseUrl(baseUrl);
    if (await getConnectionByName(slug) != null) {
      throw ApiConnectionException(
          'A connection named "$slug" already exists.');
    }
    final now = DateTime.now();
    final connection = ApiConnection(
      id: 'api_${_uuid.v4()}',
      name: slug,
      title: title.trim().isEmpty ? slug : title.trim(),
      baseUrl: url,
      description: description.trim(),
      authType: authType,
      authKeyName: authKeyName.trim(),
      username: username.trim(),
      defaultHeaders: defaultHeaders,
      trusted: trusted,
      createdAt: now,
      updatedAt: now,
    );
    await _database.db.insert('api_connections', connection.toRow());
    if (secret != null && secret.isNotEmpty) {
      await secrets.write(connection.id, secret);
    }
    return connection;
  }

  /// Saves [connection]. A non-null [secret] replaces the stored one; an
  /// empty string removes it.
  Future<ApiConnection> updateConnection(ApiConnection connection,
      {String? secret}) async {
    _checkSlug(connection.name, 'Connection name');
    final clash = await getConnectionByName(connection.name);
    if (clash != null && clash.id != connection.id) {
      throw ApiConnectionException(
          'A connection named "${connection.name}" already exists.');
    }
    final saved = connection.copyWith(
      baseUrl: normalizeBaseUrl(connection.baseUrl),
      updatedAt: DateTime.now(),
    );
    await _database.db.update('api_connections', saved.toRow(),
        where: 'id = ?', whereArgs: [connection.id]);
    if (secret != null) {
      if (secret.isEmpty) {
        await secrets.delete(connection.id);
      } else {
        await secrets.write(connection.id, secret);
      }
    }
    return saved;
  }

  /// Removes the connection, its operations (cascade) and its secret.
  Future<void> deleteConnection(String id) async {
    await _database.db.delete('api_operations',
        where: 'connection_id = ?', whereArgs: [id]);
    await _database.db
        .delete('api_connections', where: 'id = ?', whereArgs: [id]);
    await secrets.delete(id);
  }

  Future<bool> hasSecret(String connectionId) async {
    try {
      final secret = await secrets.read(connectionId);
      return secret != null && secret.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  // -------------------------------------------------------- operations --

  Future<List<ApiOperation>> listOperations(String connectionId,
      {bool enabledOnly = false}) async {
    final rows = await _database.db.query(
      'api_operations',
      where: enabledOnly
          ? 'connection_id = ? AND enabled = 1'
          : 'connection_id = ?',
      whereArgs: [connectionId],
      orderBy: 'tag COLLATE NOCASE ASC, name ASC',
    );
    return rows.map(ApiOperation.fromRow).toList();
  }

  Future<int> countOperations(String connectionId,
      {bool enabledOnly = true}) async {
    final rows = await _database.db.rawQuery(
      'SELECT COUNT(*) AS n FROM api_operations WHERE connection_id = ?'
      '${enabledOnly ? ' AND enabled = 1' : ''}',
      [connectionId],
    );
    return (rows.first['n'] as int?) ?? 0;
  }

  Future<ApiOperation?> getOperation(
      String connectionId, String operationName) async {
    final rows = await _database.db.query(
      'api_operations',
      where: 'connection_id = ? AND name = ?',
      whereArgs: [connectionId, operationName.trim().toLowerCase()],
      limit: 1,
    );
    return rows.isEmpty ? null : ApiOperation.fromRow(rows.first);
  }

  /// Adds or replaces (by name) one operation.
  Future<ApiOperation> saveOperation({
    required String connectionId,
    required String name,
    required String method,
    required String path,
    ApiEffect? effect,
    String summary = '',
    List<ApiParam> params = const [],
    Map<String, Object?>? bodySchema,
    String tag = '',
    bool enabled = true,
    String? replacingId,
  }) async {
    final slug = name.trim().toLowerCase();
    _checkSlug(slug, 'Operation name');
    final verb = method.trim().toUpperCase();
    if (!_methods.contains(verb)) {
      throw ApiConnectionException(
          'Method must be one of ${_methods.join(', ')}.');
    }
    final cleanPath = normalizeOperationPath(path);
    final existing = await getOperation(connectionId, slug);
    if (existing != null && replacingId != null && existing.id != replacingId) {
      throw ApiConnectionException(
          'This connection already has an operation named "$slug".');
    }
    final now = DateTime.now();
    final id = replacingId ?? existing?.id ?? 'apiop_${_uuid.v4()}';
    final operation = ApiOperation(
      id: id,
      connectionId: connectionId,
      name: slug,
      method: verb,
      path: cleanPath,
      effect: effect ?? ApiEffect.forMethod(verb),
      summary: summary.trim(),
      params: params,
      bodySchema: bodySchema,
      tag: tag.trim(),
      enabled: enabled,
      createdAt: existing?.createdAt ?? now,
      updatedAt: now,
    );
    await _database.db.insert('api_operations', operation.toRow(),
        conflictAlgorithm: ConflictAlgorithm.replace);
    return operation;
  }

  /// Imports [operations] into a connection. An operation whose name already
  /// exists is updated in place - except for the user's own choices (its
  /// effect and whether it is enabled), which an import never overrides.
  Future<({int added, int updated})> importOperations(
      String connectionId, List<ApiOperation> operations) async {
    var added = 0;
    var updated = 0;
    final existing = {
      for (final op in await listOperations(connectionId)) op.name: op,
    };
    final batch = _database.db.batch();
    final now = DateTime.now();
    for (final draft in operations) {
      final previous = existing[draft.name];
      final row = ApiOperation(
        id: previous?.id ?? 'apiop_${_uuid.v4()}',
        connectionId: connectionId,
        name: draft.name,
        method: draft.method,
        path: draft.path,
        effect: previous?.effect ?? draft.effect,
        summary: draft.summary,
        params: draft.params,
        bodySchema: draft.bodySchema,
        tag: draft.tag,
        enabled: previous?.enabled ?? draft.enabled,
        createdAt: previous?.createdAt ?? now,
        updatedAt: now,
      ).toRow();
      if (previous == null) {
        batch.insert('api_operations', row);
        added++;
      } else {
        batch.update('api_operations', row,
            where: 'id = ?', whereArgs: [previous.id]);
        updated++;
      }
    }
    await batch.commit(noResult: true);
    return (added: added, updated: updated);
  }

  Future<void> setOperationEnabled(String id, bool enabled) =>
      _database.db.update(
        'api_operations',
        {'enabled': enabled ? 1 : 0, 'updated_at': _now()},
        where: 'id = ?',
        whereArgs: [id],
      );

  Future<void> setOperationEffect(String id, ApiEffect effect) =>
      _database.db.update(
        'api_operations',
        {'effect': effect.wireName, 'updated_at': _now()},
        where: 'id = ?',
        whereArgs: [id],
      );

  Future<void> deleteOperation(String id) =>
      _database.db.delete('api_operations', where: 'id = ?', whereArgs: [id]);

  // ------------------------------------------------------------ helpers --

  static const _methods = ['GET', 'POST', 'PUT', 'PATCH', 'DELETE', 'HEAD'];

  static String _now() => DateTime.now().toIso8601String();

  static void _checkSlug(String slug, String what) {
    if (!isValidApiSlug(slug)) {
      throw ApiConnectionException(
          '$what must be lower-case letters, digits and underscores, '
          'starting with a letter (e.g. "erp" or "create_invoice").');
    }
  }

  /// Trims, requires http(s) and a host, drops a trailing slash.
  static String normalizeBaseUrl(String raw) {
    final text = raw.trim();
    final uri = Uri.tryParse(text);
    if (uri == null ||
        !(uri.scheme == 'https' || uri.scheme == 'http') ||
        uri.host.isEmpty) {
      throw const ApiConnectionException(
          'The base address must start with https:// (or http:// for a '
          'server on your own network) and include a host name.');
    }
    if (uri.hasQuery || uri.hasFragment) {
      throw const ApiConnectionException(
          'The base address must not contain ? or #. Put fixed query '
          'values in the operation instead.');
    }
    return text.replaceAll(RegExp(r'/+$'), '');
  }

  static String normalizeOperationPath(String raw) {
    var text = raw.trim();
    if (text.isEmpty) text = '/';
    if (text.contains('://') || text.startsWith('//')) {
      throw const ApiConnectionException(
          'An operation path is relative to the connection, e.g. '
          '/invoices/{id} - not a full address.');
    }
    if (!text.startsWith('/')) text = '/$text';
    return text;
  }
}
