import 'dart:io';
import 'dart:typed_data';

import 'package:exa_mobile/agent/tools/tool_registry.dart';
import 'package:exa_mobile/data/database/app_database.dart';
import 'package:exa_mobile/data/models/attachment_record.dart';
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
import 'package:exa_mobile/services/notifications/notification_service.dart';
import 'package:exa_mobile/services/phone/phone_bridge.dart';
import 'package:flutter_test/flutter_test.dart';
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

/// A phone that records shares and WhatsApp composers instead of opening them.
class _FakePhoneBridge extends PhoneBridge {
  final shares =
      <
        ({
          String filePath,
          String? mimeType,
          String? targetPackage,
          String? text,
        })
      >[];
  final composers = <({String? number, String text})>[];

  @override
  Future<PhoneActionOutcome> shareFile({
    required String filePath,
    String? mimeType,
    String? targetPackage,
    String? text,
  }) async {
    shares.add((
      filePath: filePath,
      mimeType: mimeType,
      targetPackage: targetPackage,
      text: text,
    ));
    return const PhoneActionOutcome('share_opened');
  }

  @override
  Future<PhoneActionOutcome> openWhatsApp({
    String? number,
    required String text,
    bool business = false,
  }) async {
    composers.add((number: number, text: text));
    return PhoneActionOutcome('composer_opened', number: number);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late Directory tempRoot;
  late AppDatabase database;
  late _FakePhoneBridge phoneBridge;
  late ToolRegistry registry;

  ToolRegistry buildRegistry() {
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
      phoneBridge: phoneBridge,
    );
  }

  Future<AttachmentRecord> storeImage() => AttachmentRepository(database).store(
    name: 'generated_image_1.png',
    bytes: Uint8List.fromList([1, 2, 3]),
    mimeType: 'image/png',
    kind: 'image',
    source: 'generated_media',
  );

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('exa_share_file');
    PathProviderPlatform.instance = _TempPathProvider(tempRoot.path);
    database = AppDatabase();
    await database.open(overridePath: inMemoryDatabasePath);
    phoneBridge = _FakePhoneBridge();
    registry = buildRegistry();
  });

  tearDown(() async {
    await database.close();
    await tempRoot.delete(recursive: true);
  });

  test('share_file hands a stored file to the named app', () async {
    final record = await storeImage();
    final result = await registry.execute('share_file', {
      'file_id': record.id,
      'app': 'com.whatsapp',
      'text': 'Here you go',
    });
    expect(result.success, isTrue, reason: result.error);
    expect((result.data as Map)['share_opened'], isTrue);
    expect((result.data as Map)['shared'], isFalse);
    expect(phoneBridge.shares, hasLength(1));
    expect(phoneBridge.shares.single.filePath, record.filePath);
    expect(phoneBridge.shares.single.mimeType, 'image/png');
    expect(phoneBridge.shares.single.targetPackage, 'com.whatsapp');
    expect(phoneBridge.shares.single.text, 'Here you go');
  });

  test('share_file with no app opens the system share sheet', () async {
    final record = await storeImage();
    final result = await registry.execute('share_file', {'file_id': record.id});
    expect(result.success, isTrue, reason: result.error);
    expect(phoneBridge.shares.single.targetPackage, isNull);
    expect(phoneBridge.shares.single.text, isNull);
  });

  test(
    'share_file with an unknown id fails without opening anything',
    () async {
      final result = await registry.execute('share_file', {
        'file_id': 'no-such-id',
      });
      expect(result.success, isFalse);
      expect(phoneBridge.shares, isEmpty);
    },
  );

  test('send_whatsapp with a file_id shares the file into WhatsApp', () async {
    final record = await storeImage();
    final result = await registry.execute('send_whatsapp', {
      'to': 'Mum',
      'text': 'The lighthouse',
      'file_id': record.id,
    });
    expect(result.success, isTrue, reason: result.error);
    expect((result.data as Map)['composer_opened'], isTrue);
    expect(phoneBridge.shares, hasLength(1));
    expect(phoneBridge.shares.single.targetPackage, 'com.whatsapp');
    expect(phoneBridge.shares.single.filePath, record.filePath);
    expect(phoneBridge.composers, isEmpty);
  });

  test(
    'send_whatsapp without a file_id still opens the text composer',
    () async {
      final result = await registry.execute('send_whatsapp', {
        'to': '+447700900123',
        'text': 'Hello',
      });
      expect(result.success, isTrue, reason: result.error);
      expect(phoneBridge.composers, hasLength(1));
      expect(phoneBridge.composers.single.text, 'Hello');
      expect(phoneBridge.shares, isEmpty);
    },
  );
}
