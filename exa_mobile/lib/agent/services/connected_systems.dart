import '../../data/models/api_connection.dart';
import '../../data/repositories/api_connection_repository.dart';

/// The business systems the user connected, so a turn knows they exist.
///
/// The same lesson as [UserFeatureCatalog]: "send invoice 42 to the
/// customer" means nothing to a turn that does not know an ERP is
/// connected - it reads as an email to write. The connection names and
/// what they are for go in the per-turn context, and a request that names
/// one (or the things it holds - invoices, quotes) gets the API tools
/// whatever the router chose.
class ConnectedSystemsCatalog {
  const ConnectedSystemsCatalog(this.systems);

  static const empty = ConnectedSystemsCatalog([]);

  final List<({ApiConnection connection, int operations, List<String> groups})>
      systems;

  bool get isEmpty => systems.isEmpty;

  /// What the agent needs to call a connected system.
  static const apiTools = {
    'list_api_operations',
    'query_api',
    'send_api_request',
    'delete_api_record',
  };

  /// Never throws: a catalogue that cannot be read is a turn without it.
  static Future<ConnectedSystemsCatalog> load(
      ApiConnectionRepository repository) async {
    try {
      final connections = await repository.listConnections(enabledOnly: true);
      if (connections.isEmpty) return empty;
      return ConnectedSystemsCatalog([
        for (final connection in connections)
          await () async {
            final operations = await repository.listOperations(connection.id,
                enabledOnly: true);
            final groups = <String>{
              for (final op in operations)
                if (op.tag.isNotEmpty) op.tag,
            }.take(12).toList();
            return (
              connection: connection,
              operations: operations.length,
              groups: groups,
            );
          }(),
      ]);
    } catch (_) {
      return empty;
    }
  }

  /// Whether [request] is about a connected system: it names one, or a
  /// group of its operations ("invoices", "quotes").
  bool isMentionedIn(String request) {
    if (systems.isEmpty) return false;
    final text = ' ${request.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), ' ')} ';
    for (final system in systems) {
      final names = {
        system.connection.name.replaceAll('_', ' '),
        system.connection.title.toLowerCase(),
        for (final group in system.groups) group.toLowerCase(),
      };
      for (final name in names) {
        final clean = name.replaceAll(RegExp(r'[^a-z0-9]+'), ' ').trim();
        if (clean.length < 2) continue;
        final singular = clean.endsWith('s') && clean.length > 3
            ? clean.substring(0, clean.length - 1)
            : clean;
        if (text.contains(' $clean ') || text.contains(' $singular ')) {
          return true;
        }
      }
    }
    return false;
  }

  /// The block placed in the turn context. Empty when nothing is connected.
  String describe() {
    if (systems.isEmpty) return '';
    final buffer = StringBuffer()
      ..writeln("Business systems connected to Exa (the user's own - use "
          'these, not email or notes, for anything they hold):');
    for (final system in systems) {
      final c = system.connection;
      buffer.writeln('- ${c.title} (connection "${c.name}"'
          '${c.description.isEmpty ? '' : ': ${c.description}'}; '
          '${system.operations} operations'
          '${system.groups.isEmpty ? '' : ' - ${system.groups.join(', ')}'})');
    }
    buffer.writeln('Find operations with list_api_operations; read with '
        'query_api; create, change or send with send_api_request; delete '
        'with delete_api_record.');
    return buffer.toString().trim();
  }
}
