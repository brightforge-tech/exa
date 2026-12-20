import 'dart:async';

import '../../data/database/app_database.dart';
import '../../data/repositories/agent_activity_repository.dart';
import '../../services/ai_client/ai_client.dart';

/// Runs background model work so that it gets out of the way the moment the
/// user starts talking to Exa.
///
/// The AI server answers one request at a time. Checking for a conversation
/// before starting is not enough: a thinking pass that began a second
/// earlier held the server for 26 seconds while the user's question waited
/// behind it. Here the work's requests are cancelled, mid-answer, as soon as
/// any isolate (chat, overlay, a "Hey Exa" session) takes an interactive
/// claim - the request in flight throws [AiCancelledException], which the
/// caller treats as "try again at the next idle moment".
Future<T> yieldingToConversation<T>(
  AppDatabase database,
  Future<T> Function() body, {
  Duration every = const Duration(seconds: 1),
}) async {
  final token = AiCancelToken.child(AiCancelToken.current);
  final activity = AgentActivityRepository(database);
  var checking = false;
  final timer = Timer.periodic(every, (_) async {
    if (checking || token.isCancelled) return;
    checking = true;
    try {
      final claims = await activity.liveClaims();
      if (claims.any((c) => c.surface == ActivitySurface.interactive)) {
        token.cancel();
      }
    } catch (_) {
      // A failed check leaves the work running, as before.
    } finally {
      checking = false;
    }
  });
  try {
    return await AiCancelToken.run(token, body);
  } finally {
    timer.cancel();
  }
}
