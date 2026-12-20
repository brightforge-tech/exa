import 'package:exa_mobile/agent/models/tool_execution_record.dart';
import 'package:exa_mobile/data/database/app_database.dart';
import 'package:exa_mobile/data/repositories/settings_repository.dart';
import 'package:exa_mobile/features/voice/voice_session.dart';
import 'package:exa_mobile/services/voice/follow_ups.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

ToolExecutionRecord record(
  String tool, {
  Map<String, Object?> arguments = const {},
  Object? result,
  ToolExecutionStatus status = ToolExecutionStatus.success,
}) =>
    ToolExecutionRecord(
      toolCallId: 'tc_${tool.hashCode}_${arguments.hashCode}',
      toolName: tool,
      domain: 'tasks',
      arguments: arguments,
      status: status,
      startedAt: DateTime(2026, 11, 25, 9),
      completedAt: DateTime(2026, 11, 25, 9, 0, 1),
      rawResult: result,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('what a run added', () {
    test('is read from what the tools did, with their own date labels', () {
      final added = AddedItem.fromRecords([
        record('create_task', result: {
          'id': 't1',
          'title': 'Send the invoice',
          'due_at_label': 'Fri 28 Nov, 17:00',
        }),
        record('create_schedule_event', result: {
          'event': {
            'id': 'e1',
            'title': 'Offsite',
            'start_at_label': 'Thu 27 Nov, 15:00',
          },
        }),
        record('create_reminder',
            status: ToolExecutionStatus.denied,
            arguments: {'title': 'Refused'}),
        record('list_tasks', result: {'title': 'not a creation'}),
      ]);
      expect([for (final a in added) a.line], [
        'Task: Send the invoice (Fri 28 Nov, 17:00)',
        'Event: Offsite (Thu 27 Nov, 15:00)',
      ]);
    });
  });

  group('an announcement', () {
    final added = [
      const AddedItem(kind: 'task', title: 'Send the invoice', when: 'Fri'),
      const AddedItem(kind: 'event', title: 'Offsite', when: 'Thu 15:00'),
    ];
    final question = FollowUpQuestion(
      id: 'fu_1',
      title: 'Team dinner',
      question: 'Sam mentioned a team dinner but no date - when is it?',
      createdAt: DateTime(2026, 11, 25),
    );

    test('says what was added, then asks the open question', () {
      final m = FollowUpAnnouncer.compose(
          added: added, questions: [question], source: 'Chat digest');
      expect(m.title, 'Exa added a task and an event and has a question');
      expect(m.speak,
          'I added a task, Send the invoice, due Fri and an event, Offsite, '
          'for Thu 15:00. Sam mentioned a team dinner but no date - when is '
          'it?');
      expect(m.body, contains('Team dinner: Sam mentioned'));
      expect(m.prompt, contains('[fu_1]'));
      expect(m.prompt, contains('resolve_follow_up'));
    });

    test('a question alone is titled as one', () {
      final m = FollowUpAnnouncer.compose(
          added: const [], questions: [question], source: 'Email digest');
      expect(m.title, 'Exa has a question');
      expect(m.speak, question.question);
    });

    test('many additions are counted, not read out one by one', () {
      final many = [
        for (var i = 0; i < 5; i++) AddedItem(kind: 'task', title: 'T$i'),
      ];
      final m = FollowUpAnnouncer.compose(
          added: many, questions: const [], source: 'Email digest');
      expect(m.speak, startsWith('I added 5 tasks from Email digest.'));
    });
  });

  group('open questions', () {
    late AppDatabase database;
    late FollowUpStore store;

    setUp(() async {
      database = AppDatabase();
      await database.open(overridePath: inMemoryDatabasePath);
      store = FollowUpStore(SettingsRepository(database));
    });

    tearDown(() => database.close());

    FollowUpQuestion q(String id, String title, {DateTime? at}) =>
        FollowUpQuestion(
          id: id,
          title: title,
          question: 'When is $title?',
          createdAt: at ?? DateTime.now(),
        );

    test('are kept once per item, newest first, until settled', () async {
      await store.add(q('a', 'Offsite'));
      await store.add(q('b', 'Dinner'));
      final again = await store.add(q('c', 'offsite '));
      expect(again.id, 'a', reason: 'the same item is not asked twice');
      expect([for (final x in await store.list()) x.id], ['b', 'a']);

      expect(await store.resolve('a'), isTrue);
      expect(await store.resolve('a'), isFalse);
      expect([for (final x in await store.list()) x.id], ['b']);
    });

    test('a week-old question is no longer asked', () async {
      await store.add(q('old', 'Old thing',
          at: DateTime.now().subtract(const Duration(days: 8))));
      expect(await store.list(), isEmpty);
    });
  });

  group('the voice session', () {
    test('hears goodbye as the end, and anything else as a request', () {
      for (final bye in ['Goodbye', "that's all", 'Okay, stop.', 'bye Exa']) {
        expect(voiceSessionEnd.hasMatch(bye), isTrue, reason: bye);
      }
      for (final ask in ['stop the meeting reminder', 'what is next today']) {
        expect(voiceSessionEnd.hasMatch(ask), isFalse, reason: ask);
      }
    });

    test('understands a spoken yes or no', () {
      expect(spokenYesNo('Yes please'), isTrue);
      expect(spokenYesNo('go ahead'), isTrue);
      expect(spokenYesNo("no, don't"), isFalse);
      expect(spokenYesNo('cancel that'), isFalse);
      expect(spokenYesNo('maybe later'), isNull);
    });

    test('an announcement is dismissed, accepted, or answered directly', () {
      for (final no in ['No', 'no thanks', 'Not now.', 'maybe later', 'nope']) {
        expect(announcementReply(no, asked: false), AnnouncementReply.decline,
            reason: no);
      }
      for (final yes in ['Yes', 'yeah', 'sure', 'go ahead']) {
        expect(announcementReply(yes, asked: false), AnnouncementReply.accept,
            reason: yes);
      }
      for (final ask in [
        'when is it due',
        'no, move it to Friday instead please',
        'yes and add a reminder for tomorrow',
      ]) {
        expect(announcementReply(ask, asked: false), AnnouncementReply.turn,
            reason: ask);
      }
      // After a question Exa asked, a plain no still ends it; a yes or
      // anything more is the answer, for the assistant to act on.
      for (final no in ['no', 'No.', 'nope', 'not now', 'no thanks']) {
        expect(announcementReply(no, asked: true), AnnouncementReply.decline,
            reason: no);
      }
      expect(announcementReply('yes', asked: true), AnnouncementReply.turn);
      expect(announcementReply('no, move it to Friday', asked: true),
          AnnouncementReply.turn);
    });
  });

  group('speech while Exa is thinking', () {
    test('listening noises and wait change nothing', () {
      for (final said in ['', 'yeah', 'Mm hm.', 'okay', 'wait', 'Hey Exa']) {
        expect(speechWhileThinking(said), WhileThinking.ignore, reason: said);
      }
    });

    test('never mind drops the request', () {
      for (final said in ['Never mind.', 'cancel that', 'forget it']) {
        expect(speechWhileThinking(said), WhileThinking.cancel, reason: said);
      }
    });

    test('stop and goodbye end the session as usual', () {
      for (final said in ['Stop.', 'goodbye']) {
        expect(speechWhileThinking(said), WhileThinking.replace, reason: said);
      }
    });

    test('corrections, additions and new requests join the original', () {
      for (final said in [
        'No, Flo.',
        'not flu, Flo',
        'actually make it tomorrow at nine instead',
        'and tell Caleb too',
        'also add that I will be ten minutes late',
        'what is the weather like in Leeds today',
        'Friday',
      ]) {
        expect(speechWhileThinking(said), WhileThinking.amend, reason: said);
      }
    });
  });
}
