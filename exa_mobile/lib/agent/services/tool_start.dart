import 'dart:async';

/// Tells whoever started a turn which tool is running, as it starts.
///
/// Carried in a [Zone], like `AiCancelToken`: the listener belongs to the
/// caller of a whole turn, while tools run several layers down - the agent
/// loop, a saved skill, the direct schedule read. `ToolRegistry.execute`
/// sends the signal, and every tool goes through it, so a new tool or a new
/// way of running one is covered without being wired up. It is sent only
/// once the call has passed its approval and permission checks: a refused
/// action is never announced as under way.
class ToolStart {
  const ToolStart._();

  static const _zoneKey = #exaToolStart;

  /// Runs [body], calling [onStart] with the name of each tool it starts.
  static Future<T> run<T>(
    void Function(String toolName) onStart,
    Future<T> Function() body,
  ) =>
      runZoned(body, zoneValues: {_zoneKey: onStart});

  /// Never throws: telling the user about a tool must not stop it.
  static void notify(String toolName) {
    final listener = Zone.current[_zoneKey];
    if (listener is! void Function(String)) return;
    try {
      listener(toolName);
    } catch (_) {
      // Only an announcement.
    }
  }
}
