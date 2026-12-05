import 'dart:convert';

import 'package:exa_mobile/data/database/app_database.dart';
import 'package:exa_mobile/data/database/split_chat_merge.dart';
import 'package:exa_mobile/data/models/chat_title.dart';
import 'package:exa_mobile/data/models/inbound_message.dart';
import 'package:exa_mobile/data/repositories/inbound_message_repository.dart';
import 'package:exa_mobile/services/messaging/message_spool_reader.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// A busy chat's notification title is not its name. On 2026-12-04 one
/// WhatsApp group was stored as eight chats of the same seven messages in
/// nine minutes, every copy unread, and the digest filed work the user had
/// already finished. These pin the name, the intake, and the clean-up.
void main() {
  group('ChatTitle.clean', () {
    test('drops a WhatsApp unread count and the sender after it', () {
      for (final title in [
        'SPA Management Group (35 messages): Yazid SPA',
        'SPA Management Group (34 messages): Someone Else',
        'SPA Management Group (2 new messages)',
        'SPA Management Group',
      ]) {
        expect(ChatTitle.clean(title, isGroup: true), 'SPA Management Group',
            reason: title);
      }
    });

    test('drops a group title\'s latest sender only when it is a sender', () {
      expect(
          ChatTitle.clean('DevOps, HR and IT: Duane Belmar',
              isGroup: true, senders: ['Duane Belmar', 'Samantha Alleyne']),
          'DevOps, HR and IT');
      // A group really called that keeps its name.
      expect(
          ChatTitle.clean('Team: Ops', isGroup: true, senders: ['Mark']),
          'Team: Ops');
      // Not a group: the title is the person.
      expect(ChatTitle.clean('Alice: Work', senders: ['Alice: Work']),
          'Alice: Work');
    });

    test('a person\'s chat with a count is still the person', () {
      expect(ChatTitle.clean('Alice (3 messages)'), 'Alice');
    });

    test('never returns nothing', () {
      expect(ChatTitle.clean('(3 messages)'), '(3 messages)');
    });
  });

  group('the intake', () {
    String line(String title, String sender, String body, int at) =>
        jsonEncode({
          'channel': 'whatsapp',
          'package': 'com.whatsapp',
          'conversation_id': title.toLowerCase(),
          'conversation_title': title,
          'is_group': true,
          'sender': sender,
          'body': body,
          'sent_at': at,
        });

    test('the same message re-posted under a new count is the same message',
        () {
      final at = DateTime(2026, 12, 4, 15, 4).millisecondsSinceEpoch;
      final parsed = MessageSpoolReader.parseLines([
        line('SPA Management Group (34 messages): Yazid SPA', 'Yazid SPA',
            'Dem have ACTT accreditation', at),
        line('SPA Management Group (35 messages): Yazid SPA', 'Yazid SPA',
            'Dem have ACTT accreditation', at + 400),
      ]);

      expect(parsed, hasLength(2));
      expect(parsed.map((m) => m.conversationId).toSet(),
          {'spa management group'});
      expect(parsed.map((m) => m.conversationTitle).toSet(),
          {'SPA Management Group'});
      expect(parsed.first.externalId, parsed.last.externalId);
    });

    test('a key that is not the title\'s is left alone', () {
      final parsed = MessageSpoolReader.parseLines([
        jsonEncode({
          'channel': 'whatsapp',
          'conversation_id': 'detached',
          'conversation_title': 'Shared (2 messages)',
          'body': 'hi',
        }),
      ]);
      expect(parsed.single.conversationId, 'detached');
    });
  });

  group('merging chats split before the fix', () {
    setUpAll(() {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    });

    late AppDatabase database;
    late InboundMessageRepository messages;
    var order = 0;

    setUp(() async {
      database = AppDatabase();
      await database.open(overridePath: inMemoryDatabasePath);
      messages = InboundMessageRepository(database);
      order = 0;
    });

    tearDown(() => database.close());

    /// Stored the way the old listener stored it: the raw title as key.
    Future<InboundMessage> old(
      String title,
      String sender,
      String body,
      DateTime at, {
      bool group = true,
      bool digested = false,
    }) async {
      final key = title.toLowerCase();
      final stored = await messages.add(InboundMessage(
        id: 'm${order++}',
        channel: 'whatsapp',
        conversationId: key,
        conversationTitle: title,
        isGroup: group,
        sender: sender,
        body: body,
        sentAt: at,
        source: MessageSource.notification,
        externalId: InboundMessage.fingerprint(
          channel: 'whatsapp',
          conversationId: key,
          sender: sender,
          sentAt: at,
          body: body,
        ),
        digested: digested,
        createdAt: DateTime(2026, 12, 4, 15).add(Duration(seconds: order)),
      ));
      return stored!;
    }

    test('one chat each, one copy of each message, handled stays handled',
        () async {
      const spa34 = 'SPA Management Group (34 messages): Yazid SPA';
      const spa35 = 'SPA Management Group (35 messages): Yazid SPA';
      final a = DateTime(2026, 12, 4, 15, 3);
      final b = DateTime(2026, 12, 4, 15, 4);
      final c = DateTime(2026, 12, 4, 15, 10);
      await old(spa34, 'Yazid SPA', 'Nah', a, digested: true);
      final first =
          await old(spa34, 'Yazid SPA', 'Dem have ACTT', b, digested: true);
      await old(spa35, 'Yazid SPA', 'Dem have ACTT', b);
      await old(spa35, 'Yazid SPA', 'The good ting is ACTT recognized', c);
      await old('DevOps, HR and IT: Duane Belmar', 'Duane Belmar',
          'Mr. Gray?', a);
      await old('DevOps, HR and IT: Samantha Alleyne', 'Samantha Alleyne',
          'Lunch tomorrow', b);
      await old('Alice', 'Alice', 'See you', a, group: false);
      await old('Team: Ops', 'Mark', 'Deploy at 5', a);

      final result = await SplitChatMerge.run(database.db);
      expect(result.merged, 1);

      final spa = await messages.inConversation(
          channel: 'whatsapp', conversationId: 'spa management group');
      expect(spa.map((m) => m.body),
          ['Nah', 'Dem have ACTT', 'The good ting is ACTT recognized']);
      expect(spa.map((m) => m.conversationTitle).toSet(),
          {'SPA Management Group'});
      // The copy the digest had already read is the one kept.
      expect(spa[1].id, first.id);
      expect(spa[1].digested, isTrue);
      expect(spa[2].digested, isFalse);
      // Only the genuinely new message is still waiting.
      expect((await messages.undigested()).map((m) => m.body),
          containsAll(['The good ting is ACTT recognized']));
      expect((await messages.undigested()).map((m) => m.body),
          isNot(contains('Dem have ACTT')));

      final devops = await messages.inConversation(
          channel: 'whatsapp', conversationId: 'devops, hr and it');
      expect(devops, hasLength(2));

      final chats = {
        for (final chat in await messages.conversations()) chat.conversationId,
      };
      expect(chats, {
        'spa management group',
        'devops, hr and it',
        'alice',
        'team: ops',
      });

      // And the next re-post of a merged message is recognised.
      final again = MessageSpoolReader.parseLines([
        jsonEncode({
          'channel': 'whatsapp',
          'conversation_id':
              'spa management group (36 messages): yazid spa',
          'conversation_title':
              'SPA Management Group (36 messages): Yazid SPA',
          'is_group': true,
          'sender': 'Yazid SPA',
          'body': 'Dem have ACTT',
          'sent_at': b.millisecondsSinceEpoch,
        }),
      ]).single;
      expect(await messages.add(again), isNull);
    });

    test('running it again changes nothing', () async {
      await old('G (3 messages): X', 'X', 'one', DateTime(2026, 12, 4, 9));
      await SplitChatMerge.run(database.db);
      final second = await SplitChatMerge.run(database.db);
      expect(second, (renamed: 0, merged: 0));
    });
  });
}
