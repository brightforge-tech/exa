import 'dart:convert';

import 'package:exa_mobile/agent/brain/brain_pass.dart';
import 'package:exa_mobile/agent/brain/brain_settings.dart';
import 'package:exa_mobile/agent/brain/fast_decisions.dart';
import 'package:exa_mobile/agent/brain/task_signals.dart';
import 'package:exa_mobile/data/database/app_database.dart';
import 'package:exa_mobile/data/models/brain_signal.dart';
import 'package:exa_mobile/data/models/insight.dart';
import 'package:exa_mobile/data/repositories/brain_signal_repository.dart';
import 'package:exa_mobile/data/repositories/diagnostics_repository.dart';
import 'package:exa_mobile/data/repositories/insight_repository.dart';
import 'package:exa_mobile/data/repositories/settings_repository.dart';
import 'package:exa_mobile/data/repositories/system_one_decision_repository.dart';
import 'package:exa_mobile/data/repositories/task_repository.dart';
import 'package:exa_mobile/services/ai_client/system_one_client.dart';
import 'package:exa_mobile/services/api/api_watch_runner.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// The fast decision layer: a System One model (Kev, or Jev) answering
/// typed questions with a probability, between the code that notices and
/// the model call that judges.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late AppDatabase database;

  setUp(() async {
    database = AppDatabase();
    await database.open(overridePath: inMemoryDatabasePath);
  });

  tearDown(() async {
    await database.close();
  });

  /// A System One server whose every yes/no answer is [noul] (or what
  /// [noulFor] says for the state), and whose every choice is [choice].
  /// Records what it was asked.
  ({MockClient http, List<Map<String, Object?>> asked}) server({
    double noul = 0.5,
    double Function(String state)? noulFor,
    String? choice,
    double choiceP = 0.9,
    int status = 200,
  }) {
    final asked = <Map<String, Object?>>[];
    final mock = MockClient((request) async {
      final body = jsonDecode(request.body) as Map<String, Object?>;
      asked.add({...body, '_auth': request.headers['authorization']});
      if (status != 200) return http.Response('{"detail":"no"}', status);
      final questions = (body['questions'] as Map).cast<String, Object?>();
      final state = '${body['state']}';
      return http.Response(
        jsonEncode({
          'model': 'kev-latest',
          'latency_ms': 12.5,
          'answers': {
            for (final e in questions.entries)
              e.key: (e.value as Map)['type'] == 'choice'
                  ? {
                      'type': 'choice',
                      'choice': choice,
                      'confidence': 0.5,
                      'probabilities': {'$choice': choiceP},
                    }
                  : {'type': 'noul', 'noul': noulFor?.call(state) ?? noul},
          },
        }),
        200,
      );
    });
    return (http: mock, asked: asked);
  }

  FastDecisions fast(MockClient mock, {String mode = FastDecisions.modeObserve}) =>
      FastDecisions(
        client: SystemOneClient(
            baseUrl: 'http://pc:8008/', apiKey: 'k', httpClient: mock),
        log: SystemOneDecisionRepository(database),
        diagnostics: DiagnosticsRepository(database),
        tasks: TaskRepository(database),
        mode: mode,
      );

  BrainSignal watchChange(String key, Map<String, Object?> changes) =>
      BrainSignal(
        key: key,
        source: 'watch:w1',
        kind: ApiWatchRunner.kindChange,
        title: 'Open orders in Shop: 1 changed.',
        data: {
          'watch': 'Open orders',
          'connection': 'shop',
          'changed_count': 1,
          'changed': [
            {'id': '1038', 'changes': changes},
          ],
        },
        persistent: false,
      );

  group('the client', () {
    test('sends typed questions with the key, and reads typed answers',
        () async {
      final s = server(noul: 0.93, choice: 'returns', choiceP: 0.47);
      final client = SystemOneClient(
          baseUrl: 'http://pc:8008/', apiKey: 'secret', httpClient: s.http);
      final result = await client.decide(state: 'Shoes arrived late', questions: {
        'escalate': const NoulQuestion('Escalate?', yesMeans: 'Angry'),
        'team': const ChoiceQuestion('Which team?', {'returns': null}),
      });
      expect(result.answers['escalate']!.noul, 0.93);
      expect(result.answers['team']!.choice, 'returns');
      expect(result.answers['team']!.choiceProbability, 0.47);
      expect(result.latencyMs, 12.5);
      final sent = s.asked.single;
      expect(sent['_auth'], 'Bearer secret');
      expect(sent['state'], 'Shoes arrived late');
      final questions = sent['questions'] as Map;
      expect(questions['escalate'],
          {'type': 'noul', 'instructions': 'Escalate?', 'criteria': {'true': 'Angry'}});
      expect((questions['team'] as Map)['type'], 'choice');
    });

    test('a refused request is an error that says why', () async {
      final s = server(status: 401);
      final client =
          SystemOneClient(baseUrl: 'http://pc:8008', httpClient: s.http);
      await expectLater(
        client.decide(state: 'x', questions: {'q': const NoulQuestion('q?')}),
        throwsA(isA<SystemOneException>()
            .having((e) => e.statusCode, 'statusCode', 401)),
      );
    });

    test('not configured means no client', () async {
      expect(await SystemOneClient.fromSettings(SettingsRepository(database)),
          isNull);
    });
  });

  group('describing facts', () {
    test('a watch change is one plain sentence per record', () {
      final text = FastDecisions.describeWatchChange(watchChange('w', {
        'status': {'from': 'paid', 'to': 'refunded'},
      }));
      expect(text,
          "In the watch 'Open orders' (shop): Record 1038 changed: status went "
          'from paid to refunded.');
    });

    test('times are worked out in code, never left to the model', () {
      expect(FastDecisions.inAbout(const Duration(hours: 30)),
          'in about 30 hours');
      expect(FastDecisions.inAbout(const Duration(hours: 60)),
          'in about 3 days');
      expect(FastDecisions.inAbout(const Duration(minutes: 20)),
          'in about 20 minutes');
      expect(FastDecisions.inAbout(const Duration(minutes: -5)), 'now');
    });
  });

  group('the gate', () {
    test('asks one fact per call, and only of kinds it may set aside',
        () async {
      final s = server(noul: 0.9);
      final overdue = BrainSignal(
          key: 'o', source: 'tasks', kind: TaskSignals.kindOverdue, title: 'x');
      final noise = watchChange('n', {
        'last_synced': {'from': '07:00', 'to': '08:00'},
      });
      final result = await fast(s.http, mode: FastDecisions.modeAct)
          .gate([overdue, noise]);
      // Overdue work is never asked about, whatever the model would say.
      expect(s.asked, hasLength(1));
      expect('${s.asked.single['state']}', contains('last_synced'));
      expect(result.kept.map((x) => x.key), ['o']);
      expect(result.dropped.map((x) => x.key), ['n']);
    });

    test('observing records the decision but changes nothing', () async {
      final s = server(noul: 0.9);
      final noise = watchChange('n', {
        'etag': {'from': 'a', 'to': 'b'},
      });
      final result = await fast(s.http).gate([noise]);
      expect(result.kept.single.key, 'n');
      expect(result.dropped, isEmpty);
      final logged = await SystemOneDecisionRepository(database).list();
      expect(logged.single.purpose, FastDecisions.purposeNoise);
      expect(logged.single.subject, 'n');
      expect(logged.single.probability, 0.9);
      expect(logged.single.applied, isFalse);
    });

    test('a real change is kept even when acting', () async {
      final s = server(noul: 0.15);
      final result = await fast(s.http, mode: FastDecisions.modeAct).gate([
        watchChange('r', {
          'status': {'from': 'paid', 'to': 'refunded'},
        }),
      ]);
      expect(result.kept.single.key, 'r');
    });

    test('a task fact that can wait is set aside only below the line',
        () async {
      final tasks = TaskRepository(database);
      final task = await tasks.create(title: 'Tidy the garage');
      BrainSignal stale(String key) => BrainSignal(
            key: key,
            source: 'tasks',
            kind: TaskSignals.kindStale,
            title: 'stale',
            refs: {'task': [task.id]},
            data: const {'days_untouched': 21},
          );
      final low = server(noul: 0.2);
      final dropped = await fast(low.http, mode: FastDecisions.modeAct)
          .gate([stale('a')]);
      expect(dropped.dropped, hasLength(1));
      expect('${low.asked.single['state']}',
          "Task 'Tidy the garage' (normal priority) has no due date and has "
          'not been touched for 21 days.');
      final unsure = server(noul: 0.4);
      final kept = await fast(unsure.http, mode: FastDecisions.modeAct)
          .gate([stale('b')]);
      expect(kept.kept, hasLength(1));
    });

    test('a model that is down is asked once, and everything is kept',
        () async {
      var calls = 0;
      final mock = MockClient((_) async {
        calls++;
        throw http.ClientException('connection refused');
      });
      final f = fast(mock, mode: FastDecisions.modeAct);
      final result = await f.gate([
        watchChange('a', {'etag': {'from': 1, 'to': 2}}),
        watchChange('b', {'etag': {'from': 1, 'to': 2}}),
      ]);
      expect(calls, 1);
      expect(f.isDown, isTrue);
      expect(result.kept, hasLength(2));
      final events = await database.db.query('diagnostic_events',
          where: 'code = ?', whereArgs: ['SYSTEM_ONE_UNAVAILABLE']);
      expect(events, hasLength(1));
    });
  });

  group('duplicates', () {
    test('candidates share words first, and never include the task itself',
        () async {
      final tasks = TaskRepository(database);
      final a = await tasks.create(title: 'Book MOT for the van');
      final b = await tasks.create(title: 'Order packing tape');
      final fresh = await tasks.create(title: "Get the van's MOT booked");
      final ranked = FastDecisions.rankCandidates(
          fresh, await tasks.list(openOnly: true));
      expect(ranked.map((t) => t.id), [a.id, b.id]);
    });

    test('a confident match names the task; "none" or doubt names nothing',
        () async {
      final tasks = TaskRepository(database);
      final a = await tasks.create(title: 'Book MOT for the van');
      final fresh = await tasks.create(title: "Get the van's MOT booked");
      final open = await tasks.list(openOnly: true);

      final sure = server(choice: 't1', choiceP: 0.9);
      final match = await fast(sure.http).duplicateOf(fresh, open);
      expect(match!.other.id, a.id);
      final options =
          ((sure.asked.single['questions'] as Map)['q'] as Map)['criteria'];
      expect(options, {
        't1': 'Book MOT for the van',
        'none': 'None of these: it is a different piece of work',
      });

      final doubtful = server(choice: 't1', choiceP: 0.5);
      expect(await fast(doubtful.http).duplicateOf(fresh, open), isNull);
      final none = server(choice: 'none', choiceP: 0.95);
      expect(await fast(none.http).duplicateOf(fresh, open), isNull);
    });
  });

  group('questions', () {
    test('a guess is recorded and nothing else', () async {
      final s = server(choice: 'Email', choiceP: 0.81);
      final question = Insight(
        id: 'i1',
        kind: Insight.kindQuestion,
        title: 'Call the customer or email them?',
        source: 'brain',
        options: const ['Call', 'Email'],
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      );
      await fast(s.http, mode: FastDecisions.modeAct).guessAnswer(question);
      final logged = await SystemOneDecisionRepository(database).list();
      expect(logged.single.subject, 'i1');
      expect(logged.single.answer, 'Email');
      expect(logged.single.applied, isFalse);
    });
  });

  group('in the thinking pass', () {
    Future<void> quietPlans() async {
      final settings = SettingsRepository(database);
      await BrainSettings.setFlag(settings, BrainSettings.keyPlanDay, false);
      await BrainSettings.setFlag(settings, BrainSettings.keyPlanWeek, false);
    }

    test('acting, noise is set aside before judgement and overdue is not',
        () async {
      await quietPlans();
      await SettingsRepository(database)
          .setValue(FastDecisions.keyMode, FastDecisions.modeAct);
      await TaskRepository(database).create(
          title: 'File VAT',
          dueAt: DateTime.now().subtract(const Duration(days: 1)));
      await BrainSignalRepository(database).record(watchChange('watch:w1:s2', {
        'last_synced': {'from': '07:00', 'to': '08:00'},
      }));
      final s = server(noul: 0.9);
      final result = await BrainPass(
        database: database,
        systemOne: SystemOneClient(baseUrl: 'http://pc:8008', httpClient: s.http),
      ).run();
      expect(result.setAside, 1);
      final open = await InsightRepository(database).listOpen();
      expect(open.single.title, contains('File VAT'));
    });

    test('a likely duplicate becomes a signal, checked once', () async {
      await quietPlans();
      final tasks = TaskRepository(database);
      await tasks.create(title: 'Book MOT for the van');
      await tasks.create(title: "Get the van's MOT booked");
      final s = server(choice: 't1', choiceP: 0.9);
      BrainPass pass() => BrainPass(
            database: database,
            systemOne:
                SystemOneClient(baseUrl: 'http://pc:8008', httpClient: s.http),
          );
      final first = await pass().run();
      expect(first.duplicatesFound, greaterThanOrEqualTo(1));
      final open = await InsightRepository(database).listOpen();
      expect(open.map((i) => i.title).join('\n'), contains('same work'));
      final asked = s.asked.length;
      await pass().run(force: true);
      // Nothing new since the last check: no duplicate questions again.
      expect(
          s.asked.skip(asked).where((a) =>
              '${a['state']}'.startsWith('New task')),
          isEmpty);
    });

    test('a new task is also weighed against one finished this week',
        () async {
      await quietPlans();
      final tasks = TaskRepository(database);
      final done = await tasks.create(title: 'Book MOT for the van');
      await tasks.complete(done.id);
      final fresh = await tasks.create(title: "Get the van's MOT booked");
      final s = server(choice: 't1', choiceP: 0.9);
      final result = await BrainPass(
        database: database,
        systemOne:
            SystemOneClient(baseUrl: 'http://pc:8008', httpClient: s.http),
      ).run();

      expect(result.duplicatesFound, 1);
      final signal = FastDecisions.duplicateSignal(
          fresh, (await tasks.getById(done.id))!, 0.9);
      expect(signal.title, contains('already done'));
      expect(
          ((signal.data['existing_task'] as Map)['completed']), isTrue);
    });

    test('with the model down the pass runs exactly as without one',
        () async {
      await quietPlans();
      await TaskRepository(database).create(
          title: 'File VAT',
          dueAt: DateTime.now().subtract(const Duration(days: 1)));
      final down = MockClient(
          (_) async => throw http.ClientException('connection refused'));
      final result = await BrainPass(
        database: database,
        systemOne: SystemOneClient(baseUrl: 'http://pc:8008', httpClient: down),
      ).run();
      expect(result.ran, isTrue);
      expect(result.insightsAdded, 1);
      expect(result.setAside, 0);
    });
  });
}
