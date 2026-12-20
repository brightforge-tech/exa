import 'dart:async';
import 'dart:convert';

import 'package:exa_mobile/services/ai_client/ai_client.dart';
import 'package:exa_mobile/services/ai_client/local_endpoint_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// A replaced turn stops using the AI server at once.
void main() {
  Future<AiResponse> ask(LocalEndpointClient client) => client.createMessage(
        apiKey: 'k',
        model: 'm',
        system: 's',
        messages: const [
          {'role': 'user', 'content': 'hi'}
        ],
      );

  test('a cancelled turn sends nothing more', () async {
    var sent = 0;
    final client = LocalEndpointClient(
        baseUrl: 'http://pc',
        httpClient: MockClient((_) async {
          sent++;
          return http.Response('{}', 200);
        }));
    final token = AiCancelToken()..cancel();
    await expectLater(AiCancelToken.run(token, () => ask(client)),
        throwsA(isA<AiCancelledException>()));
    expect(sent, 0);
  });

  test('cancelling aborts the request in flight', () async {
    final started = Completer<void>();
    final client = LocalEndpointClient(
        baseUrl: 'http://pc',
        httpClient: MockClient.streaming((request, _) async {
          started.complete();
          final abortable = request as http.Abortable;
          await abortable.abortTrigger;
          throw http.RequestAbortedException(request.url);
        }));
    final token = AiCancelToken();
    final call = AiCancelToken.run(token, () => ask(client));
    await started.future;
    token.cancel();
    await expectLater(call, throwsA(isA<AiCancelledException>()));
  });

  test('without a token, requests run as before', () async {
    final client = LocalEndpointClient(
        baseUrl: 'http://pc',
        httpClient: MockClient((_) async => http.Response(
            jsonEncode({
              'choices': [
                {
                  'message': {'role': 'assistant', 'content': 'hello'},
                  'finish_reason': 'stop'
                }
              ]
            }),
            200,
            headers: {'content-type': 'application/json'})));
    final response = await ask(client);
    expect(response.content.toString(), contains('hello'));
  });
}
