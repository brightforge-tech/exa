import 'dart:async';

import 'package:exa_voice/exa_voice.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'core/router.dart';
import 'features/assistant/today_panel.dart';
import 'features/settings/pending_approvals_screen.dart';
import 'services/notifications/notification_service.dart';
import 'services/overlay/overlay_controller.dart';
import 'shared/providers.dart';
import 'shared/theme/exa_theme.dart';

class ExaApp extends ConsumerStatefulWidget {
  const ExaApp({super.key});

  @override
  ConsumerState<ExaApp> createState() => _ExaAppState();
}

class _ExaAppState extends ConsumerState<ExaApp> with WidgetsBindingObserver {
  StreamSubscription<String>? _tapRoutesSubscription;
  bool _syncingRecordings = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Notification taps deep-link into the app while it is alive.
    _tapRoutesSubscription = notificationTapRoutes.stream.listen((route) {
      openRoute(ref.read(routerProvider), route);
      // Tapping a brief notification lands on the Exa tab - pin it to the
      // newest message.
      if (route == '/') {
        ref.read(assistantVisitTickProvider.notifier).state++;
      }
    });
    // Pushed by native when a notification action lands on an already-running
    // app; the resume poll below covers cold and background starts.
    ref
        .read(overlayControllerProvider)
        .onLaunchActionPushed(_consumeOverlayRoute);
    _consumeOverlayRoute();
    unawaited(_syncRecordings());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // The overlay panel's "open in app" hand-off arrives via the launch
    // intent; pick it up whenever we come to the foreground. Recording saves
    // also land while Exa is backgrounded, so drain them here too.
    if (state == AppLifecycleState.resumed) {
      _consumeOverlayRoute();
      unawaited(_syncRecordings());
    }
  }

  /// Reconciles the opt-in with the native foreground service and moves
  /// finalized conversations/calls/voice notes into the library. A native
  /// "Stop recording" from the notification is treated as the user turning
  /// the setting off; otherwise SQLite holds the preference and is pushed to
  /// the service. Never throws into the UI.
  Future<void> _syncRecordings() async {
    if (_syncingRecordings) return;
    _syncingRecordings = true;
    try {
      final settings = ref.read(settingsRepositoryProvider);
      final desired = await settings.recordingsEnabled();
      const voice = ExaVoice();
      var status = await voice.status();
      if (status.isAvailable) {
        if (desired) {
          if (status.recordingSet && !status.recordingEnabled) {
            // The user stopped it natively; don't restart it behind their back.
            await settings.setRecordingsEnabled(false);
          } else if (!status.recordingEnabled) {
            status = await voice.setRecordingEnabled(true);
          }
        } else if (status.recordingEnabled) {
          status = await voice.setRecordingEnabled(false);
        }
        if (status.isAvailable &&
            status.recordingEnabled &&
            !status.wakeRunning) {
          // Foreground service may have been killed by the system.
          await voice.ensureWakeWord();
        }
      }
      await ref.read(recordingIngestServiceProvider).sync();
      // Best-effort follow-up: automatic transcription and task proposals.
      try {
        await ref.read(recordingFollowupServiceProvider).sync();
      } catch (_) {}
      if (mounted) {
        ref.invalidate(recordingsProvider);
        ref.invalidate(recordingsUnseenCountProvider);
        ref.invalidate(todayDashboardProvider);
        ref.invalidate(waitingApprovalsProvider);
        ref.invalidate(pendingApprovalCountProvider);
      }
    } catch (_) {
      // Recording sync is best effort; the app keeps working without it.
    } finally {
      _syncingRecordings = false;
    }
  }

  Future<void> _consumeOverlayRoute() async {
    final controller = ref.read(overlayControllerProvider);
    final route = await controller.consumeLaunchRoute();
    if (mounted && route != null && route.isNotEmpty) {
      openRoute(ref.read(routerProvider), route);
      if (route == '/') {
        ref.read(assistantVisitTickProvider.notifier).state++;
      }
    }
    // A feature to open on top of the route: Voice starts listening in the
    // assistant, Snippet drives the bubble's screen capture, Chat is just the
    // assistant (already handled by the route).
    final action = await controller.consumeLaunchAction();
    if (!mounted || action == null || action.isEmpty) return;
    switch (action) {
      case 'voice':
        ref.read(routerProvider).go('/');
        ref.read(assistantVisitTickProvider.notifier).state++;
        ref.read(assistantVoiceRequestProvider.notifier).state++;
      case 'snippet':
        // Best effort: needs the bubble enabled (it is, if this came from its
        // notification). Falls back to the assistant, already open.
        unawaited(controller.openOverlayPanel('snippet'));
      case 'chat':
        ref.read(routerProvider).go('/');
        ref.read(assistantVisitTickProvider.notifier).state++;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _tapRoutesSubscription?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final router = ref.watch(routerProvider);
    return MaterialApp.router(
      title: 'Exa',
      debugShowCheckedModeBanner: false,
      // "Midnight" - dark-first. A light counterpart drops in later.
      theme: buildExaDarkTheme(),
      darkTheme: buildExaDarkTheme(),
      themeMode: ThemeMode.dark,
      routerConfig: router,
    );
  }
}
