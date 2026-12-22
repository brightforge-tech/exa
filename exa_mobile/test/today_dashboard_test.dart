import 'package:exa_mobile/data/database/app_database.dart';
import 'package:exa_mobile/data/models/approval.dart';
import 'package:exa_mobile/data/repositories/approval_repository.dart';
import 'package:exa_mobile/data/repositories/email_repository.dart';
import 'package:exa_mobile/data/repositories/reminder_repository.dart';
import 'package:exa_mobile/data/repositories/schedule_repository.dart';
import 'package:exa_mobile/data/repositories/task_repository.dart';
import 'package:exa_mobile/features/assistant/today_panel.dart';
import 'package:exa_mobile/shared/providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late AppDatabase database;
  late ProviderContainer container;

  setUp(() async {
    database = AppDatabase();
    await database.open(overridePath: inMemoryDatabasePath);
    container = ProviderContainer(
      overrides: [appDatabaseProvider.overrideWithValue(database)],
    );
  });

  tearDown(() {
    container.dispose();
    return database.close();
  });

  test('todayDashboardProvider buckets the day correctly', () async {
    final now = DateTime.now();
    final startOfDay = DateTime(now.year, now.month, now.day);

    // Overdue task (due yesterday), due-today task (due late today).
    await TaskRepository(database).create(
      title: 'Pay rent',
      dueAt: startOfDay.subtract(const Duration(hours: 6)),
    );
    await TaskRepository(database).create(
      title: 'Submit report',
      dueAt: startOfDay.add(const Duration(hours: 23, minutes: 59)),
    );
    // An event today.
    await ScheduleRepository(database).create(
      title: 'Standup',
      startAt: startOfDay.add(const Duration(hours: 9)),
    );
    // A daily reminder anchored today -> occurs today.
    await ReminderRepository(database).create(
      title: 'Take meds',
      remindAt: startOfDay.add(const Duration(hours: 8)),
      recurrenceRule: 'daily',
    );
    // An undigested email.
    await EmailRepository(database).add(subject: 'Invoice', body: 'Due soon.');

    final dashboard = await container.read(todayDashboardProvider.future);

    expect(dashboard.isEmpty, isFalse);
    expect(dashboard.overdue, hasLength(1));
    expect(dashboard.overdue.first.title, 'Pay rent');
    expect(dashboard.dueToday.map((t) => t.title), contains('Submit report'));
    // The overdue task must not be double-counted in due-today.
    expect(dashboard.dueToday.any((t) => t.title == 'Pay rent'), isFalse);
    expect(dashboard.events, hasLength(1));
    expect(dashboard.reminders, hasLength(1));
    expect(dashboard.reminders.first.key.title, 'Take meds');
    expect(dashboard.undigestedEmails, hasLength(1));
    expect(dashboard.scheduleCount, 2); // 1 event + 1 reminder
  });

  test('todayDashboardProvider is empty on a clear day', () async {
    final dashboard = await container.read(todayDashboardProvider.future);
    expect(dashboard.isEmpty, isTrue);
  });

  test('todayDashboardProvider surfaces proposed recording tasks', () async {
    final approvals = ApprovalRepository(database);
    final now = DateTime.now();
    await approvals.propose(
      Approval(
        id: 'rec-task',
        title: 'Send the quote',
        reason: 'Suggested from call "Call with Nils"',
        source: Approval.sourceRecording,
        signalKind: Approval.recordingTaskKind,
        actions: const [
          ProposedAction(
            tool: 'create_task',
            label: 'Create task',
            input: {'title': 'Send the quote', 'priority': 'High'},
          ),
        ],
        refs: const {
          'recordings': ['r1'],
        },
        externalContent: true,
        dedupeKey: 'recording_task:r1:1',
        createdAt: now,
        expiresAt: now.add(const Duration(days: 7)),
      ),
    );
    // A different kind of approval still counts, but is not listed as a
    // recording task proposal.
    await approvals.propose(
      Approval(
        id: 'brain-task',
        title: 'Plan the week',
        source: Approval.sourceBrain,
        actions: const [
          ProposedAction(tool: 'create_task', input: {'title': 'Plan'}),
        ],
        dedupeKey: 'brain:1',
        createdAt: now,
      ),
    );

    final dashboard = await container.read(todayDashboardProvider.future);
    expect(dashboard.isEmpty, isFalse);
    expect(dashboard.waitingApprovals, 2);
    expect(dashboard.proposedRecordingTasks, hasLength(1));
    expect(dashboard.proposedRecordingTasks.single.title, 'Send the quote');
    expect(
      dashboard.proposedRecordingTasks.single.reason,
      contains('Call with Nils'),
    );
  });

  testWidgets('Today dropdown lists proposed tasks with tasks and reminders', (
    tester,
  ) async {
    final now = DateTime.now();
    final startOfDay = DateTime(now.year, now.month, now.day);
    await tester.runAsync(() async {
      await TaskRepository(database).create(
        title: 'Pay rent',
        dueAt: startOfDay.add(const Duration(hours: 23, minutes: 59)),
      );
      await ReminderRepository(database).create(
        title: 'Take meds',
        remindAt: startOfDay.add(const Duration(hours: 8)),
        recurrenceRule: 'daily',
      );
      await ApprovalRepository(database).propose(
        Approval(
          id: 'rec-task',
          title: 'Send the quote',
          reason: 'Suggested from call "Call with Nils"',
          source: Approval.sourceRecording,
          signalKind: Approval.recordingTaskKind,
          actions: const [
            ProposedAction(
              tool: 'create_task',
              input: {'title': 'Send the quote'},
            ),
          ],
          refs: const {
            'recordings': ['r1'],
          },
          externalContent: true,
          dedupeKey: 'recording_task:r1:2',
          createdAt: now,
          expiresAt: now.add(const Duration(days: 7)),
        ),
      );
    });

    await tester.pumpWidget(
      ProviderScope(
        overrides: [appDatabaseProvider.overrideWithValue(database)],
        child: MaterialApp(
          home: Scaffold(
            body: TodayPanel(onOpenRoute: (_) {}, onDigestEmails: () {}),
          ),
        ),
      ),
    );
    // sqflite FFI futures need real-async windows in testWidgets; pumpAndSettle
    // alone keeps FakeAsync from seeing them complete.
    for (var attempt = 0; attempt < 20; attempt++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump();
      if (find.text('ACTION ITEMS').evaluate().isNotEmpty) break;
    }

    expect(find.text('Today'), findsOneWidget);
    expect(find.text('ACTION ITEMS'), findsOneWidget);
    expect(find.text('Send the quote'), findsOneWidget);
    expect(find.text('Pay rent'), findsOneWidget);
    expect(find.text('Take meds'), findsOneWidget);
    expect(find.textContaining('1 to approve'), findsOneWidget);
  });
}
