import 'package:exa_mobile/data/models/recording.dart';
import 'package:exa_mobile/features/recordings/recordings_list_screen.dart';
import 'package:exa_mobile/features/settings/ai_provider_screen.dart';
import 'package:exa_mobile/features/settings/pending_approvals_screen.dart';
import 'package:exa_mobile/features/settings/settings_screen.dart';
import 'package:exa_mobile/shared/providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

Recording _recording(String id, String status, {String? text}) {
  final at = DateTime(2026, 12, 22, 10);
  return Recording(
    id: id,
    source: Recording.sourceConversation,
    audioPath: '/recordings/$id.wav',
    durationMs: 2000,
    sizeBytes: 64044,
    startedAt: at,
    endedAt: at,
    transcriptStatus: status,
    transcriptText: text,
    createdAt: at,
    updatedAt: at,
  );
}

void main() {
  Future<void> pump(WidgetTester tester, Widget screen) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          recordingsProvider.overrideWith(
            (ref) async => [
              _recording(
                'a',
                Recording.statusDone,
                text: 'Send the quote on Friday.',
              ),
              _recording('b', Recording.statusEmpty),
              _recording('c', Recording.statusEmpty),
            ],
          ),
          transcriptsProvider.overrideWith((ref) async => const []),
          hasApiKeyProvider.overrideWith((ref) async => false),
          modelProvider.overrideWith((ref) async => 'model'),
          aiProviderProvider.overrideWith((ref) async => 'remote'),
          calendarSyncSettingsProvider.overrideWith(
            (ref) async => (false, false),
          ),
          pendingApprovalCountProvider.overrideWith((ref) async => 0),
        ],
        child: MaterialApp(home: screen),
      ),
    );
    await tester.pump();
    await tester.pump();
  }

  testWidgets('recordings without words are folded into one row', (
    tester,
  ) async {
    await pump(tester, const RecordingsListScreen());
    expect(find.text('Send the quote on Friday.'), findsOneWidget);
    // Titled by what was said, not by a second "Conversation".
    expect(find.text('Conversation'), findsNothing);
    expect(find.text('2 recordings with no words'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('dictated transcripts share the screen', (tester) async {
    await pump(tester, const RecordingsListScreen(showDictated: true));
    expect(find.text('No transcripts yet'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the main settings list is short', (tester) async {
    await pump(tester, const SettingsScreen());
    for (final title in ['Approvals', 'AI', 'Voice & recording']) {
      expect(find.text(title), findsOneWidget);
    }
    for (final group in SettingsGroup.values) {
      expect(find.text(group.title), findsOneWidget);
    }
    expect(find.text('Scheduled jobs'), findsNothing);
    expect(find.text('Needs an API key'), findsOneWidget);
  });

  testWidgets('every former setting is still reachable from a group', (
    tester,
  ) async {
    const expected = {
      SettingsGroup.ai: ['AI provider', 'Model', 'Memory', 'Agent behaviors'],
      SettingsGroup.automation: [
        'Proactive Exa',
        'Scheduled jobs',
        'Workflows',
      ],
      SettingsGroup.connections: ['Mail accounts', 'Chat apps', 'Files'],
      SettingsGroup.phone: ['Exa bubble', 'Phone access', 'Device control'],
      SettingsGroup.privacy: ['Agent permissions', 'Clear all data'],
    };
    for (final entry in expected.entries) {
      await pump(tester, SettingsScreen(group: entry.key));
      for (final title in entry.value) {
        expect(find.text(title), findsOneWidget, reason: title);
      }
    }
  });
}
