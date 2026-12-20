import 'package:exa_mobile/agent/tools/tool_domains.dart';
import 'package:exa_mobile/services/ai_client/ai_client.dart';
import 'package:exa_mobile/services/ai_client/local_endpoint_client.dart';
import 'package:exa_mobile/services/ai_client/model_calls.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUp(() => ModelCalls.adaptive = true);
  tearDown(() => ModelCalls.adaptive = true);

  Map<String, Object?> body() => LocalEndpointClient(baseUrl: 'http://localhost').buildBody(
        model: 'm',
        system: 's',
        messages: const [
          {'role': 'user', 'content': 'hi'},
        ],
        tools: null,
        maxTokens: 64,
        stream: false,
      );

  group('every kind of call carries its own thinking level', () {
    test('the table', () {
      expect(ModelCall.route.effort, ReasoningEffort.none);
      expect(ModelCall.actEveryday.effort, ReasoningEffort.low);
      expect(ModelCall.actComplex.effort, ReasoningEffort.high);
      expect(ModelCall.writeReply.effort, ReasoningEffort.low);
      expect(ModelCall.repairReply.effort, ReasoningEffort.high);
      expect(ModelCall.proactiveThinking.effort, ReasoningEffort.high);
      expect(ModelCall.digest.effort, ReasoningEffort.low);
    });

    test('the level reaches the request sent to the server', () async {
      expect(body().containsKey('reasoning_effort'), isFalse);
      await ModelCalls.run(ModelCall.writeReply, () async {
        expect(body()['reasoning_effort'], 'low');
      });
      await ModelCalls.run(ModelCall.actComplex, () async {
        expect(body()['reasoning_effort'], 'high');
      });
    });

    test('a level the enclosing job chose is kept', () async {
      await ReasoningEffort.run(ModelCall.digest.effort, () async {
        await ModelCalls.run(ModelCall.actComplex, () async {
          expect(body()['reasoning_effort'], 'low');
        });
      });
    });

    test('switched off, calls keep the server default', () async {
      ModelCalls.adaptive = false;
      await ModelCalls.run(ModelCall.writeReply, () async {
        expect(body().containsKey('reasoning_effort'), isFalse);
      });
    });
  });

  group('tool steps', () {
    ModelCall step(Set<String>? domains, {bool escalated = false}) =>
        ModelCalls.toolStep(escalated: escalated, domains: domains);

    test('everyday areas are short steps', () {
      expect(step({ToolDomains.core, ToolDomains.calendar}),
          ModelCall.actEveryday);
      expect(step({ToolDomains.messages, ToolDomains.tasks}),
          ModelCall.actEveryday);
    });

    test('building apps, APIs, workflows and the web are complex', () {
      for (final domain in [
        ToolDomains.dynamicUi,
        ToolDomains.integrations,
        ToolDomains.backgroundJobs,
        ToolDomains.behaviorRules,
        ToolDomains.files,
        ToolDomains.web,
        ToolDomains.browser,
        ToolDomains.screen,
      ]) {
        expect(step({ToolDomains.core, domain}), ModelCall.actComplex,
            reason: domain);
      }
    });

    test('escalated or unscoped requests are complex', () {
      expect(step({ToolDomains.tasks}, escalated: true), ModelCall.actComplex);
      expect(step(null), ModelCall.actComplex);
    });
  });
}
