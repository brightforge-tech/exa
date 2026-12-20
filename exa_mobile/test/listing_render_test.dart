import 'package:exa_mobile/agent/models/agent_execution_report.dart';
import 'package:exa_mobile/agent/models/agent_ids.dart';
import 'package:exa_mobile/agent/models/tool_execution_record.dart';
import 'package:exa_mobile/agent/models/turn_contract.dart';
import 'package:exa_mobile/agent/services/deterministic_renderer.dart';
import 'package:flutter_test/flutter_test.dart';

/// Read-only listings are written in code, from the computed flags.
void main() {
  ToolExecutionRecord listed(String tool, Map<String, Object?> result) =>
      ToolExecutionRecord(
        toolCallId: 'tc_1',
        toolName: tool,
        domain: 'tasks',
        arguments: const {},
        status: ToolExecutionStatus.success,
        startedAt: DateTime.now(),
        completedAt: DateTime.now(),
        rawResult: result,
      );
  CompletionContract wants(Set<ResponseOutputType> outputs,
          {String request = 'what tasks do I have'}) =>
      CompletionContract(
        id: AgentId.contract(),
        agentTurnId: 't',
        originalRequest: request,
        domains: const {'tasks'},
        actions: const [],
        requiredOutputs: outputs,
        requiresConfirmation: false,
        requiresSynthesis: true,
        requiresVerification: false,
        createdAt: DateTime.now(),
      );
  final report = AgentExecutionReport(
    originalRequest: 'what tasks do I have',
    toolsCalled: const [],
    actionsCompleted: const [],
    actionsFailed: const [],
    tasksCreated: const [],
    eventsCreated: const [],
    eventsModified: const [],
    emailDigestItems: const [],
    filesAffected: const [],
    screensCreated: const [],
    rulesChanged: const [],
    warnings: const [],
    uncertainItems: const [],
    partialFailures: const [],
  );
  const renderer = DeterministicRenderer();
  final y = DateTime.now().year;

  test('tasks: overdue first, with how long ago', () {
    final r = renderer.render(
      contract: wants({ResponseOutputType.taskList}),
      report: report,
      records: [
        listed('list_tasks', {
          'count': 3,
          'tasks': [
            {
              'title': 'Collect board',
              'due_at_label': 'Monday, December 21, $y at 17:00',
              'due_at_relative': 'in 3 days',
            },
            {
              'title': 'Launch Pranava',
              'overdue': true,
              'priority': 'High',
              'due_at_label': 'Tuesday, September 8, $y at 18:00',
              'due_at_relative': '3 months ago',
            },
            {'title': 'Call the bank'},
          ],
        })
      ],
    )!;
    expect(r.message,
        'You have three tasks, one of them overdue. Overdue: Launch Pranava, '
        'due 3 months ago, high priority. Still to come: Collect board, due '
        'in 3 days and Call the bank. Want me to move the overdue one to '
        'tomorrow?');
    expect(r.includedOutputs, contains(ResponseOutputType.nextSteps));
  });

  test('the offer is a complete action, and only when something is overdue',
      () {
    expect(DeterministicRenderer.overdueOffer(0), isNull);
    expect(DeterministicRenderer.overdueOffer(1),
        'Want me to move the overdue one to tomorrow?');
    expect(DeterministicRenderer.overdueOffer(3),
        'Want me to move the three overdue ones to tomorrow?');
  });

  test('tasks: none at all, and none overdue', () {
    expect(
        renderer
            .render(
              contract: wants({ResponseOutputType.taskList}),
              report: report,
              records: [listed('list_tasks', {'count': 0, 'tasks': []})],
            )!
            .message,
        'You have no tasks that match.');
    final r = renderer.render(
      contract: wants({ResponseOutputType.taskList}),
      report: report,
      records: [
        listed('list_tasks', {
          'tasks': [
            {
              'title': 'Pay rent',
              'due_at_label': 'Saturday, December 19, $y at 09:00',
              'due_at_relative': 'tomorrow'
            }
          ]
        })
      ],
    )!;
    expect(r.message, 'You have one task, and none are overdue. Pay rent, due tomorrow.');
  });

  test('tasks: "include the overdue ones" is still answered by the listing',
      () {
    final r = renderer.render(
      contract: wants({
        ResponseOutputType.taskList,
        ResponseOutputType.warningList,
        ResponseOutputType.attentionItems,
      }),
      report: report,
      records: [
        listed('list_tasks', {
          'tasks': [
            {
              'title': 'Launch Pranava',
              'overdue': true,
              'due_at_label': 'Tuesday, September 8, $y at 18:00',
              'due_at_relative': '3 months ago',
            },
          ]
        })
      ],
    );
    expect(r, isNotNull);
    expect(r!.includedOutputs, contains(ResponseOutputType.warningList));
    expect(r.message, contains('overdue'));
  });

  test('warnings from anything but the task list still go to the model', () {
    final r = renderer.render(
      contract: wants({ResponseOutputType.warningList}),
      report: report,
      records: [
        listed('list_schedule', {
          'items': [
            {'title': 'Dentist', 'start_at_label': 'Monday', 'start_at_relative': 'in 3 days'}
          ]
        })
      ],
    );
    expect(r?.includedOutputs.contains(ResponseOutputType.warningList) ?? false,
        isFalse);
  });

  test('schedule: far dates by date, near ones by distance', () {
    final r = renderer.render(
      contract: wants({ResponseOutputType.meetingList}),
      report: report,
      records: [
        listed('list_schedule', {
          'events': [
            {
              'title': 'Dentist',
              'start_at_label': 'Friday, December 18, $y at 10:00',
              'start_at_relative': 'today',
              'location': 'Arima'
            },
            {
              'title': 'Board review',
              'start_at_label': 'Monday, January 11, ${y + 1} at 09:00',
              'start_at_relative': 'in 3 weeks'
            },
          ],
          'reminders': [],
        })
      ],
    )!;
    expect(
        r.message,
        'You have two things on your schedule: Dentist, today at 10:00, at '
        'Arima and Board review, Monday, January 11, ${y + 1} at 09:00.');
  });

  test('anything wanting analysis still goes to the model', () {
    expect(
        renderer.render(
          contract: wants(
              {ResponseOutputType.taskList, ResponseOutputType.recommendation},
              request: 'what tasks do I have, and which should I drop?'),
          report: report,
          records: [listed('list_tasks', {'tasks': []})],
        ),
        isNull);
  });

  // Seen with the real router: "what tasks do I have this week? and include
  // the overdue ones" became two list_tasks calls - this week, and overdue.
  test('two lookups of the task list are one listing, each task once', () {
    final week = {
      'id': 'a',
      'title': 'Book the car service',
      'due_at_label': 'Monday, December 21, $y at 09:00',
      'due_at_relative': 'in 2 days',
    };
    final overdue = {
      'id': 'b',
      'title': 'Send the Dawson invoice',
      'overdue': true,
      'due_at_label': 'Wednesday, December 16, $y at 09:00',
      'due_at_relative': '3 days ago',
    };
    final r = renderer.render(
      contract: wants({ResponseOutputType.taskList}),
      report: report,
      records: [
        listed('list_tasks', {
          'count': 2,
          'tasks': [week, overdue],
        }),
        listed('list_tasks', {
          'count': 1,
          'tasks': [overdue],
        }),
      ],
    )!;
    expect(r.kind, 'task_list');
    expect(
        r.message,
        'You have two tasks, one of them overdue. Overdue: Send the Dawson '
        'invoice, due 3 days ago. Still to come: Book the car service, due in '
        '2 days. Want me to move the overdue one to tomorrow?');
    expect(r.named, ['Send the Dawson invoice', 'Book the car service']);
  });

  test('a listing joined with something else still goes to the model', () {
    expect(
        renderer.render(
          contract: wants({ResponseOutputType.meetingList}),
          report: report,
          records: [
            listed('list_schedule', {
              'events': [
                {'id': 'e', 'title': 'Dentist'}
              ],
              'reminders': [
                {'id': 'r', 'title': 'Call Pat'}
              ],
            }),
            listed('list_schedule', {'events': <Object>[]}),
          ],
        ),
        isNull);
  });

  test('a summary of the task list is the listing; of anything else, not',
      () {
    final tasks = renderer.render(
      contract: wants({ResponseOutputType.taskList, ResponseOutputType.summary}),
      report: report,
      records: [
        listed('list_tasks', {
          'tasks': [
            {'id': 'a', 'title': 'Call the bank'}
          ],
        })
      ],
    );
    expect(tasks?.kind, 'task_list');
    expect(tasks!.includedOutputs, contains(ResponseOutputType.summary));
    // The orchestrator uses a rendering only when it claims every output.
    final schedule = renderer.render(
          contract: wants(
              {ResponseOutputType.meetingList, ResponseOutputType.summary}),
          report: report,
          records: [
            listed('list_schedule', {
              'events': [
                {'id': 'e', 'title': 'Dentist'}
              ],
            })
          ],
        )!;
    expect(schedule.includedOutputs,
        isNot(contains(ResponseOutputType.summary)));
  });

  // Seen on the phone: the router added next steps nobody asked for.
  test('advice the request never asked for does not stop a listing', () {
    final records = [
      listed('list_tasks', {
        'tasks': [
          {'id': 'a', 'title': 'Call the bank'}
        ],
      })
    ];
    final outputs = {
      ResponseOutputType.taskList,
      ResponseOutputType.attentionItems,
      ResponseOutputType.nextSteps,
    };
    final r = renderer.render(
      contract: wants(outputs,
          request: 'What tasks do I have this week? And include the overdue '
              'ones'),
      report: report,
      records: records,
    )!;
    expect(r.kind, 'task_list');
    expect(r.includedOutputs, containsAll(outputs));
    expect(
        renderer.render(
          contract: wants(outputs,
              request: 'What tasks do I have, and what should I do first?'),
          report: report,
          records: records,
        ),
        isNull,
        reason: 'they asked what to do: the model answers that');
  });

  test('advice is never waived when something was changed', () {
    expect(
        DeterministicRenderer.unaskedAdvice(
            {ResponseOutputType.recommendation}, 'should I move it?'),
        isEmpty);
    expect(
        DeterministicRenderer.unaskedAdvice(
            {ResponseOutputType.rundown, ResponseOutputType.taskList},
            'what is on my list'),
        {ResponseOutputType.rundown});
  });
}
