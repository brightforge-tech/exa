import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:exa_mobile/agent/tools/tool_domains.dart';
import 'package:exa_mobile/agent/tools/tool_registry.dart';
import 'package:exa_mobile/data/database/app_database.dart';
import 'package:exa_mobile/data/repositories/attachment_repository.dart';
import 'package:exa_mobile/data/repositories/behavior_repository.dart';
import 'package:exa_mobile/data/repositories/browser_context_repository.dart';
import 'package:exa_mobile/data/repositories/dynamic_screen_repository.dart';
import 'package:exa_mobile/data/repositories/email_repository.dart';
import 'package:exa_mobile/data/repositories/job_repository.dart';
import 'package:exa_mobile/data/repositories/mail_account_repository.dart';
import 'package:exa_mobile/data/repositories/pending_calendar_repository.dart';
import 'package:exa_mobile/data/repositories/reminder_repository.dart';
import 'package:exa_mobile/data/repositories/schedule_repository.dart';
import 'package:exa_mobile/data/repositories/task_repository.dart';
import 'package:exa_mobile/data/repositories/tool_call_repository.dart';
import 'package:exa_mobile/services/background_jobs/job_runner.dart';
import 'package:exa_mobile/services/browser/browser_bridge.dart';
import 'package:exa_mobile/services/calendar/device_calendar_service.dart';
import 'package:exa_mobile/services/mail/mail_service.dart';
import 'package:exa_mobile/services/media/media_generation_service.dart';
import 'package:exa_mobile/services/notifications/notification_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _TempPathProvider extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  _TempPathProvider(this.root);
  final String root;

  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late Directory tempRoot;
  late AppDatabase database;
  late ToolRegistry registry;

  ToolRegistry buildRegistry(http.Client mediaClient) {
    final notifications = NotificationService();
    final mailAccounts = MailAccountRepository(database);
    final emails = EmailRepository(database);
    final schedule = ScheduleRepository(database);
    return ToolRegistry(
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
      mediaGeneration: MediaGenerationService.fromConfig(
        config: const MediaGenerationConfig(
          baseUrl: 'https://media.example.test/v1',
          apiKey: 'test-key',
          imageModel: 'test-image-model',
          videoModel: 'test-video-model',
        ),
        httpClient: mediaClient,
        pollInterval: Duration.zero,
        maxPollAttempts: 3,
        sleeper: (_) async {},
      ),
    );
  }

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('exa_media_tools');
    PathProviderPlatform.instance = _TempPathProvider(tempRoot.path);
    database = AppDatabase();
    await database.open(overridePath: inMemoryDatabasePath);
  });

  tearDown(() async {
    await database.close();
    await tempRoot.delete(recursive: true);
  });

  test('media tools belong to the media domain', () {
    registry = buildRegistry(MockClient((_) async => http.Response('{}', 200)));
    expect(registry.domainOf('generate_image'), ToolDomains.media);
    expect(registry.domainOf('generate_video'), ToolDomains.media);
    expect(
      registry.toolsForDomains({ToolDomains.media}).map((t) => t.name),
      containsAll(['generate_image', 'generate_video']),
    );
  });

  test('generate_image stores the bytes as a file and reports it', () async {
    registry = buildRegistry(
      MockClient((request) async {
        expect(request.url.path, '/v1/images/generations');
        return http.Response(
          jsonEncode({
            'data': [
              {
                'b64_json': base64Encode([1, 2, 3]),
              },
            ],
          }),
          200,
          headers: {'Content-Type': 'application/json'},
        );
      }),
    );
    final result = await registry.execute('generate_image', {
      'prompt': 'A lighthouse in a storm',
    });
    expect(result.success, isTrue, reason: result.error);
    final data = result.data as Map;
    final generated = (data['generated'] as List).first as Map;
    expect(generated['kind'], 'image');
    expect(generated['file_path'], isNotNull);
    expect(File(generated['file_path'] as String).existsSync(), isTrue);

    final stored = await AttachmentRepository(database).list();
    expect(stored, hasLength(1));
    expect(stored.single.source, 'generated_media');
    expect(stored.single.kind, 'image');
  });

  test('generate_video polls, downloads and stores an mp4', () async {
    registry = buildRegistry(
      MockClient((request) async {
        if (request.url.path == '/v1/videos') {
          return http.Response(
            jsonEncode({'id': 'vid_9', 'status': 'queued'}),
            200,
            headers: {'Content-Type': 'application/json'},
          );
        }
        if (request.url.path == '/v1/videos/vid_9') {
          return http.Response(
            jsonEncode({'id': 'vid_9', 'status': 'completed'}),
            200,
            headers: {'Content-Type': 'application/json'},
          );
        }
        if (request.url.path == '/v1/videos/vid_9/content') {
          return http.Response.bytes(
            Uint8List.fromList([7, 8]),
            200,
            headers: {'Content-Type': 'video/mp4'},
          );
        }
        return http.Response('unexpected', 404);
      }),
    );
    final result = await registry.execute('generate_video', {
      'prompt': 'Waves on a beach at dusk',
      'seconds': '4',
    });
    expect(result.success, isTrue, reason: result.error);
    final generated = ((result.data as Map)['generated'] as List).first as Map;
    expect(generated['kind'], 'video');
    expect(File(generated['file_path'] as String).existsSync(), isTrue);
  });

  test(
    'a service failure comes back as a plain failure, not a crash',
    () async {
      registry = buildRegistry(
        MockClient(
          (_) async => http.Response(
            jsonEncode({
              'error': {'message': 'Billing limit reached'},
            }),
            429,
            headers: {'Content-Type': 'application/json'},
          ),
        ),
      );
      final result = await registry.execute('generate_image', {'prompt': 'x'});
      expect(result.success, isFalse);
      expect(result.error, contains('Billing limit reached'));
    },
  );

  test('a missing prompt fails before the service is called', () async {
    var called = false;
    registry = buildRegistry(
      MockClient((_) async {
        called = true;
        return http.Response('{}', 200);
      }),
    );
    final result = await registry.execute('generate_image', {'prompt': '  '});
    expect(result.success, isFalse);
    expect(called, isFalse);
  });
}
