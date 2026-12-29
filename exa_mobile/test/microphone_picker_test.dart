import 'package:exa_mobile/features/settings/microphone_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const channel = MethodChannel('com.brightforge.exa/voice');

  Map<String, Object?> option(String id, String label, {bool on = true}) => {
    'id': id,
    'kind': id.split('|').first,
    'label': label,
    'connected': on,
  };

  testWidgets('lists mics, saves a choice and follows a disconnect', (
    tester,
  ) async {
    var choice = 'speaker';
    var budsOn = true;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'setMicrophone') {
        choice = (call.arguments as Map)['id'] as String;
      }
      return {
        'choice': choice,
        'active': choice.startsWith('bluetooth') && budsOn
            ? 'Galaxy Buds'
            : "the phone's back mic",
        'options': [
          option('speaker', 'Speaker mic'),
          option('phone', 'Phone mic'),
          option('bluetooth|Galaxy Buds', 'Galaxy Buds', on: budsOn),
        ],
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: SingleChildScrollView(child: MicrophonePicker())),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Phone mic'), findsOneWidget);
    expect(find.textContaining("phone's back mic"), findsOneWidget);

    await tester.tap(find.text('Galaxy Buds'));
    await tester.pumpAndSettle();
    expect(choice, 'bluetooth|Galaxy Buds');
    expect(find.text('Listening now through: Galaxy Buds'), findsOneWidget);

    budsOn = false;
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.textContaining('Not connected'), findsOneWidget);
    expect(choice, 'bluetooth|Galaxy Buds');
  });

  testWidgets('says so when the phone side is missing', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: MicrophonePicker())),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('not available'), findsOneWidget);
  });
}
