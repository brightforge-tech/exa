import 'package:exa_mobile/core/router.dart';
import 'package:exa_mobile/data/database/app_database.dart';
import 'package:exa_mobile/features/assistant/assistant_screen.dart';
import 'package:exa_mobile/features/recordings/recordings_list_screen.dart';
import 'package:exa_mobile/shared/providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
  });

  Future<GoRouter> pumpApp(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final database = AppDatabase();
    await tester.runAsync(
      () => database.open(overridePath: inMemoryDatabasePath),
    );
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(database),
        recordingsProvider.overrideWith((ref) async => const []),
        transcriptsProvider.overrideWith((ref) async => const []),
      ],
    );
    addTearDown(container.dispose);
    final router = container.read(routerProvider);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp.router(routerConfig: router),
      ),
    );
    await tester.pump();
    return router;
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
  }

  // Leaving the tabs unmounts the chat screen. Its dispose once threw, which
  // left the app grey until it was restarted.
  testWidgets('replacing the tabs tears the chat screen down cleanly', (
    tester,
  ) async {
    final router = await pumpApp(tester);
    expect(find.byType(AssistantScreen), findsOneWidget);

    router.go('/recordings');
    await settle(tester);
    expect(tester.takeException(), isNull);
    expect(find.byType(AssistantScreen, skipOffstage: false), findsNothing);

    router.go('/');
    await settle(tester);
    expect(tester.takeException(), isNull);
    expect(find.byType(AssistantScreen), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await settle(tester);
  });

  testWidgets('a notification opens recordings once, with Exa behind it', (
    tester,
  ) async {
    final router = await pumpApp(tester);
    openRoute(router, '/recordings');
    await settle(tester);
    openRoute(router, '/recordings');
    await settle(tester);
    expect(find.byType(RecordingsListScreen), findsOneWidget);
    expect(router.canPop(), isTrue);

    router.pop();
    await settle(tester);
    expect(find.byType(RecordingsListScreen), findsNothing);
    expect(find.byType(AssistantScreen), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await settle(tester);
  });
}
