import '../../data/models/api_connection.dart';
import '../../data/repositories/api_connection_repository.dart';
import '../../data/secure_storage.dart';
import '../../services/api/api_connector.dart';
import 'agent_tool.dart';

/// Tools for the user's connected business systems (an ERP, a CRM, an
/// accounting or stock system).
///
/// The operations themselves are data - imported from the system's OpenAPI
/// spec or added by hand in Settings > Business systems - so they are not
/// tools of their own. A registry with one tool per endpoint would put
/// hundreds of schemas in front of the model and outgrow every small
/// context window. Instead there are four fixed tools: one to look
/// operations up, and one per *effect* to call them. Splitting the callers
/// by effect is what lets the existing gates work unchanged: `query_api` is
/// a read, `send_api_request` is outbound and asks first, and
/// `delete_api_record` is destructive and asks first - and each refuses an
/// operation of any other effect, so the classification the gate sees is
/// always true of the call.
class ApiTools {
  ApiTools({required this.connections, required this.connector});

  final ApiConnectionRepository connections;
  final ApiConnector connector;

  /// The most operations one listing returns. A big ERP spec has hundreds;
  /// past this the agent filters with `search`.
  static const maxListed = 60;

  /// Whether calls to [connection] return content Exa should treat as its
  /// user's own trusted data. Unknown connections are untrusted.
  Future<bool> isTrusted(Object? connection) async {
    if (connection is! String || connection.trim().isEmpty) return false;
    try {
      return (await connections.getConnectionByName(connection))?.trusted ??
          false;
    } catch (_) {
      return false;
    }
  }

  static const _callSchemaProperties = <String, Object?>{
    'connection': {
      'type': 'string',
      'description': 'The connected system, e.g. "erp".',
    },
    'operation': {
      'type': 'string',
      'description': 'The operation name from list_api_operations.',
    },
    'params': {
      'type': 'object',
      'description':
          'Path, query and header parameters by name, e.g. {"id": "INV-42"} '
          'or {"status": "overdue", "page": 1}.',
    },
    'body': {
      'description':
          'The JSON request body, for operations that take one (follow '
          'its body_schema).',
    },
  };

  List<AgentTool> build() => [
        AgentTool(
          name: 'list_api_operations',
          description:
              "Lists the user's connected business systems (ERP, CRM, "
              'accounting, stock) and what you can do in them. With no '
              'arguments: the systems. With a connection: its operations '
              '(name, effect, request, summary) - narrow with search, e.g. '
              '"invoice". With a connection and an operation: its full '
              'parameters and body schema. Always look an operation up '
              'before calling it for the first time in a conversation.',
          permission: 'integrations.read',
          inputSchema: const {
            'type': 'object',
            'properties': {
              'connection': {'type': 'string'},
              'operation': {'type': 'string'},
              'search': {
                'type': 'string',
                'description':
                    'Words to filter operations by (name, summary, path, '
                    'group), e.g. "quote".',
              },
            },
            'required': <String>[],
          },
          execute: _list,
        ),
        AgentTool(
          name: 'query_api',
          description:
              'Reads from a connected business system by running one of its '
              'read operations: find invoices, look up a customer, check a '
              'quote or stock level. Runs without asking the user. For '
              'operations that create, change or send something use '
              'send_api_request; for deletes use delete_api_record.',
          permission: 'integrations.read',
          inputSchema: const {
            'type': 'object',
            'properties': _callSchemaProperties,
            'required': ['connection', 'operation'],
          },
          execute: (input) => _call(ApiEffect.read, input),
        ),
        AgentTool(
          name: 'send_api_request',
          description:
              'Creates, changes or sends something in a connected business '
              'system by running one of its write operations: create an '
              'invoice or quote, update an order, email an invoice to the '
              'customer, convert a quote. The user approves each call, so '
              'fill in everything first (look up ids with query_api) and '
              'make one call per action. Report what the system answered '
              '(the new number or id).',
          permission: 'integrations.write',
          requiresConfirmation: true,
          inputSchema: const {
            'type': 'object',
            'properties': _callSchemaProperties,
            'required': ['connection', 'operation'],
          },
          execute: (input) => _call(ApiEffect.write, input),
        ),
        AgentTool(
          name: 'delete_api_record',
          description:
              'Deletes or voids something in a connected business system by '
              'running one of its delete operations. The user approves each '
              'call. Only when the user asked for that record to go.',
          permission: 'integrations.write',
          requiresConfirmation: true,
          inputSchema: const {
            'type': 'object',
            'properties': _callSchemaProperties,
            'required': ['connection', 'operation'],
          },
          execute: (input) => _call(ApiEffect.delete, input),
        ),
      ];

  // --------------------------------------------------------------- list --

  Future<ToolResult> _list(Map<String, Object?> input) async {
    final connectionName = _text(input['connection']);
    final operationName = _text(input['operation']);
    final search = _text(input['search']).toLowerCase();

    if (connectionName.isEmpty) {
      final all = await connections.listConnections(enabledOnly: true);
      if (all.isEmpty) {
        return const ToolResult.ok({
          'count': 0,
          'connections': <Object?>[],
          'note': 'No business systems are connected. The user can add one '
              '(an ERP, CRM or accounting API) in Settings > Business '
              'systems.',
        });
      }
      return ToolResult.ok({
        'count': all.length,
        'connections': [
          for (final c in all)
            c.toAgentJson(operationCount: await connections.countOperations(c.id)),
        ],
        'next': 'Call again with a connection to see its operations.',
      });
    }

    final connection = await _findConnection(connectionName);
    if (connection == null) return _noConnection(connectionName);

    if (operationName.isNotEmpty) {
      final operation =
          await connections.getOperation(connection.id, operationName);
      if (operation == null || !operation.enabled) {
        return _noOperation(connection, operationName);
      }
      return ToolResult.ok({
        'connection': connection.name,
        ...operation.toAgentDetail(),
      });
    }

    final operations =
        await connections.listOperations(connection.id, enabledOnly: true);
    final words =
        search.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();
    final matching = [
      for (final op in operations)
        if (words.every((word) =>
            '${op.name} ${op.summary} ${op.path} ${op.tag}'
                .toLowerCase()
                .contains(word)))
          op,
    ];
    return ToolResult.ok({
      ...connection.toAgentJson(),
      'count': matching.length,
      'operations': [
        for (final op in matching.take(maxListed))
          {...op.toAgentSummary(), if (op.tag.isNotEmpty) 'group': op.tag},
      ],
      if (matching.length > maxListed)
        'note': 'Only the first $maxListed are shown. Narrow with search.',
      if (matching.isEmpty && words.isNotEmpty)
        'note': 'Nothing matched "$search". Try another word, or list '
            'without search.',
    });
  }

  // --------------------------------------------------------------- call --

  Future<ToolResult> _call(ApiEffect effect, Map<String, Object?> input) async {
    final connectionName = _text(input['connection']);
    final operationName = _text(input['operation']);
    final connection = await _findConnection(connectionName);
    if (connection == null) return _noConnection(connectionName);
    final operation =
        await connections.getOperation(connection.id, operationName);
    if (operation == null || !operation.enabled) {
      return _noOperation(connection, operationName);
    }
    if (operation.effect != effect) {
      return ToolResult.fail(
        "'${operation.name}' is a ${operation.effect.wireName} operation. "
        'Call it with ${operation.effect.toolName}, not '
        '${effect.toolName}.',
      );
    }

    final rawParams = input['params'];
    if (rawParams != null && rawParams is! Map) {
      return const ToolResult.fail('"params" must be an object.');
    }
    final params = rawParams is Map
        ? rawParams.map((key, value) => MapEntry('$key', value as Object?))
        : <String, Object?>{};

    String? secret;
    if (connection.authType.needsSecret) {
      try {
        secret = await connections.secrets.read(connection.id);
      } on CredentialsUnreadable {
        return ToolResult.fail(
            'The saved credentials for ${connection.title} could not be '
            'decrypted (this happens after a reinstall or restore). Ask the '
            'user to re-enter them in Settings > Business systems.');
      }
    }

    try {
      final result = await connector.call(
        connection: connection,
        operation: operation,
        params: params,
        body: input['body'],
        secret: secret,
      );
      if (!result.ok) {
        return ToolResult.fail(
          '${connection.title} answered ${result.statusCode} to '
          '${operation.name}${_detail(result.body)}. '
          '${_statusHint(result.statusCode)}',
        );
      }
      return ToolResult.ok({
        'connection': connection.name,
        'operation': operation.name,
        'status': result.statusCode,
        'result': result.body,
        if (result.truncated)
          'note': 'The answer was longer than shown. Use the operation\'s '
              'paging or filter parameters for the rest.',
      });
    } on ApiCallException catch (e) {
      return ToolResult.fail(e.message);
    }
  }

  // ------------------------------------------------------------ helpers --

  Future<ApiConnection?> _findConnection(String name) async {
    if (name.isEmpty) return null;
    final connection = await connections.getConnectionByName(name);
    return connection != null && connection.enabled ? connection : null;
  }

  Future<ToolResult> _noConnection(String name) async {
    final names = [
      for (final c in await connections.listConnections(enabledOnly: true))
        c.name,
    ];
    return ToolResult.fail(names.isEmpty
        ? 'No business systems are connected. The user can add one in '
            'Settings > Business systems.'
        : 'There is no connected system "$name". Connected: '
            '${names.join(', ')}.');
  }

  static ToolResult _noOperation(ApiConnection connection, String name) =>
      ToolResult.fail(
        '${connection.title} has no enabled operation "$name". Find the '
        'right one with list_api_operations (connection "${connection.name}", '
        'search by keyword).',
      );

  static String _text(Object? value) =>
      value is String ? value.trim().toLowerCase() : '';

  static String _detail(Object? body) {
    if (body == null) return '';
    final text = '$body'.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (text.isEmpty) return '';
    return ': ${text.length > 600 ? '${text.substring(0, 600)}…' : text}';
  }

  static String _statusHint(int status) => switch (status) {
        400 || 422 => 'Fix the request using the message above (check the '
            "operation's parameters and body_schema) and try once more.",
        401 || 403 => 'The saved credentials were refused or lack access. '
            'Tell the user; they can update them in Settings > Business '
            'systems. Do not retry.',
        404 => 'That record or address does not exist. Check the id.',
        409 => 'It conflicts with the current state (already sent, already '
            'exists). Look it up before trying anything else.',
        429 => 'The system is rate-limiting. Do not retry now.',
        >= 500 => 'The system had an error of its own. Do not retry now; '
            'tell the user.',
        _ => '',
      };
}
