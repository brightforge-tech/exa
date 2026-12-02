import 'package:exa_mobile/agent/models/tool_execution_record.dart';
import 'package:exa_mobile/agent/models/turn_contract.dart';
import 'package:exa_mobile/agent/services/draft_delivery.dart';
import 'package:exa_mobile/agent/services/execution_report_builder.dart';
import 'package:exa_mobile/agent/services/recovered_failures.dart';
import 'package:flutter_test/flutter_test.dart';

var _next = 0;

ToolExecutionRecord record(
  String toolName, {
  ToolExecutionStatus status = ToolExecutionStatus.success,
  Map<String, Object?> arguments = const {},
  Object? rawResult,
  String? errorMessage,
  bool isControlPlane = false,
}) =>
    ToolExecutionRecord(
      toolCallId: 'toolu_${_next++}',
      toolName: toolName,
      domain: 'integrations',
      arguments: arguments,
      status: status,
      startedAt: DateTime(2026, 12, 1, 20, 41),
      completedAt: DateTime(2026, 12, 1, 20, 41, 1),
      isControlPlane: isControlPlane,
      rawResult: rawResult,
      errorMessage: errorMessage,
    );

const _erp = {'connection': 'brightforge_erp'};

/// The turn from the device: a wrong operation name first, then the tool
/// list, then two pages of unpaid invoices.
List<ToolExecutionRecord> invoiceTurn() => [
      record('query_api',
          status: ToolExecutionStatus.failure,
          arguments: {..._erp, 'operation': 'list_api_operations'},
          errorMessage: 'Brightforge ERP has no enabled operation '
              '"list_api_operations".'),
      record('expand_tools', isControlPlane: true),
      record('list_api_operations',
          arguments: _erp, rawResult: {'operations': []}),
      record('query_api',
          arguments: {
            ..._erp,
            'operation': 'list_invoices',
            'params': {'unpaid': true},
          },
          rawResult: {
            'status': 200,
            'result': {
              'data': [
                {'invoice_number': 'INV-000474', 'amount_due': 1000},
              ],
            },
          }),
      record('query_api',
          arguments: {
            ..._erp,
            'operation': 'list_invoices',
            'params': {'unpaid': true, 'page': 2},
          },
          rawResult: {
            'status': 200,
            'result': {
              'data': [
                {'invoice_number': 'INV-000107', 'amount_due': 1000},
              ],
            },
          }),
    ];

CompletionContract contract({bool queryDone = true}) => CompletionContract(
      id: 'contract_1',
      agentTurnId: 'turn_1',
      originalRequest: 'whats the total on outstanding invoices',
      domains: const {'integrations'},
      actions: [
        ContractAction(
          id: 'a1',
          description: 'query_api',
          expectedToolNames: const ['query_api'],
          status: queryDone
              ? ContractItemStatus.completed
              : ContractItemStatus.failed,
        ),
      ],
      requiredOutputs: const {},
      requiresConfirmation: false,
      requiresSynthesis: true,
      requiresVerification: true,
      createdAt: DateTime(2026, 12, 1, 20, 41),
    );

const draft = 'You have two unpaid invoices in Brightforge ERP, totalling '
    '2,000: INV-000474 and INV-000107, 1,000 each.';

void main() {
  group('RecoveredFailures', () {
    test('a failed lookup put right later in the turn is recovered', () {
      final records = invoiceTurn();
      expect(RecoveredFailures.idsIn(records), {records.first.toolCallId});
    });

    test('a failure with nothing after it is not recovered', () {
      final records = invoiceTurn().take(3).toList();
      expect(RecoveredFailures.idsIn(records), isEmpty);
    });

    test('success on a different connection does not recover it', () {
      final records = [
        invoiceTurn().first,
        record('query_api', arguments: {
          'connection': 'other_crm',
          'operation': 'list_invoices',
        }, rawResult: {'status': 200}),
      ];
      expect(RecoveredFailures.idsIn(records), isEmpty);
    });

    test('a failed send is never excused, even if a later one worked', () {
      final records = [
        record('send_api_request',
            status: ToolExecutionStatus.failure,
            arguments: {..._erp, 'operation': 'send_invoice'}),
        record('send_api_request',
            arguments: {..._erp, 'operation': 'send_invoice'},
            rawResult: {'status': 200}),
      ];
      expect(RecoveredFailures.idsIn(records), isEmpty);
    });

    test('a declined call is the user\'s decision, not a recovery', () {
      final records = [
        record('query_api',
            status: ToolExecutionStatus.denied, arguments: _erp),
        record('query_api', arguments: _erp, rawResult: {'status': 200}),
      ];
      expect(RecoveredFailures.idsIn(records), isEmpty);
    });
  });

  test('the report does not list a recovered lookup as failed', () {
    final report = const ExecutionReportBuilder().build(
      originalRequest: 'whats the total on outstanding invoices',
      records: invoiceTurn(),
    );
    expect(report.hasFailures, isFalse);
    expect(report.actionsFailed, isEmpty);
  });

  test('an unrecovered lookup is still reported as failed', () {
    final report = const ExecutionReportBuilder().build(
      originalRequest: 'whats the total on outstanding invoices',
      records: invoiceTurn().take(3).toList(),
    );
    expect(report.hasFailures, isTrue);
  });

  group('DraftDelivery', () {
    String? reason(List<ToolExecutionRecord> records, {bool done = true}) {
      final report = const ExecutionReportBuilder().build(
          originalRequest: 'whats the total on outstanding invoices',
          records: records);
      return const DraftDelivery().reasonToRewrite(
        draft: draft,
        request: 'whats the total on outstanding invoices',
        contract: contract(queryDone: done),
        report: report,
        records: records,
        toolNames: const ['query_api', 'list_api_operations', 'expand_tools'],
      );
    }

    test('the draft with the invoices in it is delivered as written', () {
      expect(reason(invoiceTurn()), isNull);
    });

    test('a turn whose only lookup failed is still rewritten', () {
      expect(reason(invoiceTurn().take(3).toList(), done: false),
          'tool_failed');
    });
  });
}
