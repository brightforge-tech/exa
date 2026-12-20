import 'package:exa_mobile/data/models/agent_datetime_label.dart';
import 'package:exa_mobile/data/models/task_item.dart';
import 'package:flutter_test/flutter_test.dart';

/// The AI is told which tasks are overdue rather than left to compare dates.
void main() {
  final now = DateTime.now();
  TaskItem task(String status, DateTime? due) => TaskItem(
        id: 't',
        title: 'Launch',
        status: status,
        dueAt: due,
        createdAt: now,
        updatedAt: now,
      );

  test('an open task past its due time is flagged overdue', () {
    final json = task('Pending', now.subtract(const Duration(days: 90)))
        .toAgentJson();
    expect(json['overdue'], isTrue);
  });

  test('future, undated, completed and canceled tasks are not', () {
    expect(task('Pending', now.add(const Duration(days: 2))).toAgentJson(),
        isNot(contains('overdue')));
    expect(task('Pending', null).toAgentJson(), isNot(contains('overdue')));
    final past = now.subtract(const Duration(days: 2));
    expect(task('Completed', past).toAgentJson(), isNot(contains('overdue')));
    expect(task('Canceled', past).toAgentJson(), isNot(contains('overdue')));
  });

  test('relative labels say how far a date is from now', () {
    final at = DateTime(2026, 12, 18, 20);
    String l(DateTime d) => agentRelativeLabel(d, now: at);
    expect(l(DateTime(2026, 12, 18, 9)), 'today');
    expect(l(DateTime(2026, 12, 19, 8)), 'tomorrow');
    expect(l(DateTime(2026, 12, 17, 23)), 'yesterday');
    expect(l(DateTime(2026, 12, 21)), 'in 3 days');
    expect(l(DateTime(2027, 1, 8)), 'in 3 weeks');
    expect(l(DateTime(2026, 9, 8, 18)), '3 months ago');
  });

  test('tasks carry their due date relative to now', () {
    final json = task('Pending', now.add(const Duration(days: 1))).toAgentJson();
    expect(json['due_at_relative'], anyOf('tomorrow', 'in 2 days'));
  });
}
