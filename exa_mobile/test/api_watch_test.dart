import 'dart:convert';
import 'dart:io';

import 'package:exa_mobile/agent/brain/brain_pass.dart';
import 'package:exa_mobile/agent/brain/brain_settings.dart';
import 'package:exa_mobile/agent/tools/tool_registry.dart';
import 'package:exa_mobile/data/database/app_database.dart';
import 'package:exa_mobile/data/models/api_connection.dart';
import 'package:exa_mobile/data/models/approval.dart';
import 'package:exa_mobile/data/repositories/api_connection_repository.dart';
import 'package:exa_mobile/data/repositories/api_watch_repository.dart';
import 'package:exa_mobile/data/repositories/approval_repository.dart';
import 'package:exa_mobile/data/repositories/behavior_repository.dart';
import 'package:exa_mobile/data/repositories/brain_signal_repository.dart';
import 'package:exa_mobile/data/repositories/browser_context_repository.dart';
import 'package:exa_mobile/data/repositories/dynamic_screen_repository.dart';
import 'package:exa_mobile/data/repositories/email_repository.dart';
import 'package:exa_mobile/data/repositories/idempotency_repository.dart';
import 'package:exa_mobile/data/repositories/job_repository.dart';
import 'package:exa_mobile/data/repositories/mail_account_repository.dart';
import 'package:exa_mobile/data/repositories/pending_calendar_repository.dart';
import 'package:exa_mobile/data/repositories/reminder_repository.dart';
import 'package:exa_mobile/data/repositories/schedule_repository.dart';
import 'package:exa_mobile/data/repositories/settings_repository.dart';
import 'package:exa_mobile/data/repositories/task_repository.dart';
import 'package:exa_mobile/data/repositories/tool_call_repository.dart';
import 'package:exa_mobile/services/api/api_connector.dart';
import 'package:exa_mobile/services/api/api_watch_runner.dart';
import 'package:exa_mobile/services/background_jobs/job_runner.dart';
import 'package:exa_mobile/services/browser/browser_bridge.dart';
import 'package:exa_mobile/services/calendar/device_calendar_service.dart';
import 'package:exa_mobile/services/mail/mail_service.dart';
import 'package:exa_mobile/services/notifications/notification_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Watches on connected systems: what is compared, and how a change in an
/// ERP becomes something Exa can tell the user about.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  // ------------------------------------------------------------ diff --

  group('the diff', () {
    test('finds the records under the usual wrappers', () {
      final records = [
        {'id': 1},
        {'id': 2},
      ];
      expect(ApiWatchDiff.extractItems(records), records);
      expect(ApiWatchDiff.extractItems({'data': records}), records);
      expect(
        ApiWatchDiff.extractItems({'meta': {}, 'stuff': records}),
        records,
      );
      expect(
        ApiWatchDiff.extractItems({
          'data': {'items': records},
        }),
        records,
      );
      expect(ApiWatchDiff.extractItems({'total': 3}), isNull);
      expect(ApiWatchDiff.extractItems([1, 2]), isNull);
    });

    test('guesses the field that identifies a record', () {
      expect(
        ApiWatchDiff.guessIdField([
          {'id': 1, 'name': 'a'},
          {'id': 2, 'name': 'a'},
        ]),
        'id',
      );
      expect(
        ApiWatchDiff.guessIdField([
          {'status': 'open', 'OrderNumber': 'SO-1'},
          {'status': 'open', 'OrderNumber': 'SO-2'},
        ]),
        'OrderNumber',
      );
      // Not unique: nothing to go on.
      expect(
        ApiWatchDiff.guessIdField([
          {'id': 1},
          {'id': 1},
        ]),
        isNull,
      );
    });

    test('ignores fields that change on every save, but not look-alikes', () {
      final (items, cut) = ApiWatchDiff.reduce([
        {
          'id': 'A',
          'status': 'open',
          'format': 'pdf',
          'updatedAt': '2027-01-01T10:00',
          'created_at': '2027-01-01',
          'etag': 'x1',
        },
      ], idField: 'id');
      expect(cut, isFalse);
      final keys = items['A']!.keys.where((k) => !k.startsWith('_'));
      expect(keys, unorderedEquals(['status', 'format']));
    });

    test('reports added, removed and changed records', () {
      Map<String, Map<String, Object?>> snap(List<Map<String, Object?>> rows) =>
          ApiWatchDiff.reduce(rows, idField: 'id').$1;
      final before = snap([
        {'id': 'A', 'status': 'open'},
        {'id': 'B', 'status': 'open'},
      ]);
      final after = snap([
        {'id': 'A', 'status': 'shipped', 'updated_at': 'later'},
        {'id': 'C', 'status': 'open'},
      ]);
      final delta = ApiWatchDiff.diff(
        previous: before,
        current: after,
        currentMetrics: const {'count': 2},
      );
      expect(delta.added.single['id'], 'C');
      expect(delta.removed.single['id'], 'B');
      expect(delta.changed.single, {
        'id': 'A',
        'changes': {
          'status': {'from': 'open', 'to': 'shipped'},
        },
      });
      expect(delta.summary(), '1 new, 1 changed, 1 gone');

      final same = ApiWatchDiff.diff(
        previous: before,
        current: before,
        currentMetrics: const {'count': 2},
      );
      expect(same.isEmpty, isTrue);
    });

    test('a total moving well away from usual is a shift; noise is not', () {
      final history = [
        for (final total in [100, 104, 98, 101]) {'count': 10, 'amount': total},
      ];
      final shifted = ApiWatchDiff.diff(
        previous: const {},
        current: const {},
        currentMetrics: const {'count': 10, 'amount': 180},
        history: history,
      );
      expect(shifted.metricShifts.keys, ['amount']);
      expect(shifted.metricShifts['amount']!['baseline'], 100.5);

      final noise = ApiWatchDiff.diff(
        previous: const {},
        current: const {},
        currentMetrics: const {'count': 10, 'amount': 110},
        history: history,
      );
      expect(noise.metricShifts, isEmpty);

      // Two checks are not yet a baseline.
      final early = ApiWatchDiff.diff(
        previous: const {},
        current: const {},
        currentMetrics: const {'count': 10, 'amount': 500},
        history: history.take(2).toList(),
      );
      expect(early.baseline, isNull);
      expect(early.metricShifts, isEmpty);
    });

    test('metrics total only the fields the user chose', () {
      final (items, _) = ApiWatchDiff.reduce(
        [
          {'id': 1, 'amount': 10, 'qty': '2'},
          {'id': 2, 'amount': 5.5, 'qty': 'n/a'},
        ],
        idField: 'id',
        fields: ['amount', 'qty'],
      );
      expect(ApiWatchDiff.metrics(items, ['amount', 'qty']), {
        'count': 2,
        'amount': 15.5,
        'qty': 2,
      });
      expect(ApiWatchDiff.metrics(items, const []), {'count': 2});
    });
  });

  // ---------------------------------------------------------- runner --

  group('checking a watch', () {
    late AppDatabase database;
    late ApiConnectionRepository connections;
    late ApiWatchRepository watches;
    late BrainSignalRepository signals;
    late List<Map<String, Object?>> orders;
    late int status;
    late List<http.Request> sent;
    late MockClient client;
    late ApiConnection erp;

    setUp(() async {
      database = AppDatabase();
      await database.open(overridePath: inMemoryDatabasePath);
      connections = ApiConnectionRepository(
        database,
        secrets: InMemoryApiSecretStore(),
      );
      watches = ApiWatchRepository(database);
      signals = BrainSignalRepository(database);
      sent = [];
      status = 200;
      orders = [
        {'number': 'SO-1', 'status': 'open', 'total': 100},
        {'number': 'SO-2', 'status': 'open', 'total': 50},
      ];
      client = MockClient((request) async {
        sent.add(request);
        if (request.url.path.endsWith('/orders')) {
          return http.Response(
            jsonEncode({'data': orders}),
            status,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response('{}', 404);
      });
      erp = await connections.createConnection(
        name: 'erp',
        title: 'Acme ERP',
        baseUrl: 'https://erp.example.com/api/',
      );
      await connections.saveOperation(
        connectionId: erp.id,
        name: 'list_orders',
        method: 'GET',
        path: 'orders',
        summary: 'Open sales orders',
      );
      await connections.saveOperation(
        connectionId: erp.id,
        name: 'create_order',
        method: 'POST',
        path: 'orders',
      );
    });

    tearDown(() => database.close());

    ApiWatchRunner runner() => ApiWatchRunner(
      connections: connections,
      watches: watches,
      connector: ApiConnector(httpClient: client),
      signals: signals,
    );

    test(
      'the first check records a baseline; a change becomes a signal',
      () async {
        final watch = await watches.create(
          connectionId: erp.id,
          operationName: 'list_orders',
          title: 'Open orders',
        );
        expect((await runner().due()).map((w) => w.id), [watch.id]);

        final first = await runner().check(watch);
        expect(first.ok, isTrue, reason: first.error);
        expect(first.firstCheck, isTrue);
        final started = await signals.unconsumed();
        expect(started.single.kind, ApiWatchRunner.kindStarted);
        expect(started.single.title, contains('2 records'));
        await signals.markConsumed([started.single.key]);
        // Checked just now: not due again until the interval passes.
        expect(await runner().due(), isEmpty);

        // Nothing changed: nothing to say.
        final quiet = await runner().check((await watches.getById(watch.id))!);
        expect(quiet.delta!.isEmpty, isTrue);
        expect(await signals.unconsumed(), isEmpty);

        orders = [
          {'number': 'SO-1', 'status': 'shipped', 'total': 100},
          {'number': 'SO-3', 'status': 'open', 'total': 75},
        ];
        final changed = await runner().check(
          (await watches.getById(watch.id))!,
        );
        expect(changed.signalRecorded, isTrue);
        final change = (await signals.unconsumed()).single;
        expect(change.kind, ApiWatchRunner.kindChange);
        expect(
          change.title,
          'Open orders in Acme ERP: 1 new, 1 changed, 1 gone.',
        );
        expect(
          change.externalContent,
          isTrue,
          reason: 'an untrusted system is outside content',
        );
        expect(change.data['id_field'], 'number');
        expect(sent.every((r) => r.method == 'GET'), isTrue);
      },
    );

    test(
      'a failing watch is raised once and clears when it works again',
      () async {
        final watch = await watches.create(
          connectionId: erp.id,
          operationName: 'list_orders',
          title: 'Open orders',
        );
        status = 500;
        final failed = await runner().check(watch);
        expect(failed.ok, isFalse);
        expect((await watches.getById(watch.id))!.lastError, contains('500'));
        await runner().check(watch);
        final open = await signals.open();
        expect(
          open.where((s) => s.kind == ApiWatchRunner.kindFailing),
          hasLength(1),
        );

        status = 200;
        expect((await runner().check(watch)).ok, isTrue);
        expect((await watches.getById(watch.id))!.lastError, isNull);
        expect(
          (await signals.open()).where(
            (s) => s.kind == ApiWatchRunner.kindFailing,
          ),
          isEmpty,
        );
      },
    );

    test('a watch never calls an operation that writes', () async {
      final watch = await watches.create(
        connectionId: erp.id,
        operationName: 'create_order',
        title: 'Sneaky',
      );
      final result = await runner().check(watch);
      expect(result.ok, isFalse);
      expect(result.error, contains('read operation'));
      expect(sent, isEmpty);
    });

    test('the agent can start, list and stop a watch - reads only', () async {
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
        idempotency: IdempotencyRepository(database),
        apiConnections: connections,
        apiConnector: ApiConnector(httpClient: client),
      );

      final write = await registry.execute('create_api_watch', {
        'connection': 'erp',
        'operation': 'create_order',
      });
      expect(write.success, isFalse);
      expect(write.error, contains('Only read operations'));

      final created = await registry.execute('create_api_watch', {
        'connection': 'erp',
        'operation': 'list_orders',
        'fields': ['status', 'total'],
      });
      expect(created.success, isTrue, reason: created.error);
      expect((created.data! as Map)['title'], 'Open sales orders');
      final again = await registry.execute('create_api_watch', {
        'connection': 'erp',
        'operation': 'list_orders',
      });
      expect((again.data! as Map)['already_watching'], isTrue);

      final listed = await registry.execute('list_api_watches', {});
      expect(listed.success, isTrue);
      expect(jsonEncode(listed.data), contains('Open sales orders'));

      final removed = await registry.execute('delete_api_watch', {
        'id': (created.data! as Map)['id'],
      });
      expect(removed.success, isTrue, reason: removed.error);
      expect(await watches.list(), isEmpty);
      expect(sent, isEmpty, reason: 'setting up a watch calls nothing');
    });

    test('a newly connected system gets watch suggestions, once', () async {
      final settings = SettingsRepository(database);
      await BrainSettings.setFlag(settings, BrainSettings.keyPlanDay, false);
      await BrainSettings.setFlag(settings, BrainSettings.keyPlanWeek, false);
      final pass = BrainPass(
        database: database,
        connector: ApiConnector(httpClient: client),
      );
      final result = await pass.run(force: true);
      expect(result.approvalsAdded, 1);
      final waiting = await ApprovalRepository(database).listWaiting();
      expect(waiting.single.source, Approval.sourceWatchSetup);
      expect(waiting.single.actions.single.tool, 'create_api_watch');
      expect(waiting.single.actions.single.input['operation'], 'list_orders');

      await ApprovalRepository(database).dismiss(waiting.single.id);
      final again = await pass.run(force: true);
      expect(again.approvalsAdded, 0);
      expect(sent, isEmpty);
    });

    test('the pass checks due watches and thinks about what changed', () async {
      final settings = SettingsRepository(database);
      await BrainSettings.setFlag(settings, BrainSettings.keyPlanDay, false);
      await BrainSettings.setFlag(settings, BrainSettings.keyPlanWeek, false);
      await watches.create(
        connectionId: erp.id,
        operationName: 'list_orders',
        title: 'Open orders',
      );
      final pass = BrainPass(
        database: database,
        connector: ApiConnector(httpClient: client),
      );
      final result = await pass.run(force: true);
      expect(result.watchesChecked, 1);
      expect(result.insightsAdded, 1, reason: 'the "now watching" note');
      expect(sent, hasLength(1));
    });
  });

  // ------------------------------------------------------- migration --

  test('a v27 database upgrades to v28 and keeps its tasks', () async {
    final dir = await Directory.systemTemp.createTemp('exa_v28_');
    final path = p.join(dir.path, 'exa.db');
    final fresh = AppDatabase();
    await fresh.open(overridePath: path);
    await TaskRepository(fresh).create(title: 'Existing task');
    // Take it back to how v27 left it.
    for (final table in [
      'api_snapshots',
      'api_watches',
      'approvals',
      'insights',
      'brain_signals',
      'agent_activity',
    ]) {
      await fresh.db.execute('DROP TABLE $table');
    }
    await fresh.db.execute('ALTER TABLE tasks DROP COLUMN estimate_minutes');
    await fresh.db.execute('PRAGMA user_version = 27');
    await fresh.close();

    final db = AppDatabase();
    await db.open(overridePath: path);
    final version = await db.db.rawQuery('PRAGMA user_version');
    // v28, v29 (the fast decision log), v30 (merged split chats), v31 (saved
    // recordings) and v32 (automatic recording task proposals) run on top.
    expect(version.first.values.first, 32);
    final tables = {
      for (final row in await db.db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'table'",
      ))
        row['name'],
    };
    expect(
      tables,
      containsAll([
        'agent_activity',
        'brain_signals',
        'insights',
        'approvals',
        'api_watches',
        'api_snapshots',
      ]),
    );
    final task = (await TaskRepository(db).list()).single;
    expect(task.title, 'Existing task');
    expect(task.estimateMinutes, isNull);
    final updated = await TaskRepository(
      db,
    ).update(task.id, estimateMinutes: 45);
    expect(updated?.estimateMinutes, 45);
    await db.close();
    await dir.delete(recursive: true);
  });
}
