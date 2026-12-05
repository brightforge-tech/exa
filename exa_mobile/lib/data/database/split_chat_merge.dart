import 'package:sqflite/sqflite.dart';

import '../models/chat_title.dart';
import '../models/inbound_message.dart';

/// Puts captured messages that were filed under a notification title back
/// into the chat they belong to, and drops the copies that split created.
///
/// Before [ChatTitle], a busy group's unread count and latest sender were
/// part of its key, so "SPA Management Group (34 messages): Yazid SPA" and
/// "(35 messages)" were two chats holding the same messages, each copy
/// undigested. Here every notification-captured chat is renamed to its
/// cleaned name, each message's content hash is recomputed for that name
/// (the hash includes the chat), and a message whose hash is already taken
/// is the same message again: it is removed, after handing its "digested"
/// and "referenced" marks and any media to the copy that stays. The oldest
/// copy stays, so what the digest already handled stays handled.
class SplitChatMerge {
  const SplitChatMerge._();

  static Future<({int renamed, int merged})> run(DatabaseExecutor db) async {
    // A table this pass cannot read whole has nothing it should change.
    final columns = {
      for (final row in await db.rawQuery('PRAGMA table_info(inbound_messages)'))
        row['name'] as String,
    };
    const needed = {
      'id', 'channel', 'conversation_id', 'conversation_title', 'is_group',
      'sender', 'sent_at', 'body', 'source', 'external_id', 'digested',
      'referenced', 'created_at',
    };
    if (!columns.containsAll(needed)) return (renamed: 0, merged: 0);
    final chats = await db.rawQuery('''
      SELECT channel, conversation_id,
             MAX(conversation_title) AS title, MAX(is_group) AS is_group
      FROM inbound_messages
      WHERE source = ?
      GROUP BY channel, conversation_id
    ''', [MessageSource.notification]);

    var renamed = 0;
    var merged = 0;
    for (final chat in chats) {
      final channel = chat['channel'] as String;
      final conversationId = chat['conversation_id'] as String;
      final title = (chat['title'] as String?) ?? conversationId;
      final isGroup = (chat['is_group'] as int? ?? 0) == 1;
      final senders = await db.rawQuery(
        'SELECT DISTINCT sender FROM inbound_messages '
        'WHERE channel = ? AND conversation_id = ?',
        [channel, conversationId],
      );
      final name = ChatTitle.clean(
        title,
        isGroup: isGroup,
        senders: [for (final row in senders) row['sender'] as String?],
      );
      final key = ChatTitle.keyFor(name);
      if (key == conversationId && name == title) continue;

      final rows = await db.query(
        'inbound_messages',
        columns: ['id', 'sender', 'sent_at', 'body', 'digested', 'referenced'],
        where: 'channel = ? AND conversation_id = ? AND source = ?',
        whereArgs: [channel, conversationId, MessageSource.notification],
        orderBy: 'created_at ASC',
      );
      for (final row in rows) {
        final id = row['id'] as String;
        final body = row['body'] as String? ?? '';
        if (body.trim().isEmpty) {
          // A media-only message is identified by its bytes as well, which
          // this pass does not read: it moves, and keeps its hash.
          await db.update(
            'inbound_messages',
            {'conversation_id': key, 'conversation_title': name},
            where: 'id = ?',
            whereArgs: [id],
          );
          renamed++;
          continue;
        }
        final sentAt = DateTime.tryParse(row['sent_at'] as String? ?? '');
        final hash = InboundMessage.fingerprint(
          channel: channel,
          conversationId: key,
          sender: row['sender'] as String?,
          sentAt: sentAt,
          body: body,
        );
        final same = await db.query(
          'inbound_messages',
          columns: ['id'],
          where: 'external_id = ? AND id != ?',
          whereArgs: [hash, id],
          limit: 1,
        );
        if (same.isEmpty) {
          await db.update(
            'inbound_messages',
            {
              'conversation_id': key,
              'conversation_title': name,
              'external_id': hash,
            },
            where: 'id = ?',
            whereArgs: [id],
          );
          renamed++;
          continue;
        }
        final keep = same.single['id'] as String;
        await db.rawUpdate('''
          UPDATE inbound_messages
          SET digested = MAX(digested, ?), referenced = MAX(referenced, ?)
          WHERE id = ?
        ''', [row['digested'] ?? 0, row['referenced'] ?? 0, keep]);
        await db.update(
          'inbound_media',
          {'message_id': keep},
          where: 'message_id = ?',
          whereArgs: [id],
        );
        await db.delete('inbound_messages', where: 'id = ?', whereArgs: [id]);
        merged++;
      }
    }
    return (renamed: renamed, merged: merged);
  }
}
