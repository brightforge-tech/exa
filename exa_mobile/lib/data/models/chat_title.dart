/// The name of a chat, recovered from the notification title a chat app
/// posts it under.
///
/// That title is the conversation key (see the notification listener), and
/// for a busy group it is not the chat's name. WhatsApp writes "SPA
/// Management Group (35 messages): Yazid SPA" - the unread count and the
/// latest sender - and Teams "DevOps, HR and IT: Duane Belmar". Both change
/// with every message. Used raw, every message made a new chat, every
/// re-post of the shade's last few messages landed in it as new messages
/// (the content hash includes the chat), and the digest read and filed
/// messages it had already handled: one group became eight chats of the
/// same seven messages in nine minutes on 2026-12-04, and tasks the user had
/// finished came back.
///
/// Kept in step with `ChatTitle.kt` in the Android listener: the reply
/// action is cached under the listener's key and looked up under this one,
/// so the two must agree on every title.
class ChatTitle {
  const ChatTitle._();

  /// "(35 messages)", "(2 new messages)".
  static final _count = RegExp(
    r'\s*\(\d+\s+(?:new\s+)?messages?\)',
    caseSensitive: false,
  );

  /// The chat's own name in [title].
  ///
  /// * An unread count is dropped, and with it everything after a colon
  ///   that follows it: in "Group (35 messages): Sender" that is only ever
  ///   the sender.
  /// * In a group, a trailing ": Name" is dropped when Name is one of
  ///   [senders] - the people whose messages the notification carries. A
  ///   name not among them is left alone, so a group really called
  ///   "Team: Ops" keeps its name.
  static String clean(
    String title, {
    bool isGroup = false,
    Iterable<String?> senders = const [],
  }) {
    final original = title.trim();
    var name = original;
    final count = _count.firstMatch(name);
    if (count != null) {
      final rest = name.substring(count.end);
      name = '${name.substring(0, count.start)}'
              '${rest.trimLeft().startsWith(':') ? '' : rest}'
          .trim();
    }
    if (isGroup) {
      final colon = name.lastIndexOf(': ');
      if (colon > 0) {
        final suffix = name.substring(colon + 2).trim().toLowerCase();
        final known = {
          for (final sender in senders)
            if (sender != null && sender.trim().isNotEmpty)
              sender.trim().toLowerCase(),
        };
        if (suffix.isNotEmpty && known.contains(suffix)) {
          name = name.substring(0, colon).trim();
        }
      }
    }
    return name.isEmpty ? original : name;
  }

  /// The conversation key for a cleaned name: the name, lower-cased, which
  /// is what live capture and chat exports have always used.
  static String keyFor(String name) => name.toLowerCase();
}
