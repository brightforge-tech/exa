import 'dart:convert';

import 'package:yaml/yaml.dart';

import '../../data/models/api_connection.dart';

class OpenApiImportException implements Exception {
  const OpenApiImportException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// What an imported spec yields: its operations, and what it says about
/// itself (so the connection form can be filled in for the user).
class OpenApiImport {
  const OpenApiImport({
    required this.operations,
    this.title = '',
    this.description = '',
    this.suggestedBaseUrl,
    this.skipped = 0,
  });

  /// Drafts: `id` and `connectionId` are empty until the repository stores
  /// them.
  final List<ApiOperation> operations;
  final String title;
  final String description;
  final String? suggestedBaseUrl;

  /// Operations the importer could not use (cookie auth, multipart upload).
  final int skipped;
}

/// Reads an OpenAPI 3.x or Swagger 2.0 document (JSON or YAML) into
/// operations Exa can call.
///
/// Most ERPs, CRMs and accounting systems publish one, and it is the only
/// practical way to give Exa "all the endpoints": nobody types in two
/// hundred operations by hand. Only local `$ref`s are followed, and schemas
/// are trimmed to what helps the model fill in a request - field names,
/// types, enums, required lists, short descriptions - because the schema is
/// sent to the model on every look-up.
class OpenApiImporter {
  const OpenApiImporter();

  /// How deep a body schema is expanded. Invoice -> lines -> product is
  /// three; past that the model is better served by the field names alone.
  static const maxSchemaDepth = 4;

  static const _methods = ['get', 'post', 'put', 'patch', 'delete'];

  OpenApiImport parse(String source) {
    final document = _decode(source);
    final isV3 = document['openapi'] is String;
    final isV2 = '${document['swagger'] ?? ''}'.startsWith('2');
    if (!isV3 && !isV2) {
      throw const OpenApiImportException(
          'This does not look like an OpenAPI (3.x) or Swagger (2.0) '
          'document - it has neither an "openapi" nor a "swagger" field.');
    }
    final paths = document['paths'];
    if (paths is! Map || paths.isEmpty) {
      throw const OpenApiImportException('The document lists no paths.');
    }

    final info = document['info'] is Map ? document['info'] as Map : const {};
    final operations = <ApiOperation>[];
    final usedNames = <String>{};
    var skipped = 0;
    final now = DateTime.now();

    for (final pathEntry in paths.entries) {
      final path = '${pathEntry.key}';
      final item = pathEntry.value;
      if (item is! Map) continue;
      final shared = item['parameters'] is List
          ? item['parameters'] as List
          : const [];
      for (final method in _methods) {
        final op = item[method];
        if (op is! Map) continue;
        if (op['deprecated'] == true) {
          skipped++;
          continue;
        }

        final params = <ApiParam>[];
        Map<String, Object?>? body;
        final seen = <String>{};
        for (final raw in [...op['parameters'] is List
            ? op['parameters'] as List
            : const [], ...shared]) {
          final param = _resolve(document, raw);
          if (param is! Map) continue;
          final name = '${param['name'] ?? ''}';
          final location = '${param['in'] ?? ''}';
          if (name.isEmpty || !seen.add('$location:$name')) continue;
          if (location == 'body') {
            body = _schema(document, param['schema'], 0);
            continue;
          }
          if (location == 'formData' || location == 'cookie') continue;
          final schema = isV3
              ? _resolve(document, param['schema']) as Map? ?? const {}
              : param;
          params.add(ApiParam(
            name: name,
            location: ApiParamLocation.fromWireName(location),
            type: '${schema['type'] ?? 'string'}',
            required: param['required'] == true || location == 'path',
            description: _clip('${param['description'] ?? ''}', 160),
            enumValues: (schema['enum'] as List?)
                    ?.map((value) => '$value')
                    .toList() ??
                const [],
          ));
        }

        if (isV3 && op['requestBody'] != null) {
          final requestBody = _resolve(document, op['requestBody']);
          final content = requestBody is Map ? requestBody['content'] : null;
          if (content is Map) {
            Object? json;
            for (final entry in content.entries) {
              if ('${entry.key}'.contains('json')) {
                json = entry.value;
                break;
              }
            }
            if (json is Map) {
              body = _schema(document, json['schema'], 0) ??
                  {'type': 'object'};
            } else if (content.isNotEmpty) {
              // Multipart uploads and form posts are not something the agent
              // can produce; leaving them out is better than a call that
              // always fails.
              skipped++;
              continue;
            }
          }
        }

        var name = apiSlug('${op['operationId'] ?? ''}');
        if (name.isEmpty) name = apiSlug('${method}_$path');
        if (name.length > 64) name = name.substring(0, 64);
        var unique = name;
        for (var n = 2; !usedNames.add(unique); n++) {
          unique = '${name.length > 60 ? name.substring(0, 60) : name}_$n';
        }

        final tags = op['tags'];
        operations.add(ApiOperation(
          id: '',
          connectionId: '',
          name: unique,
          method: method.toUpperCase(),
          path: path,
          effect: ApiEffect.forMethod(method),
          summary: _clip(
              '${op['summary'] ?? _firstSentence('${op['description'] ?? ''}')}',
              200),
          params: params,
          bodySchema: body,
          tag: tags is List && tags.isNotEmpty ? '${tags.first}' : '',
          createdAt: now,
          updatedAt: now,
        ));
      }
    }

    if (operations.isEmpty) {
      throw const OpenApiImportException(
          'No usable operations were found in the document.');
    }
    return OpenApiImport(
      operations: operations,
      title: '${info['title'] ?? ''}'.trim(),
      description: _clip(_firstSentence('${info['description'] ?? ''}'), 300),
      suggestedBaseUrl: _baseUrl(document, isV3),
      skipped: skipped,
    );
  }

  static Map<String, Object?> _decode(String source) {
    final text = source.trim();
    if (text.isEmpty) {
      throw const OpenApiImportException('The document is empty.');
    }
    Object? decoded;
    try {
      decoded = text.startsWith('{') ? jsonDecode(text) : _plain(loadYaml(text));
    } catch (error) {
      throw OpenApiImportException(
          'The document could not be read as JSON or YAML: $error');
    }
    if (decoded is! Map) {
      throw const OpenApiImportException(
          'The document must be a JSON or YAML object.');
    }
    return decoded.cast<String, Object?>();
  }

  /// YAML maps and lists as plain Dart ones.
  static Object? _plain(Object? yaml) {
    if (yaml is YamlMap) {
      return {for (final e in yaml.entries) '${e.key}': _plain(e.value)};
    }
    if (yaml is YamlList) return [for (final v in yaml) _plain(v)];
    return yaml;
  }

  /// Follows a local `$ref` (`#/components/schemas/Invoice`). Remote refs
  /// are left unresolved: fetching other documents is out of scope.
  static Object? _resolve(Map<String, Object?> document, Object? node,
      [int hops = 0]) {
    if (node is! Map || node[r'$ref'] is! String || hops > 10) return node;
    final ref = node[r'$ref'] as String;
    if (!ref.startsWith('#/')) return const <String, Object?>{};
    Object? current = document;
    for (final part in ref.substring(2).split('/')) {
      final key = part.replaceAll('~1', '/').replaceAll('~0', '~');
      if (current is! Map) return const <String, Object?>{};
      current = current[key];
    }
    return _resolve(document, current, hops + 1);
  }

  /// A trimmed copy of a schema, `$ref`s expanded to [maxSchemaDepth].
  static Map<String, Object?>? _schema(
      Map<String, Object?> document, Object? node, int depth) {
    final schema = _resolve(document, node);
    if (schema is! Map) return null;
    final out = <String, Object?>{};
    final allOf = schema['allOf'];
    if (allOf is List) {
      // Merge allOf into one object: the common "Base + extras" pattern.
      final properties = <String, Object?>{};
      final required = <String>{};
      for (final part in allOf) {
        final merged = _schema(document, part, depth);
        if (merged == null) continue;
        if (merged['properties'] is Map) {
          properties.addAll((merged['properties'] as Map).cast());
        }
        required.addAll(
            (merged['required'] as List?)?.whereType<String>() ?? const []);
      }
      out['type'] = 'object';
      if (properties.isNotEmpty) out['properties'] = properties;
      if (required.isNotEmpty) out['required'] = required.toList();
      return out;
    }
    for (final key in ['type', 'format', 'enum', 'required']) {
      if (schema[key] != null) out[key] = schema[key];
    }
    final description = '${schema['description'] ?? ''}';
    if (description.isNotEmpty) out['description'] = _clip(description, 120);
    if (depth >= maxSchemaDepth) return out;
    if (schema['properties'] is Map) {
      out['type'] ??= 'object';
      out['properties'] = {
        for (final entry in (schema['properties'] as Map).entries)
          if ((_resolve(document, entry.value) as Map?)?['readOnly'] != true)
            '${entry.key}':
                _schema(document, entry.value, depth + 1) ?? const {},
      };
    }
    if (schema['items'] != null) {
      out['items'] = _schema(document, schema['items'], depth + 1);
    }
    final oneOf = schema['oneOf'] ?? schema['anyOf'];
    if (oneOf is List && oneOf.isNotEmpty) {
      return _schema(document, oneOf.first, depth) ?? out;
    }
    return out;
  }

  static String? _baseUrl(Map<String, Object?> document, bool isV3) {
    if (isV3) {
      final servers = document['servers'];
      if (servers is List && servers.isNotEmpty && servers.first is Map) {
        final url = '${(servers.first as Map)['url'] ?? ''}';
        return url.startsWith('http') ? url : null;
      }
      return null;
    }
    final host = document['host'];
    if (host is! String || host.isEmpty) return null;
    final schemes = document['schemes'];
    final scheme = schemes is List && schemes.contains('https')
        ? 'https'
        : schemes is List && schemes.isNotEmpty
            ? '${schemes.first}'
            : 'https';
    return '$scheme://$host${document['basePath'] ?? ''}';
  }

  static String _firstSentence(String text) {
    final clean = text.trim().replaceAll(RegExp(r'\s+'), ' ');
    final stop = clean.indexOf(RegExp(r'[.!?](\s|$)'));
    return stop > 0 ? clean.substring(0, stop + 1) : clean;
  }

  static String _clip(String text, int max) {
    final clean = text.trim().replaceAll(RegExp(r'\s+'), ' ');
    return clean.length > max ? '${clean.substring(0, max - 1)}…' : clean;
  }
}
