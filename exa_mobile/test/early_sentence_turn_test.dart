import 'dart:convert';

import 'package:exa_mobile/agent/orchestrator/agent_orchestrator.dart';
import 'package:exa_mobile/agent/tools/tool_registry.dart';
import 'package:exa_mobile/data/database/app_database.dart';
import 'package:exa_mobile/data/repositories/behavior_repository.dart';
import 'package:exa_mobile/data/repositories/browser_context_repository.dart';
import 'package:exa_mobile/data/repositories/chat_repository.dart';
import 'package:exa_mobile/data/repositories/dynamic_screen_repository.dart';
import 'package:exa_mobile/data/repositories/email_repository.dart';
import 'package:exa_mobile/data/repositories/job_repository.dart';
import 'package:exa_mobile/data/repositories/mail_account_repository.dart';
import 'package:exa_mobile/data/repositories/pending_calendar_repository.dart';
import 'package:exa_mobile/data/repositories/reminder_repository.dart';
import 'package:exa_mobile/data/repositories/schedule_repository.dart';
import 'package:exa_mobile/data/repositories/settings_repository.dart';
import 'package:exa_mobile/data/repositories/task_repository.dart';
import 'package:exa_mobile/data/repositories/tool_call_repository.dart';
import 'package:exa_mobile/services/ai_client/claude_client.dart';
import 'package:exa_mobile/services/ai_client/deepseek_client.dart';
import 'package:exa_mobile/services/background_jobs/job_runner.dart';
import 'package:exa_mobile/services/browser/browser_bridge.dart';
import 'package:exa_mobile/services/calendar/device_calendar_service.dart';
import 'package:exa_mobile/services/mail/mail_service.dart';
import 'package:exa_mobile/services/notifications/notification_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Which turns let their first sentence out before they are over, through
/// the whole pipeline: a scripted model streams, the orchestrator decides.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() => messenger.setMockMethodCallHandler(channel,
      (call) async => call.method == 'read' ? 'sk-deepseek-test' : null));
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  const moons = 'Mars has two small moons. They are called Phobos and Deimos.';

  /// Runs [request] against a model that routes with [route] and then
  /// streams [steps], each a piece of text or a tool call to make.
  Future<(List<String>, String)> turn(
    String request, {
    required String route,
    required List<Object> steps,
    bool attended = true,
  }) async {
    final database = AppDatabase();
    await database.open(overridePath: inMemoryDatabasePath);
    addTearDown(database.close);
    final settings = SettingsRepository(database);
    await settings.setAiProvider(SettingsRepository.providerDeepSeek);
    final notifications = NotificationService();
    final mailAccounts = MailAccountRepository(database);
    final emails = EmailRepository(database);
    final schedule = ScheduleRepository(database);
    final registry = ToolRegistry(
      tasks: TaskRepository(database),
      reminders: ReminderRepository(database),
      schedule: schedule,
      behaviors: BehaviorRepository(database),
      screens: DynamicScreenRepository(database),
      toolCalls: ToolCallRepository(database),
      notifications: notifications,
      database: database,
      jobs: JobRepository(database),
      jobRunner: JobRunner(database: database, notifications: notifications),
      browserContext: BrowserContextRepository(database),
      emails: emails,
      browserBridge: BrowserBridge(),
      mailAccounts: mailAccounts,
      mail: MailService(accounts: mailAccounts, emails: emails),
      deviceCalendar: DeviceCalendarService(schedule: schedule),
      pendingCalendar: PendingCalendarRepository(database),
    );

    var step = 0;
    final mock = MockClient((call) async {
      final body = (jsonDecode(call.body) as Map).cast<String, Object?>();
      if (body['stream'] != true) {
        final system = (body['messages'] as List).first['content'] as String;
        final content = system.contains('already-executed')
            ? '{"message": "Rewritten.", "included_outputs": ["confirmation"]}'
            : route;
        return http.Response(
            jsonEncode({
              'choices': [
                {
                  'finish_reason': 'stop',
                  'message': {'role': 'assistant', 'content': content},
                },
              ],
            }),
            200,
            headers: {'content-type': 'application/json'});
      }
      final next = steps[step++];
      final chunks = [
        if (next is String)
          for (final word in next.split(' '))
            {
              'delta': {'content': '$word '},
            }
        else
          {
            'delta': {
              'tool_calls': [
                {
                  'index': 0,
                  'id': 'call_$step',
                  'type': 'function',
                  'function': next,
                },
              ],
            },
          },
        {
          'delta': <String, Object?>{},
          'finish_reason': next is String ? 'stop' : 'tool_calls',
        },
      ];
      return http.Response(
          [
            for (final c in chunks)
              'data: ${jsonEncode({'choices': [{'index': 0, ...c}]})}\n\n',
            'data: [DONE]\n\n',
          ].join(),
          200,
          headers: {'content-type': 'text/event-stream; charset=utf-8'});
    });

    final early = <String>[];
    final result = await AgentOrchestrator(
      client: ClaudeClient(
          httpClient: MockClient((_) async => http.Response('{}', 500))),
      deepSeekClient: DeepSeekClient(httpClient: mock),
      registry: registry,
      chat: ChatRepository(database),
      behaviors: BehaviorRepository(database),
      settings: settings,
    ).run(
      request,
      onConfirm: attended ? (_, _) async => true : null,
      onFirstSentence: early.add,
    );
    expect(step, steps.length, reason: 'every scripted step was used');
    return (early, result.assistantText);
  }

  test('a general question is heard before it is finished', () async {
    final (early, reply) =
        await turn('How many moons does Mars have?', route: '[]', steps: [moons]);
    expect(early, ['Mars has two small moons.']);
    expect(reply, moons);
  });

  test('a claim of something done is not', () async {
    final (early, _) = await turn('How are things?', route: '[]', steps: [
      'I have sent the message to Flo. She should have it by now.',
    ]);
    expect(early, isEmpty);
  });

  test('a change made this turn keeps the reply whole', () async {
    final (early, _) = await turn('Add a task to buy milk',
        route: '["tasks"]',
        steps: [
          {'name': 'create_task', 'arguments': '{"title":"Buy milk"}'},
          'Milk is on your list now, ready for later. Anything else for it?',
        ]);
    expect(early, isEmpty);
  });

  test('a scheduled run is never heard early', () async {
    final (early, _) = await turn('How many moons does Mars have?',
        route: '[]', steps: [moons], attended: false);
    expect(early, isEmpty);
  });

  test('an answer read from a successful lookup is heard early', () async {
    const answer = 'You have no jobs running on a timer at the moment. '
        'Would you like to set one up?';
    final (early, reply) = await turn('Which scheduled jobs do I have?',
        route: '["jobs"]',
        steps: [
          {'name': 'list_scheduled_jobs', 'arguments': '{}'},
          answer,
        ]);
    expect(early, ['You have no jobs running on a timer at the moment.']);
    expect(reply, answer);
  });

  test('a listing written in code is not preceded by the draft', () async {
    final (early, _) = await turn('What tasks do I have?',
        route: '["tasks"]',
        steps: [
          {'name': 'list_tasks', 'arguments': '{}'},
          'You have nothing on your list right now. Enjoy the quiet day.',
        ]);
    expect(early, isEmpty);
  });
}
