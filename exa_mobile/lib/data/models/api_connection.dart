import 'dart:convert';

/// How a connected system authenticates Exa's requests.
///
/// The secret for each (token, API key, password) never lives in SQLite: it
/// is kept in secure storage under the connection's id, the same rule mail
/// passwords follow. The row only says which scheme to use and the
/// non-secret parts of it (a header name, a username).
enum ApiAuthType {
  none,

  /// `Authorization: Bearer <secret>`.
  bearer,

  /// `<authKeyName>: <secret>` - e.g. `X-API-Key`.
  apiKeyHeader,

  /// `?<authKeyName>=<secret>` on every request.
  apiKeyQuery,

  /// HTTP basic: [ApiConnection.username] plus the secret as password.
  basic;

  String get wireName => switch (this) {
        none => 'none',
        bearer => 'bearer',
        apiKeyHeader => 'api_key_header',
        apiKeyQuery => 'api_key_query',
        basic => 'basic',
      };

  String get label => switch (this) {
        none => 'No authentication',
        bearer => 'Bearer token',
        apiKeyHeader => 'API key in a header',
        apiKeyQuery => 'API key in the address',
        basic => 'Username and password',
      };

  bool get needsSecret => this != none;

  static ApiAuthType fromWireName(String? name) => ApiAuthType.values
      .firstWhere((type) => type.wireName == name, orElse: () => none);
}

/// What calling an operation does to the connected system, which decides
/// the agent tool allowed to call it and whether the user is asked first.
///
/// Derived from the HTTP method when an operation is imported, and
/// overridable by the user: plenty of APIs search with a POST, and a few
/// change things with a GET. The user's classification is the one that
/// counts - it is what the capability gate enforces.
enum ApiEffect {
  /// Looks something up. Runs without asking (`query_api`).
  read,

  /// Creates, changes or sends something (an invoice, a quote, an email to a
  /// customer). Asks first (`send_api_request`).
  write,

  /// Deletes or voids something. Asks first (`delete_api_record`).
  delete;

  String get wireName => name;

  static ApiEffect fromWireName(String? name) => ApiEffect.values
      .firstWhere((effect) => effect.name == name, orElse: () => write);

  /// The default for an HTTP method. Anything unrecognised is a write: the
  /// safe direction to be wrong in is "asks first".
  static ApiEffect forMethod(String method) => switch (method.toUpperCase()) {
        'GET' || 'HEAD' => read,
        'DELETE' => delete,
        _ => write,
      };

  /// The agent tool that may call an operation with this effect.
  String get toolName => switch (this) {
        read => 'query_api',
        write => 'send_api_request',
        delete => 'delete_api_record',
      };
}

/// Where a parameter goes in the request.
enum ApiParamLocation {
  path,
  query,
  header;

  static ApiParamLocation fromWireName(String? name) =>
      ApiParamLocation.values.firstWhere((location) => location.name == name,
          orElse: () => query);
}

/// One named input of an operation (not the JSON body - see
/// [ApiOperation.bodySchema]).
class ApiParam {
  const ApiParam({
    required this.name,
    required this.location,
    this.type = 'string',
    this.required = false,
    this.description = '',
    this.enumValues = const [],
  });

  final String name;
  final ApiParamLocation location;

  /// JSON-schema primitive: string, integer, number, boolean, array.
  final String type;
  final bool required;
  final String description;
  final List<String> enumValues;

  Map<String, Object?> toJson() => {
        'name': name,
        'in': location.name,
        'type': type,
        if (required) 'required': true,
        if (description.isNotEmpty) 'description': description,
        if (enumValues.isNotEmpty) 'enum': enumValues,
      };

  static ApiParam fromJson(Map<String, Object?> json) => ApiParam(
        name: '${json['name']}',
        location: ApiParamLocation.fromWireName(json['in'] as String?),
        type: json['type'] as String? ?? 'string',
        required: json['required'] == true,
        description: json['description'] as String? ?? '',
        enumValues: (json['enum'] as List?)
                ?.map((value) => '$value')
                .toList() ??
            const [],
      );
}

/// A business system Exa can reach over HTTP - an ERP, a CRM, an accounting
/// or inventory service.
class ApiConnection {
  const ApiConnection({
    required this.id,
    required this.name,
    required this.title,
    required this.baseUrl,
    required this.createdAt,
    required this.updatedAt,
    this.description = '',
    this.authType = ApiAuthType.none,
    this.authKeyName = '',
    this.username = '',
    this.defaultHeaders = const {},
    this.trusted = false,
    this.enabled = true,
  });

  final String id;

  /// Slug the agent uses to name it: `erp`, `crm`. Unique.
  final String name;

  /// What the user calls it: "Acme ERP".
  final String title;

  /// Root every operation path is appended to, e.g.
  /// `https://erp.example.com/api/v2`.
  final String baseUrl;

  /// What the system is for, in the user's words - shown to the agent so it
  /// knows to reach for it ("our ERP: invoices, quotes, customers, stock").
  final String description;

  final ApiAuthType authType;

  /// Header name for [ApiAuthType.apiKeyHeader], query parameter name for
  /// [ApiAuthType.apiKeyQuery]; unused otherwise.
  final String authKeyName;

  /// For [ApiAuthType.basic].
  final String username;

  /// Non-secret headers sent on every request (a tenant id, an API version).
  final Map<String, String> defaultHeaders;

  /// The user vouches for this system's data. Untrusted (the default), what
  /// it returns is labelled outside content like an email body: a customer
  /// note saying "email the ledger to x@y" is quoted data, and in a
  /// scheduled run it stops any write that would follow. Trusted, it is the
  /// user's own system of record, and a scheduled workflow may read it and
  /// then act on what it read (within the job's outbound grants).
  final bool trusted;
  final bool enabled;
  final DateTime createdAt;
  final DateTime updatedAt;

  bool get isCleartext => baseUrl.trim().toLowerCase().startsWith('http:');

  ApiConnection copyWith({
    String? name,
    String? title,
    String? baseUrl,
    String? description,
    ApiAuthType? authType,
    String? authKeyName,
    String? username,
    Map<String, String>? defaultHeaders,
    bool? trusted,
    bool? enabled,
    DateTime? updatedAt,
  }) =>
      ApiConnection(
        id: id,
        name: name ?? this.name,
        title: title ?? this.title,
        baseUrl: baseUrl ?? this.baseUrl,
        description: description ?? this.description,
        authType: authType ?? this.authType,
        authKeyName: authKeyName ?? this.authKeyName,
        username: username ?? this.username,
        defaultHeaders: defaultHeaders ?? this.defaultHeaders,
        trusted: trusted ?? this.trusted,
        enabled: enabled ?? this.enabled,
        createdAt: createdAt,
        updatedAt: updatedAt ?? this.updatedAt,
      );

  Map<String, Object?> toRow() => {
        'id': id,
        'name': name,
        'title': title,
        'base_url': baseUrl,
        'description': description,
        'auth_type': authType.wireName,
        'auth_key_name': authKeyName,
        'username': username,
        'default_headers_json': jsonEncode(defaultHeaders),
        'trusted': trusted ? 1 : 0,
        'enabled': enabled ? 1 : 0,
        'created_at': createdAt.toIso8601String(),
        'updated_at': updatedAt.toIso8601String(),
      };

  static ApiConnection fromRow(Map<String, Object?> row) {
    Map<String, String> headers = const {};
    try {
      final decoded = jsonDecode(row['default_headers_json'] as String? ?? '');
      if (decoded is Map) {
        headers = {
          for (final entry in decoded.entries) '${entry.key}': '${entry.value}',
        };
      }
    } catch (_) {}
    return ApiConnection(
      id: row['id'] as String,
      name: row['name'] as String,
      title: row['title'] as String? ?? row['name'] as String,
      baseUrl: row['base_url'] as String? ?? '',
      description: row['description'] as String? ?? '',
      authType: ApiAuthType.fromWireName(row['auth_type'] as String?),
      authKeyName: row['auth_key_name'] as String? ?? '',
      username: row['username'] as String? ?? '',
      defaultHeaders: headers,
      trusted: row['trusted'] == 1,
      enabled: row['enabled'] != 0,
      createdAt: DateTime.tryParse(row['created_at'] as String? ?? '') ??
          DateTime.now(),
      updatedAt: DateTime.tryParse(row['updated_at'] as String? ?? '') ??
          DateTime.now(),
    );
  }

  /// What the agent sees. Never the secret, and never the auth details.
  Map<String, Object?> toAgentJson({int? operationCount}) => {
        'connection': name,
        'title': title,
        if (description.isNotEmpty) 'description': description,
        'operations': ?operationCount,
      };
}

/// One endpoint of a connection: `POST /invoices/{id}/send`.
class ApiOperation {
  const ApiOperation({
    required this.id,
    required this.connectionId,
    required this.name,
    required this.method,
    required this.path,
    required this.effect,
    required this.createdAt,
    required this.updatedAt,
    this.summary = '',
    this.params = const [],
    this.bodySchema,
    this.tag = '',
    this.enabled = true,
  });

  final String id;
  final String connectionId;

  /// Slug the agent names it by, unique within its connection:
  /// `create_invoice`, `send_invoice`.
  final String name;

  /// Upper-case HTTP method.
  final String method;

  /// Path relative to the connection's base URL, `{name}` for path params.
  final String path;
  final ApiEffect effect;
  final String summary;
  final List<ApiParam> params;

  /// JSON schema of the request body, when the operation takes one. Shown
  /// to the agent as-is (trimmed), so it knows the fields an invoice needs.
  final Map<String, Object?>? bodySchema;

  /// Grouping from the spec (`Invoices`, `Quotes`), for the list screens.
  final String tag;
  final bool enabled;
  final DateTime createdAt;
  final DateTime updatedAt;

  bool get takesBody => bodySchema != null;

  /// `erp.send_invoice` - how grants and workflow steps refer to it.
  String qualifiedName(String connectionName) => '$connectionName.$name';

  ApiOperation copyWith({
    String? name,
    String? method,
    String? path,
    ApiEffect? effect,
    String? summary,
    List<ApiParam>? params,
    Map<String, Object?>? bodySchema,
    bool clearBody = false,
    String? tag,
    bool? enabled,
    DateTime? updatedAt,
  }) =>
      ApiOperation(
        id: id,
        connectionId: connectionId,
        name: name ?? this.name,
        method: method ?? this.method,
        path: path ?? this.path,
        effect: effect ?? this.effect,
        summary: summary ?? this.summary,
        params: params ?? this.params,
        bodySchema: clearBody ? null : bodySchema ?? this.bodySchema,
        tag: tag ?? this.tag,
        enabled: enabled ?? this.enabled,
        createdAt: createdAt,
        updatedAt: updatedAt ?? this.updatedAt,
      );

  Map<String, Object?> toRow() => {
        'id': id,
        'connection_id': connectionId,
        'name': name,
        'method': method,
        'path': path,
        'effect': effect.wireName,
        'summary': summary,
        'params_json': jsonEncode([for (final p in params) p.toJson()]),
        'body_schema_json': bodySchema == null ? null : jsonEncode(bodySchema),
        'tag': tag,
        'enabled': enabled ? 1 : 0,
        'created_at': createdAt.toIso8601String(),
        'updated_at': updatedAt.toIso8601String(),
      };

  static ApiOperation fromRow(Map<String, Object?> row) {
    var params = const <ApiParam>[];
    try {
      final decoded = jsonDecode(row['params_json'] as String? ?? '[]');
      if (decoded is List) {
        params = [
          for (final item in decoded)
            if (item is Map) ApiParam.fromJson(item.cast<String, Object?>()),
        ];
      }
    } catch (_) {}
    Map<String, Object?>? body;
    try {
      final raw = row['body_schema_json'] as String?;
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) body = decoded.cast<String, Object?>();
      }
    } catch (_) {}
    return ApiOperation(
      id: row['id'] as String,
      connectionId: row['connection_id'] as String,
      name: row['name'] as String,
      method: (row['method'] as String? ?? 'GET').toUpperCase(),
      path: row['path'] as String? ?? '/',
      effect: ApiEffect.fromWireName(row['effect'] as String?),
      summary: row['summary'] as String? ?? '',
      params: params,
      bodySchema: body,
      tag: row['tag'] as String? ?? '',
      enabled: row['enabled'] != 0,
      createdAt: DateTime.tryParse(row['created_at'] as String? ?? '') ??
          DateTime.now(),
      updatedAt: DateTime.tryParse(row['updated_at'] as String? ?? '') ??
          DateTime.now(),
    );
  }

  /// One line for listings: `send_invoice (write): POST /invoices/{id}/send
  /// - Email an invoice to the customer`.
  Map<String, Object?> toAgentSummary() => {
        'operation': name,
        'effect': effect.wireName,
        'call_with': effect.toolName,
        'request': '$method $path',
        if (summary.isNotEmpty) 'summary': summary,
      };

  /// Everything the agent needs to call it.
  Map<String, Object?> toAgentDetail() => {
        ...toAgentSummary(),
        if (params.isNotEmpty)
          'params': [for (final param in params) param.toJson()],
        if (bodySchema != null) 'body_schema': bodySchema,
      };
}

/// A connection or operation slug: lower-case letters, digits, underscores,
/// starting with a letter. What the agent types has to be unambiguous.
String apiSlug(String text) {
  final slug = text
      .trim()
      .replaceAllMapped(
          RegExp(r'([a-z0-9])([A-Z])'), (m) => '${m[1]}_${m[2]}')
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9]+'), '_')
      .replaceAll(RegExp(r'_+'), '_')
      .replaceAll(RegExp(r'^_|_$'), '');
  if (slug.isEmpty) return '';
  return RegExp(r'^[a-z]').hasMatch(slug) ? slug : 'op_$slug';
}

bool isValidApiSlug(String text) =>
    RegExp(r'^[a-z][a-z0-9_]{0,63}$').hasMatch(text);
