import 'package:exa_mobile/features/transcribe/dictation_controller.dart';
import 'package:exa_mobile/features/transcribe/dictation_engine.dart';
import 'package:exa_mobile/features/transcribe/transcribe_editor_screen.dart';
import 'package:exa_mobile/shared/providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class FakeDictationSource implements DictationSource {
  void Function(DictationEvent event)? _onEvent;
  bool started = false;

  @override
  Future<bool> start({
    required void Function(DictationEvent event) onEvent,
    required void Function() onFailed,
  }) async {
    _onEvent = onEvent;
    started = true;
    return true;
  }

  void partial(String text) => _onEvent?.call(DictationPartial(text));
  void finalWords(String text) => _onEvent?.call(DictationFinal(text));

  @override
  Future<void> stop() async {
    started = false;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const permissionsChannel = MethodChannel(
    'flutter.baseflow.com/permissions/methods',
  );
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  void mockPermission(int status) {
    messenger.setMockMethodCallHandler(permissionsChannel, (call) async {
      if (call.method == 'requestPermissions') {
        final requested = (call.arguments as List).cast<int>();
        return <int, int>{for (final value in requested) value: status};
      }
      if (call.method == 'checkPermissionStatus') return status;
      return null;
    });
  }

  tearDown(() => messenger.setMockMethodCallHandler(permissionsChannel, null));

  Future<List<FakeDictationSource>> pumpEditor(WidgetTester tester) async {
    final sources = <FakeDictationSource>[];
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          dictationControllerProvider.overrideWith((ref) {
            return DictationController(
              native: () async {
                final source = FakeDictationSource();
                sources.add(source);
                return source;
              },
              fallback: () async => null,
            );
          }),
        ],
        child: const MaterialApp(home: TranscribeEditorScreen()),
      ),
    );
    await tester.pump();
    return sources;
  }

  TextField docField(WidgetTester tester) =>
      tester.widget<TextField>(find.byType(TextField).at(1));

  testWidgets('new sentences append instead of erasing previous ones', (
    tester,
  ) async {
    mockPermission(1);
    final sources = await pumpEditor(tester);

    await tester.tap(find.text('Record'));
    await tester.pump();
    await tester.pump();
    expect(sources, hasLength(1));
    final source = sources.single;

    source.finalWords('First sentence.');
    await tester.pump();
    expect(docField(tester).controller!.text, 'First sentence.');

    source.partial('Second');
    await tester.pump();
    expect(docField(tester).controller!.text, 'First sentence. Second');

    source.finalWords('Second sentence.');
    await tester.pump();
    expect(
      docField(tester).controller!.text,
      'First sentence. Second sentence.',
    );

    await tester.tap(find.text('Stop'));
    await tester.pump();
    expect(
      docField(tester).controller!.text,
      'First sentence. Second sentence.',
    );
  });

  testWidgets('manual edits stay and later dictation appends after them', (
    tester,
  ) async {
    mockPermission(1);
    final sources = await pumpEditor(tester);

    await tester.tap(find.text('Record'));
    await tester.pump();
    await tester.pump();
    final first = sources.single;
    first.partial('trailing words');
    await tester.pump();
    await tester.tap(find.text('Stop'));
    await tester.pump();
    expect(docField(tester).controller!.text, 'trailing words');

    await tester.enterText(find.byType(TextField).at(1), 'Edited by hand');
    await tester.pump();
    expect(docField(tester).controller!.text, 'Edited by hand');

    await tester.tap(find.text('Record'));
    await tester.pump();
    await tester.pump();
    expect(sources, hasLength(2));
    sources.last.finalWords('spoken after edit.');
    await tester.pump();
    expect(
      docField(tester).controller!.text,
      'Edited by hand spoken after edit.',
    );
  });

  testWidgets('denied microphone permission never starts dictation', (
    tester,
  ) async {
    mockPermission(0);
    final sources = await pumpEditor(tester);

    await tester.tap(find.text('Record'));
    await tester.pump();
    await tester.pump();

    expect(sources, isEmpty);
    expect(find.text('Allow microphone access to record.'), findsOneWidget);
  });
}
