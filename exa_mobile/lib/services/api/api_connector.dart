import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../../data/models/api_connection.dart';

class ApiCallException implements Exception {
  const ApiCallException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// What came back from a connected system, reduced to what the agent needs.
class ApiCallResult {
  const ApiCallResult({
    required this.statusCode,
    required this.body,
    this.truncated = false,
    this.contentType = '',
  });

  final int statusCode;

  /// Decoded JSON when the response was JSON, otherwise text.
  final Object? body;
  final bool truncated;
  final String contentType;

  bool get ok => statusCode >= 200 && statusCode < 300;
}

/// A fully built request - kept separate from sending so it can be checked
/// (and tested) without a network.
class ApiRequestPlan {
  const ApiRequestPlan({
    required this.method,
    required this.uri,
    required this.headers,
    this.body,
  });

  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final String? body;
}

/// Calls operations on connected business systems.
///
/// The agent supplies only an operation name, its parameters and a body;
/// the address, method and credentials come from the stored connection.
/// That is the point of the design: the model cannot reach an arbitrary
/// URL, cannot change the method, and never sees a secret.
class ApiConnector {
  ApiConnector({http.Client? httpClient})
      : _http = httpClient ?? http.Client();

  final http.Client _http;

  static const timeout = Duration(seconds: 30);

  /// The most response bytes read from one call.
  static const maxResponseBytes = 2000000;

  /// The most response text one call keeps - a safety ceiling, not the
  /// budget. What the model is shown is sized to its context window later
  /// (`ToolResultBudget.fit`, 15% of the window per result), so a 64k
  /// model sees twice what a 32k one does. This only stops a 2MB response
  /// from being carried, stored and re-measured whole; it is set at what
  /// the largest window's share could use.
  static const maxResultChars = 100000;

  /// Headers the agent may never set through a parameter: they carry
  /// identity, and identity is the connection's business.
  static const _reservedHeaders = {
    'authorization',
    'cookie',
    'host',
    'proxy-authorization',
    'content-length',
  };

  /// Checks [params] and [body] against [operation] and builds the request.
  /// Throws [ApiCallException] with a message written for the model: a
  /// rejected call is how it learns the operation's shape.
  ApiRequestPlan plan({
    required ApiConnection connection,
    required ApiOperation operation,
    required Map<String, Object?> params,
    Object? body,
    String? secret,
  }) {
    final declared = {for (final p in operation.params) p.name: p};
    final unknown = params.keys.where((k) => !declared.containsKey(k)).toList();
    if (unknown.isNotEmpty) {
      throw ApiCallException(
        "'${operation.name}' has no parameter(s) ${unknown.join(', ')}. "
        'Its parameters are: '
        '${declared.isEmpty ? '(none)' : declared.keys.join(', ')}'
        '${operation.takesBody ? '; everything else goes in "body"' : ''}.',
      );
    }
    final missing = [
      for (final p in operation.params)
        if (p.required && _isBlank(params[p.name])) p.name,
    ];
    // A path parameter is required whatever the spec says: without it the
    // request goes to a different resource.
    for (final match
        in RegExp(r'\{([^}/]+)\}').allMatches(operation.path)) {
      final name = match.group(1)!;
      if (_isBlank(params[name]) && !missing.contains(name)) missing.add(name);
    }
    if (missing.isNotEmpty) {
      throw ApiCallException(
          "'${operation.name}' needs ${missing.join(', ')}.");
    }
    for (final p in operation.params) {
      final value = params[p.name];
      if (value != null &&
          p.enumValues.isNotEmpty &&
          !p.enumValues.contains('$value')) {
        throw ApiCallException(
            "'${p.name}' must be one of: ${p.enumValues.join(', ')}.");
      }
    }
    if (body != null && !operation.takesBody) {
      throw ApiCallException(
          "'${operation.name}' does not take a body. Put values in "
          '"params" instead.');
    }
    if (operation.takesBody) {
      final requiredFields =
          (operation.bodySchema?['required'] as List?)?.whereType<String>() ??
              const <String>[];
      final missingFields = [
        for (final field in requiredFields)
          if (body is! Map || _isBlank(body[field])) field,
      ];
      if (missingFields.isNotEmpty) {
        throw ApiCallException(
            "The body for '${operation.name}' needs: "
            '${missingFields.join(', ')}.');
      }
    }

    // Path: every {name} replaced by its encoded value - a value cannot add
    // a segment, so it cannot climb out of the operation's path.
    final path = operation.path.replaceAllMapped(
      RegExp(r'\{([^}/]+)\}'),
      (m) => Uri.encodeComponent('${params[m.group(1)!]}'),
    );
    final base = Uri.parse(connection.baseUrl);
    final query = <String, List<String>>{};
    final headers = <String, String>{
      'accept': 'application/json',
      ...connection.defaultHeaders,
    };
    for (final p in operation.params) {
      final value = params[p.name];
      if (value == null) continue;
      switch (p.location) {
        case ApiParamLocation.path:
          break;
        case ApiParamLocation.query:
          query[p.name] = value is List
              ? [for (final item in value) '$item']
              : ['$value'];
        case ApiParamLocation.header:
          if (_reservedHeaders.contains(p.name.toLowerCase())) continue;
          headers[p.name] = '$value';
      }
    }

    switch (connection.authType) {
      case ApiAuthType.none:
        break;
      case ApiAuthType.bearer:
        headers['authorization'] = 'Bearer ${_needSecret(secret, connection)}';
      case ApiAuthType.apiKeyHeader:
        headers[connection.authKeyName.isEmpty
                ? 'X-API-Key'
                : connection.authKeyName] =
            _needSecret(secret, connection);
      case ApiAuthType.apiKeyQuery:
        query[connection.authKeyName.isEmpty
            ? 'api_key'
            : connection.authKeyName] = [_needSecret(secret, connection)];
      case ApiAuthType.basic:
        headers['authorization'] = 'Basic '
            '${base64Encode(utf8.encode('${connection.username}:'
                '${_needSecret(secret, connection)}'))}';
    }

    String? encodedBody;
    if (body != null) {
      encodedBody = jsonEncode(body);
      headers['content-type'] = 'application/json';
    }

    final basePath = base.path.replaceAll(RegExp(r'/+$'), '');
    final uri = base.replace(
      path: '$basePath$path',
      queryParameters: query.isEmpty ? null : query,
    );
    return ApiRequestPlan(
      method: operation.method,
      uri: uri,
      headers: headers,
      body: encodedBody,
    );
  }

  /// Plans and sends one call. Network failures and timeouts become
  /// [ApiCallException]s; an HTTP error status is a normal result, because
  /// "invoice 42 not found" is an answer the agent can act on.
  Future<ApiCallResult> call({
    required ApiConnection connection,
    required ApiOperation operation,
    Map<String, Object?> params = const {},
    Object? body,
    String? secret,
    bool fitForModel = true,
  }) async {
    final request = plan(
      connection: connection,
      operation: operation,
      params: params,
      body: body,
      secret: secret,
    );
    final http.StreamedResponse response;
    try {
      final outgoing = http.Request(request.method, request.uri)
        ..headers.addAll(request.headers)
        ..followRedirects = false;
      if (request.body != null) outgoing.body = request.body!;
      response = await _http.send(outgoing).timeout(timeout);
    } on TimeoutException {
      throw ApiCallException(
          '${connection.title} did not answer within '
          '${timeout.inSeconds} seconds.');
    } catch (error) {
      throw ApiCallException(
          'Could not reach ${connection.title}: ${_short(error)}');
    }

    // Read at most maxResponseBytes; the rest is dropped, not buffered.
    final bytes = <int>[];
    var cut = false;
    try {
      await for (final chunk in response.stream.timeout(timeout)) {
        final room = maxResponseBytes - bytes.length;
        if (chunk.length > room) {
          bytes.addAll(chunk.take(room));
          cut = true;
          break;
        }
        bytes.addAll(chunk);
      }
    } on TimeoutException {
      throw ApiCallException(
          '${connection.title} stopped sending its answer.');
    }
    final text = utf8.decode(bytes, allowMalformed: true);
    final contentType = response.headers['content-type'] ?? '';
    // [fitForModel] false is for code that reads the whole answer itself (a
    // watch diffing every record): the byte cap still applies, the
    // character budget meant for a model's context does not.
    final (decoded, truncated) = fitForModel
        ? _shrink(text, contentType, cut)
        : _decodeWhole(text, contentType, cut);
    return ApiCallResult(
      statusCode: response.statusCode,
      body: decoded,
      truncated: truncated || cut,
      contentType: contentType,
    );
  }

  /// Downloads an OpenAPI document. Tried without credentials first - most
  /// specs are public - and, if refused, again with [connection]'s, since
  /// some systems only serve the spec to an authenticated client.
  Future<String> fetchSpec(Uri url,
      {ApiConnection? connection, String? secret}) async {
    if (!(url.scheme == 'https' || url.scheme == 'http') || url.host.isEmpty) {
      throw const ApiCallException('The spec address must start with https://');
    }
    Future<http.Response> get(Uri target, Map<String, String> headers) async {
      try {
        return await _http
            .get(target, headers: {
              'accept': 'application/json, application/yaml, text/yaml, */*',
              ...headers,
            })
            .timeout(timeout);
      } on TimeoutException {
        throw const ApiCallException('The spec did not download in time.');
      } catch (error) {
        throw ApiCallException('Could not download the spec: ${_short(error)}');
      }
    }

    var response = await get(url, const {});
    if ((response.statusCode == 401 || response.statusCode == 403) &&
        connection != null &&
        connection.authType.needsSecret) {
      final authed = plan(
        connection: connection,
        operation: ApiOperation(
          id: '',
          connectionId: connection.id,
          name: 'spec',
          method: 'GET',
          path: '/',
          effect: ApiEffect.read,
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ),
        params: const {},
        secret: secret,
      );
      final target = connection.authType == ApiAuthType.apiKeyQuery
          ? url.replace(queryParameters: {
              ...url.queryParameters,
              ...authed.uri.queryParameters,
            })
          : url;
      response = await get(target, {
        for (final entry in authed.headers.entries)
          if (entry.key != 'accept') entry.key: entry.value,
      });
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw ApiCallException(
          'The spec address answered ${response.statusCode}.');
    }
    if (response.bodyBytes.length > 10 * maxResponseBytes) {
      throw const ApiCallException('The spec is too large to import.');
    }
    return utf8.decode(response.bodyBytes, allowMalformed: true);
  }

  /// Decodes JSON and trims it to [maxResultChars], keeping its shape: a
  /// list keeps its first items, an object keeps its keys and trims its
  /// largest list. Text is clipped.
  static (Object?, bool) _decodeWhole(
      String text, String contentType, bool cut) {
    if (text.trim().isEmpty) return (null, cut);
    if (!cut) {
      try {
        return (jsonDecode(text), false);
      } catch (_) {}
    }
    return (text, cut);
  }

  static (Object?, bool) _shrink(String text, String contentType, bool cut) {
    if (text.trim().isEmpty) return (null, false);
    Object? json;
    final looksJson = contentType.contains('json') ||
        RegExp(r'^\s*[\[{]').hasMatch(text);
    if (looksJson && !cut) {
      try {
        json = jsonDecode(text);
      } catch (_) {}
    }
    if (json == null) {
      return text.length > maxResultChars
          ? (text.substring(0, maxResultChars), true)
          : (text, false);
    }
    if (jsonEncode(json).length <= maxResultChars) return (json, false);
    return (_trimJson(json), true);
  }

  static Object? _trimJson(Object? json) {
    if (json is List) return _trimList(json);
    if (json is Map) {
      final map = json.cast<String, Object?>();
      String? biggest;
      var size = -1;
      map.forEach((key, value) {
        if (value is List) {
          final length = jsonEncode(value).length;
          if (length > size) {
            size = length;
            biggest = key;
          }
        }
      });
      if (biggest != null) {
        final rest = jsonEncode({...map}..remove(biggest)).length;
        final trimmed = {
          ...map,
          biggest!: _trimList(map[biggest] as List,
              budget: maxResultChars - rest),
        };
        if (jsonEncode(trimmed).length <= maxResultChars + 200) return trimmed;
      }
      final text = jsonEncode(map);
      return text.substring(0, maxResultChars);
    }
    return json;
  }

  static List<Object?> _trimList(List<Object?> list,
      {int budget = maxResultChars}) {
    final kept = <Object?>[];
    var used = 2;
    for (final item in list) {
      final size = jsonEncode(item).length + 1;
      if (used + size > budget) break;
      kept.add(item);
      used += size;
    }
    return kept;
  }

  static bool _isBlank(Object? value) =>
      value == null || (value is String && value.trim().isEmpty);

  static String _needSecret(String? secret, ApiConnection connection) {
    if (secret == null || secret.isEmpty) {
      throw ApiCallException(
          '${connection.title} has no credentials saved. The user can add '
          'them in Settings > Business systems.');
    }
    return secret;
  }

  static String _short(Object error) {
    final text = error.toString();
    return text.length > 200 ? '${text.substring(0, 200)}…' : text;
  }
}
