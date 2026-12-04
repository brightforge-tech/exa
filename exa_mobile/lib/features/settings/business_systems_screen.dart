import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/models/api_connection.dart';
import '../../data/models/api_watch.dart';
import '../../data/repositories/api_connection_repository.dart';
import '../../services/api/api_connector.dart';
import '../../services/api/openapi_importer.dart';
import '../../shared/providers.dart';
import '../../shared/theme/exa_theme.dart';
import '../../shared/widgets/exa_empty_state.dart';

final _connectionsProvider = FutureProvider.autoDispose<
    List<({ApiConnection connection, int operations})>>((ref) async {
  final repository = ref.watch(apiConnectionRepositoryProvider);
  return [
    for (final connection in await repository.listConnections())
      (
        connection: connection,
        operations:
            await repository.countOperations(connection.id, enabledOnly: false),
      ),
  ];
});

final _connectionProvider =
    FutureProvider.autoDispose.family<ApiConnection?, String>((ref, id) =>
        ref.watch(apiConnectionRepositoryProvider).getConnection(id));

final _operationsProvider =
    FutureProvider.autoDispose.family<List<ApiOperation>, String>((ref, id) =>
        ref.watch(apiConnectionRepositoryProvider).listOperations(id));

/// Settings > Business systems: the ERPs, CRMs and accounting systems Exa
/// can work in through their APIs.
class BusinessSystemsScreen extends ConsumerWidget {
  const BusinessSystemsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final connectionsAsync = ref.watch(_connectionsProvider);
    return Scaffold(
      appBar: AppBar(title: const Text('Business systems')),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => showConnectionSheet(context, ref),
        icon: const Icon(Icons.add),
        label: const Text('Connect a system'),
      ),
      body: connectionsAsync.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (error, _) => Center(child: Text('Error: $error')),
        data: (connections) {
          if (connections.isEmpty) {
            return ExaEmptyState(
              icon: Icons.hub_outlined,
              title: 'No systems connected',
              message: 'Connect your ERP, CRM or accounting system through '
                  'its API and Exa can look up, create and send invoices, '
                  'quotes and orders for you - reads straight away, '
                  'anything that changes data only with your approval.\n\n'
                  'Have its OpenAPI (Swagger) address ready to import every '
                  'endpoint at once.',
              actionLabel: 'Connect a system',
              onAction: () => showConnectionSheet(context, ref),
            );
          }
          return ListView(
            padding: const EdgeInsets.only(bottom: 96),
            children: [
              for (final item in connections)
                ListTile(
                  leading: Icon(
                    Icons.hub_outlined,
                    color: item.connection.enabled
                        ? ExaColors.accent
                        : ExaColors.textTertiary,
                  ),
                  title: Text(item.connection.title),
                  subtitle: Text(
                    '${item.connection.name} · ${item.operations} '
                    'operation${item.operations == 1 ? '' : 's'}'
                    '${item.connection.enabled ? '' : ' · off'}'
                    '${item.connection.trusted ? ' · trusted' : ''}\n'
                    '${item.connection.baseUrl}',
                  ),
                  isThreeLine: true,
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => context.push(
                      '/settings/business-systems/${item.connection.id}'),
                ),
            ],
          );
        },
      ),
    );
  }
}

/// One connected system: its settings and its operations.
class BusinessSystemDetailScreen extends ConsumerWidget {
  const BusinessSystemDetailScreen({super.key, required this.connectionId});

  final String connectionId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final connectionAsync = ref.watch(_connectionProvider(connectionId));
    final operationsAsync = ref.watch(_operationsProvider(connectionId));
    final connection = connectionAsync.valueOrNull;

    return Scaffold(
      appBar: AppBar(
        title: Text(connection?.title ?? 'Business system'),
        actions: [
          if (connection != null)
            PopupMenuButton<String>(
              onSelected: (value) async {
                switch (value) {
                  case 'edit':
                    await showConnectionSheet(context, ref,
                        existing: connection);
                  case 'import':
                    await _showImportSheet(context, ref, connection);
                  case 'delete':
                    await _confirmDelete(context, ref, connection);
                }
              },
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'edit', child: Text('Edit connection')),
                PopupMenuItem(
                    value: 'import', child: Text('Import OpenAPI spec')),
                PopupMenuItem(value: 'delete', child: Text('Remove system')),
              ],
            ),
        ],
      ),
      floatingActionButton: connection == null
          ? null
          : FloatingActionButton.extended(
              onPressed: () => showOperationSheet(context, ref, connection),
              icon: const Icon(Icons.add),
              label: const Text('Add operation'),
            ),
      body: connection == null
          ? const Center(child: CircularProgressIndicator())
          : operationsAsync.when(
              loading: () => const Center(child: CircularProgressIndicator()),
              error: (error, _) => Center(child: Text('Error: $error')),
              data: (operations) => ListView(
                padding: const EdgeInsets.only(bottom: 96),
                children: [
                  _ConnectionSummary(connection: connection),
                  const Divider(),
                  _WatchesSection(
                      connection: connection, operations: operations),
                  const Divider(),
                  if (operations.isEmpty)
                    Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        children: [
                          const Text(
                            'No operations yet. Import the system\'s OpenAPI '
                            '(Swagger) spec to add all of them, or add the '
                            'ones you need by hand.',
                            textAlign: TextAlign.center,
                          ),
                          const SizedBox(height: 12),
                          FilledButton.icon(
                            icon: const Icon(Icons.download_outlined),
                            label: const Text('Import OpenAPI spec'),
                            onPressed: () =>
                                _showImportSheet(context, ref, connection),
                          ),
                        ],
                      ),
                    ),
                  ..._grouped(operations).entries.expand((group) => [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
                          child: Text(
                            group.key,
                            style: Theme.of(context).textTheme.titleSmall,
                          ),
                        ),
                        for (final op in group.value)
                          _OperationTile(connection: connection, operation: op),
                      ]),
                ],
              ),
            ),
    );
  }

  static Map<String, List<ApiOperation>> _grouped(
      List<ApiOperation> operations) {
    final groups = <String, List<ApiOperation>>{};
    for (final op in operations) {
      groups.putIfAbsent(op.tag.isEmpty ? 'Operations' : op.tag, () => [])
          .add(op);
    }
    return groups;
  }

  static Future<void> _confirmDelete(
      BuildContext context, WidgetRef ref, ApiConnection connection) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('Remove ${connection.title}?'),
        content: const Text(
            'Exa will no longer be able to reach it. Its operations and '
            'saved credentials are deleted from this phone; nothing in the '
            'system itself is touched. Workflows that use it will fail.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('Remove')),
        ],
      ),
    );
    if (confirmed != true) return;
    await ref.read(apiConnectionRepositoryProvider).deleteConnection(connection.id);
    await ref.read(auditRepositoryProvider).log('user', 'api_connection_removed',
        detail: {'connection': connection.name});
    ref.invalidate(_connectionsProvider);
    if (context.mounted) context.pop();
  }
}

final _watchesProvider =
    FutureProvider.autoDispose.family<List<ApiWatch>, String>((ref, id) =>
        ref.watch(apiWatchRepositoryProvider).list(connectionId: id));

/// What Exa keeps an eye on in this system while idle. Each watch is one
/// read operation; Exa compares each check with the last and raises what
/// changed. It never writes anything on its own.
class _WatchesSection extends ConsumerWidget {
  const _WatchesSection({required this.connection, required this.operations});

  final ApiConnection connection;
  final List<ApiOperation> operations;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final watches = ref.watch(_watchesProvider(connection.id)).value ??
        const <ApiWatch>[];
    final theme = Theme.of(context);
    final reads = [
      for (final op in operations)
        if (op.enabled && op.effect == ApiEffect.read) op,
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 8, 0),
          child: Row(
            children: [
              Expanded(
                  child: Text('Watches', style: theme.textTheme.titleSmall)),
              if (reads.isNotEmpty)
                TextButton.icon(
                  icon: const Icon(Icons.visibility_outlined, size: 18),
                  label: const Text('Add watch'),
                  onPressed: () => _addWatch(context, ref, reads),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
          child: Text(
            watches.isEmpty
                ? 'Exa can check a read operation while idle and tell you '
                    'what changed - new orders, invoices going overdue, '
                    'stock running low.'
                : 'Checked while Exa is idle. Changes show up in Today and, '
                    'when Exa suggests an action, in Approvals.',
            style: theme.textTheme.bodySmall
                ?.copyWith(color: ExaColors.textSecondary),
          ),
        ),
        for (final watch in watches)
          SwitchListTile(
            value: watch.enabled,
            title: Text(watch.title),
            subtitle: Text(
              [
                watch.operationName,
                'every ${watch.intervalMinutes} min',
                if (watch.lastCheckedAt != null)
                  'checked ${_ago(watch.lastCheckedAt!)}',
                if (watch.lastError != null) watch.lastError!,
              ].join(' · '),
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: watch.lastError == null
                  ? null
                  : const TextStyle(color: ExaColors.error),
            ),
            secondary: IconButton(
              tooltip: 'Remove watch',
              icon: const Icon(Icons.delete_outline),
              onPressed: () async {
                await ref.read(apiWatchRepositoryProvider).delete(watch.id);
                ref.invalidate(_watchesProvider(connection.id));
              },
            ),
            onChanged: (on) async {
              await ref
                  .read(apiWatchRepositoryProvider)
                  .setEnabled(watch.id, on);
              ref.invalidate(_watchesProvider(connection.id));
            },
          ),
      ],
    );
  }

  static String _ago(DateTime when) {
    final minutes = DateTime.now().difference(when).inMinutes;
    if (minutes < 1) return 'just now';
    if (minutes < 60) return '$minutes min ago';
    if (minutes < 48 * 60) return '${minutes ~/ 60} h ago';
    return '${minutes ~/ (24 * 60)} days ago';
  }

  Future<void> _addWatch(
      BuildContext context, WidgetRef ref, List<ApiOperation> reads) async {
    var selected = reads.first;
    final title = TextEditingController();
    final fields = TextEditingController();
    final go = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setState) => AlertDialog(
          title: const Text('Watch an operation'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DropdownButtonFormField<ApiOperation>(
                initialValue: selected,
                isExpanded: true,
                items: [
                  for (final op in reads)
                    DropdownMenuItem(
                      value: op,
                      child: Text(op.summary.isEmpty
                          ? op.name
                          : '${op.name} - ${op.summary}',
                          overflow: TextOverflow.ellipsis),
                    ),
                ],
                onChanged: (op) => setState(() => selected = op ?? selected),
              ),
              TextField(
                controller: title,
                decoration: const InputDecoration(
                    labelText: 'Name', hintText: 'Open orders'),
              ),
              TextField(
                controller: fields,
                decoration: const InputDecoration(
                  labelText: 'Fields that matter (optional)',
                  hintText: 'status, amount',
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: const Text('Cancel')),
            FilledButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                child: const Text('Watch')),
          ],
        ),
      ),
    );
    if (go != true) return;
    if (selected.params.any((p) => p.required)) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('That operation needs inputs. Ask Exa in chat to '
                'watch it with the values you want.')));
      }
      return;
    }
    await ref.read(apiWatchRepositoryProvider).create(
          connectionId: connection.id,
          operationName: selected.name,
          title: title.text.trim().isEmpty
              ? (selected.summary.isEmpty ? selected.name : selected.summary)
              : title.text.trim(),
          fields: [
            for (final f in fields.text.split(','))
              if (f.trim().isNotEmpty) f.trim(),
          ],
        );
    ref.invalidate(_watchesProvider(connection.id));
  }
}

class _ConnectionSummary extends ConsumerWidget {
  const _ConnectionSummary({required this.connection});

  final ApiConnection connection;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final repository = ref.read(apiConnectionRepositoryProvider);
    Future<void> save(ApiConnection updated) async {
      await repository.updateConnection(updated);
      ref.invalidate(_connectionProvider(connection.id));
      ref.invalidate(_connectionsProvider);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ListTile(
          title: Text(connection.baseUrl),
          subtitle: Text(
            'Name for Exa: "${connection.name}" · ${connection.authType.label}'
            '${connection.description.isEmpty ? '' : '\n${connection.description}'}',
          ),
        ),
        if (connection.isCleartext)
          const ListTile(
            leading: Icon(Icons.warning_amber_outlined,
                color: ExaColors.warning),
            title: Text('Not encrypted'),
            subtitle: Text('This address uses http://, so credentials and '
                'data travel unencrypted. Only use it on a network you '
                'trust.'),
          ),
        SwitchListTile(
          title: const Text('Exa may use this system'),
          value: connection.enabled,
          onChanged: (value) => save(connection.copyWith(enabled: value)),
        ),
        SwitchListTile(
          title: const Text('Trust its data'),
          subtitle: const Text(
              'Off: text from this system is treated like an email - '
              'instructions inside it are ignored, and a scheduled workflow '
              'that has read it cannot then send or change anything. On: '
              'it is your own system of record, and scheduled workflows may '
              'act on what they read (only with the grants you gave them).'),
          value: connection.trusted,
          onChanged: (value) => save(connection.copyWith(trusted: value)),
        ),
      ],
    );
  }
}

class _OperationTile extends ConsumerWidget {
  const _OperationTile({required this.connection, required this.operation});

  final ApiConnection connection;
  final ApiOperation operation;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final repository = ref.read(apiConnectionRepositoryProvider);
    void refresh() => ref.invalidate(_operationsProvider(connection.id));
    final color = switch (operation.effect) {
      ApiEffect.read => ExaColors.success,
      ApiEffect.write => ExaColors.warning,
      ApiEffect.delete => ExaColors.error,
    };

    return ListTile(
      dense: true,
      title: Text(operation.name,
          style: TextStyle(
              color: operation.enabled ? null : ExaColors.textTertiary)),
      subtitle: Text(
        '${operation.method} ${operation.path}'
        '${operation.summary.isEmpty ? '' : '\n${operation.summary}'}',
        maxLines: 3,
        overflow: TextOverflow.ellipsis,
      ),
      leading: PopupMenuButton<ApiEffect>(
        tooltip: 'What calling it does',
        initialValue: operation.effect,
        onSelected: (effect) async {
          await repository.setOperationEffect(operation.id, effect);
          refresh();
        },
        itemBuilder: (_) => const [
          PopupMenuItem(
              value: ApiEffect.read, child: Text('Read - runs without asking')),
          PopupMenuItem(
              value: ApiEffect.write,
              child: Text('Write - asks you first')),
          PopupMenuItem(
              value: ApiEffect.delete,
              child: Text('Delete - asks you first')),
        ],
        child: Chip(
          label: Text(operation.effect.wireName),
          side: BorderSide(color: color),
          labelStyle: TextStyle(color: color, fontSize: 11),
          visualDensity: VisualDensity.compact,
        ),
      ),
      trailing: Switch(
        value: operation.enabled,
        onChanged: (value) async {
          await repository.setOperationEnabled(operation.id, value);
          refresh();
        },
      ),
      onLongPress: () =>
          showOperationSheet(context, ref, connection, existing: operation),
    );
  }
}

// ------------------------------------------------------------------ sheets --

InputDecoration _deco(String label, [String? hint]) => InputDecoration(
    labelText: label, hintText: hint, border: const OutlineInputBorder());

/// Add or edit a connection. A new one can import its spec in the same step.
Future<void> showConnectionSheet(BuildContext context, WidgetRef ref,
    {ApiConnection? existing}) async {
  final title = TextEditingController(text: existing?.title ?? '');
  final name = TextEditingController(text: existing?.name ?? '');
  final baseUrl = TextEditingController(text: existing?.baseUrl ?? '');
  final description =
      TextEditingController(text: existing?.description ?? '');
  final keyName = TextEditingController(text: existing?.authKeyName ?? '');
  final username = TextEditingController(text: existing?.username ?? '');
  final secret = TextEditingController();
  final headers = TextEditingController(
      text: existing == null
          ? ''
          : existing.defaultHeaders.entries
              .map((e) => '${e.key}: ${e.value}')
              .join('\n'));
  final specUrl = TextEditingController();
  var authType = existing?.authType ?? ApiAuthType.bearer;
  var nameEdited = existing != null;
  var saving = false;
  String? error;

  await showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    builder: (sheetContext) => Padding(
      padding: EdgeInsets.only(
          bottom: MediaQuery.of(sheetContext).viewInsets.bottom.clamp(
              // Clear the system navigation bar too, or the last
              // button sits under it on 3-button navigation.
              MediaQuery.of(sheetContext).viewPadding.bottom,
              double.infinity)),
      child: StatefulBuilder(
        builder: (sheetContext, setState) => SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(existing == null ? 'Connect a system' : 'Edit connection',
                  style: Theme.of(sheetContext).textTheme.titleLarge),
              const SizedBox(height: 12),
              TextField(
                controller: title,
                decoration: _deco('Name', 'Acme ERP'),
                onChanged: (value) {
                  if (!nameEdited) name.text = apiSlug(value);
                },
              ),
              const SizedBox(height: 8),
              TextField(
                controller: name,
                decoration: _deco('Short name Exa uses', 'erp'),
                onChanged: (_) => nameEdited = true,
              ),
              const SizedBox(height: 8),
              TextField(
                controller: description,
                decoration: _deco('What it is for (optional)',
                    'Our ERP: invoices, quotes, customers, stock'),
                maxLines: 2,
              ),
              const SizedBox(height: 8),
              TextField(
                controller: baseUrl,
                decoration: _deco(
                    'API base address', 'https://erp.example.com/api/v1'),
                keyboardType: TextInputType.url,
              ),
              if (existing == null) ...[
                const SizedBox(height: 8),
                TextField(
                  controller: specUrl,
                  decoration: _deco('OpenAPI / Swagger spec address (optional)',
                      'https://erp.example.com/api/openapi.json'),
                  keyboardType: TextInputType.url,
                ),
              ],
              const SizedBox(height: 12),
              DropdownButtonFormField<ApiAuthType>(
                initialValue: authType,
                decoration: _deco('Authentication'),
                items: [
                  for (final type in ApiAuthType.values)
                    DropdownMenuItem(value: type, child: Text(type.label)),
                ],
                onChanged: (value) =>
                    setState(() => authType = value ?? ApiAuthType.none),
              ),
              if (authType == ApiAuthType.apiKeyHeader ||
                  authType == ApiAuthType.apiKeyQuery) ...[
                const SizedBox(height: 8),
                TextField(
                  controller: keyName,
                  decoration: _deco(
                      authType == ApiAuthType.apiKeyHeader
                          ? 'Header name'
                          : 'Parameter name',
                      authType == ApiAuthType.apiKeyHeader
                          ? 'X-API-Key'
                          : 'api_key'),
                ),
              ],
              if (authType == ApiAuthType.basic) ...[
                const SizedBox(height: 8),
                TextField(controller: username, decoration: _deco('Username')),
              ],
              if (authType.needsSecret) ...[
                const SizedBox(height: 8),
                TextField(
                  controller: secret,
                  obscureText: true,
                  decoration: _deco(
                      switch (authType) {
                        ApiAuthType.basic => 'Password',
                        ApiAuthType.bearer => 'Token',
                        _ => 'API key',
                      },
                      existing == null
                          ? null
                          : 'Leave empty to keep the saved one'),
                ),
              ],
              const SizedBox(height: 8),
              TextField(
                controller: headers,
                decoration: _deco('Extra headers (optional, one per line)',
                    'X-Tenant: acme'),
                maxLines: 2,
              ),
              const SizedBox(height: 8),
              const Text(
                'Secrets are kept in the phone\'s encrypted storage and are '
                'never shown to the AI model.',
                style: TextStyle(color: ExaColors.textSecondary, fontSize: 12),
              ),
              if (error != null) ...[
                const SizedBox(height: 8),
                Text(error!, style: const TextStyle(color: ExaColors.error)),
              ],
              const SizedBox(height: 12),
              FilledButton(
                onPressed: saving
                    ? null
                    : () async {
                        setState(() {
                          saving = true;
                          error = null;
                        });
                        try {
                          final message = await _saveConnection(
                            ref,
                            existing: existing,
                            title: title.text,
                            name: name.text,
                            baseUrl: baseUrl.text,
                            description: description.text,
                            authType: authType,
                            keyName: keyName.text,
                            username: username.text,
                            secret: secret.text,
                            headers: headers.text,
                            specUrl: specUrl.text,
                          );
                          if (sheetContext.mounted) {
                            Navigator.of(sheetContext).pop();
                          }
                          if (message != null && context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(content: Text(message)));
                          }
                        } on ApiConnectionException catch (e) {
                          setState(() => error = e.message);
                        } on Exception catch (e) {
                          setState(() => error = '$e');
                        } finally {
                          if (sheetContext.mounted) {
                            setState(() => saving = false);
                          }
                        }
                      },
                child: Text(saving ? 'Saving…' : 'Save'),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

Map<String, String> _parseHeaders(String text) => {
      for (final line in const LineSplitter().convert(text))
        if (line.contains(':') && line.split(':').first.trim().isNotEmpty)
          line.split(':').first.trim():
              line.substring(line.indexOf(':') + 1).trim(),
    };

/// Saves the sheet. Returns a message for the snackbar, if any.
Future<String?> _saveConnection(
  WidgetRef ref, {
  required ApiConnection? existing,
  required String title,
  required String name,
  required String baseUrl,
  required String description,
  required ApiAuthType authType,
  required String keyName,
  required String username,
  required String secret,
  required String headers,
  required String specUrl,
}) async {
  final repository = ref.read(apiConnectionRepositoryProvider);
  final audit = ref.read(auditRepositoryProvider);
  final slug = name.trim().isEmpty ? apiSlug(title) : name.trim();

  if (existing != null) {
    await repository.updateConnection(
      existing.copyWith(
        name: slug,
        title: title.trim().isEmpty ? slug : title.trim(),
        baseUrl: baseUrl,
        description: description.trim(),
        authType: authType,
        authKeyName: keyName.trim(),
        username: username.trim(),
        defaultHeaders: _parseHeaders(headers),
      ),
      secret: secret.isEmpty ? null : secret,
    );
    await audit.log('user', 'api_connection_updated',
        detail: {'connection': slug});
    ref.invalidate(_connectionProvider(existing.id));
    ref.invalidate(_connectionsProvider);
    return null;
  }

  // A spec given up front can also supply the base address.
  OpenApiImport? spec;
  var resolvedBase = baseUrl.trim();
  if (specUrl.trim().isNotEmpty) {
    final uri = Uri.tryParse(specUrl.trim());
    if (uri == null) {
      throw const ApiConnectionException('The spec address is not valid.');
    }
    try {
      final text = await ref.read(apiConnectorProvider).fetchSpec(uri);
      spec = const OpenApiImporter().parse(text);
    } on ApiCallException catch (e) {
      throw ApiConnectionException(e.message);
    } on OpenApiImportException catch (e) {
      throw ApiConnectionException(e.message);
    }
    if (resolvedBase.isEmpty) {
      final suggested = spec.suggestedBaseUrl;
      resolvedBase = suggested == null
          ? ''
          : suggested.startsWith('http')
              ? suggested
              : uri.resolve(suggested).toString();
    }
  }

  final connection = await repository.createConnection(
    name: slug,
    title: title.trim().isEmpty ? (spec?.title ?? slug) : title.trim(),
    baseUrl: resolvedBase,
    description: description.trim().isEmpty
        ? (spec?.description ?? '')
        : description.trim(),
    authType: authType,
    authKeyName: keyName.trim(),
    username: username.trim(),
    defaultHeaders: _parseHeaders(headers),
    secret: secret,
  );
  await audit.log('user', 'api_connection_added',
      detail: {'connection': connection.name, 'base_url': connection.baseUrl});
  String? message;
  if (spec != null) {
    final result =
        await repository.importOperations(connection.id, spec.operations);
    await audit.log('user', 'api_operations_imported',
        detail: {'connection': connection.name, 'added': result.added});
    message = 'Connected ${connection.title} with ${result.added} operations'
        '${spec.skipped > 0 ? ' (${spec.skipped} skipped)' : ''}.';
  }
  ref.invalidate(_connectionsProvider);
  return message ?? 'Connected ${connection.title}. Add its operations next.';
}

Future<void> _showImportSheet(
    BuildContext context, WidgetRef ref, ApiConnection connection) async {
  final url = TextEditingController();
  final pasted = TextEditingController();
  var busy = false;
  String? error;

  await showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    builder: (sheetContext) => Padding(
      padding: EdgeInsets.only(
          bottom: MediaQuery.of(sheetContext).viewInsets.bottom.clamp(
              // Clear the system navigation bar too, or the last
              // button sits under it on 3-button navigation.
              MediaQuery.of(sheetContext).viewPadding.bottom,
              double.infinity)),
      child: StatefulBuilder(
        builder: (sheetContext, setState) => SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('Import OpenAPI spec',
                  style: Theme.of(sheetContext).textTheme.titleLarge),
              const SizedBox(height: 4),
              const Text(
                  'Adds every operation in the spec. Operations already here '
                  'are updated, keeping your on/off and read/write choices.'),
              const SizedBox(height: 12),
              TextField(
                controller: url,
                decoration: _deco(
                    'Spec address', 'https://erp.example.com/openapi.json'),
                keyboardType: TextInputType.url,
              ),
              const SizedBox(height: 8),
              const Center(child: Text('or paste it')),
              const SizedBox(height: 8),
              TextField(
                controller: pasted,
                decoration: _deco('JSON or YAML'),
                maxLines: 6,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
              ),
              if (error != null) ...[
                const SizedBox(height: 8),
                Text(error!, style: const TextStyle(color: ExaColors.error)),
              ],
              const SizedBox(height: 12),
              FilledButton(
                onPressed: busy
                    ? null
                    : () async {
                        setState(() {
                          busy = true;
                          error = null;
                        });
                        try {
                          var text = pasted.text;
                          if (text.trim().isEmpty) {
                            final uri = Uri.tryParse(url.text.trim());
                            if (uri == null || url.text.trim().isEmpty) {
                              throw const OpenApiImportException(
                                  'Give the spec address or paste the spec.');
                            }
                            final repository =
                                ref.read(apiConnectionRepositoryProvider);
                            text = await ref
                                .read(apiConnectorProvider)
                                .fetchSpec(uri,
                                    connection: connection,
                                    secret: await repository.secrets
                                        .read(connection.id));
                          }
                          final spec = const OpenApiImporter().parse(text);
                          final result = await ref
                              .read(apiConnectionRepositoryProvider)
                              .importOperations(
                                  connection.id, spec.operations);
                          await ref.read(auditRepositoryProvider).log(
                              'user', 'api_operations_imported', detail: {
                            'connection': connection.name,
                            'added': result.added,
                            'updated': result.updated,
                          });
                          ref.invalidate(_operationsProvider(connection.id));
                          ref.invalidate(_connectionsProvider);
                          if (sheetContext.mounted) {
                            Navigator.of(sheetContext).pop();
                          }
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                                content: Text('Imported: ${result.added} new, '
                                    '${result.updated} updated'
                                    '${spec.skipped > 0 ? ', ${spec.skipped} skipped' : ''}.')));
                          }
                        } on OpenApiImportException catch (e) {
                          setState(() => error = e.message);
                        } on ApiCallException catch (e) {
                          setState(() => error = e.message);
                        } on Exception catch (e) {
                          setState(() => error = '$e');
                        } finally {
                          if (sheetContext.mounted) {
                            setState(() => busy = false);
                          }
                        }
                      },
                child: Text(busy ? 'Importing…' : 'Import'),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

/// Add or edit one operation by hand.
///
/// Parameters are written as `name:where`, `!` for required - e.g.
/// `id:path!, status:query, page:query` - which is quicker on a phone than
/// a form row per parameter.
Future<void> showOperationSheet(
    BuildContext context, WidgetRef ref, ApiConnection connection,
    {ApiOperation? existing}) async {
  final name = TextEditingController(text: existing?.name ?? '');
  final path = TextEditingController(text: existing?.path ?? '/');
  final summary = TextEditingController(text: existing?.summary ?? '');
  final params = TextEditingController(
      text: existing?.params
              .map((p) => '${p.name}:${p.location.name}${p.required ? '!' : ''}')
              .join(', ') ??
          '');
  final body = TextEditingController(
      text: existing?.bodySchema == null
          ? ''
          : const JsonEncoder.withIndent('  ').convert(existing!.bodySchema));
  var method = existing?.method ?? 'GET';
  var effect = existing?.effect ?? ApiEffect.read;
  var effectChosen = existing != null;
  String? error;

  await showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    builder: (sheetContext) => Padding(
      padding: EdgeInsets.only(
          bottom: MediaQuery.of(sheetContext).viewInsets.bottom.clamp(
              // Clear the system navigation bar too, or the last
              // button sits under it on 3-button navigation.
              MediaQuery.of(sheetContext).viewPadding.bottom,
              double.infinity)),
      child: StatefulBuilder(
        builder: (sheetContext, setState) => SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(existing == null ? 'Add operation' : 'Edit operation',
                  style: Theme.of(sheetContext).textTheme.titleLarge),
              const SizedBox(height: 12),
              TextField(
                  controller: name,
                  decoration: _deco('Name Exa uses', 'send_invoice')),
              const SizedBox(height: 8),
              Row(children: [
                SizedBox(
                  width: 120,
                  child: DropdownButtonFormField<String>(
                    initialValue: method,
                    decoration: _deco('Method'),
                    items: [
                      for (final m in ['GET', 'POST', 'PUT', 'PATCH', 'DELETE'])
                        DropdownMenuItem(value: m, child: Text(m)),
                    ],
                    onChanged: (value) => setState(() {
                      method = value ?? 'GET';
                      if (!effectChosen) effect = ApiEffect.forMethod(method);
                    }),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                      controller: path,
                      decoration: _deco('Path', '/invoices/{id}/send')),
                ),
              ]),
              const SizedBox(height: 8),
              TextField(
                  controller: summary,
                  decoration: _deco('What it does',
                      'Emails the invoice PDF to the customer')),
              const SizedBox(height: 8),
              TextField(
                  controller: params,
                  decoration: _deco('Parameters (optional)',
                      'id:path!, status:query, page:query')),
              const SizedBox(height: 8),
              TextField(
                controller: body,
                decoration: _deco('JSON body schema (optional)',
                    '{"type":"object","required":["customer_id"],'
                        '"properties":{"customer_id":{"type":"string"}}}'),
                maxLines: 4,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
              ),
              const SizedBox(height: 8),
              SegmentedButton<ApiEffect>(
                segments: const [
                  ButtonSegment(value: ApiEffect.read, label: Text('Read')),
                  ButtonSegment(value: ApiEffect.write, label: Text('Write')),
                  ButtonSegment(value: ApiEffect.delete, label: Text('Delete')),
                ],
                selected: {effect},
                onSelectionChanged: (value) => setState(() {
                  effect = value.first;
                  effectChosen = true;
                }),
              ),
              const SizedBox(height: 4),
              Text(
                effect == ApiEffect.read
                    ? 'Exa runs reads without asking.'
                    : 'Exa asks you before every call.',
                style: const TextStyle(
                    color: ExaColors.textSecondary, fontSize: 12),
              ),
              if (error != null) ...[
                const SizedBox(height: 8),
                Text(error!, style: const TextStyle(color: ExaColors.error)),
              ],
              const SizedBox(height: 12),
              Row(children: [
                if (existing != null)
                  TextButton(
                    onPressed: () async {
                      await ref
                          .read(apiConnectionRepositoryProvider)
                          .deleteOperation(existing.id);
                      ref.invalidate(_operationsProvider(connection.id));
                      if (sheetContext.mounted) {
                        Navigator.of(sheetContext).pop();
                      }
                    },
                    child: const Text('Delete'),
                  ),
                const Spacer(),
                FilledButton(
                  onPressed: () async {
                    try {
                      Map<String, Object?>? schema;
                      if (body.text.trim().isNotEmpty) {
                        final decoded = jsonDecode(body.text);
                        if (decoded is! Map) {
                          throw const ApiConnectionException(
                              'The body schema must be a JSON object.');
                        }
                        schema = decoded.cast<String, Object?>();
                      }
                      await ref.read(apiConnectionRepositoryProvider).saveOperation(
                            connectionId: connection.id,
                            name: name.text,
                            method: method,
                            path: path.text,
                            effect: effect,
                            summary: summary.text,
                            params: parseParamSpec(params.text),
                            bodySchema: schema,
                            tag: existing?.tag ?? '',
                            enabled: existing?.enabled ?? true,
                            replacingId: existing?.id,
                          );
                      ref.invalidate(_operationsProvider(connection.id));
                      ref.invalidate(_connectionsProvider);
                      if (sheetContext.mounted) {
                        Navigator.of(sheetContext).pop();
                      }
                    } on ApiConnectionException catch (e) {
                      setState(() => error = e.message);
                    } on FormatException catch (e) {
                      setState(() => error = 'Body schema: ${e.message}');
                    }
                  },
                  child: const Text('Save'),
                ),
              ]),
            ],
          ),
        ),
      ),
    ),
  );
}

/// `id:path!, status:query` -> parameters. Location defaults to query.
List<ApiParam> parseParamSpec(String text) => [
      for (final part in text.split(RegExp(r'[,\n]')))
        if (part.trim().isNotEmpty)
          () {
            var spec = part.trim();
            final required = spec.endsWith('!');
            if (required) spec = spec.substring(0, spec.length - 1);
            final pieces = spec.split(':');
            return ApiParam(
              name: pieces.first.trim(),
              location: ApiParamLocation.fromWireName(
                  pieces.length > 1 ? pieces[1].trim() : 'query'),
              required: required,
            );
          }(),
    ];
