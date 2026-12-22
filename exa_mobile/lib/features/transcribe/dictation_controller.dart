import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'dictation_engine.dart';

/// State for continuous, long-form dictation into a document.
///
/// [committed] holds finished segments (and any text the editor seeds back
/// in after a manual edit); [partial] is the live, in-progress words of the
/// current segment. [fullText] is what the editor renders while listening.
class DictationState {
  final String committed;
  final String partial;
  final bool listening;
  final bool available;
  final String? error;

  const DictationState({
    this.committed = '',
    this.partial = '',
    this.listening = false,
    this.available = false,
    this.error,
  });

  String get fullText {
    if (partial.isEmpty) return committed;
    if (committed.isEmpty) return partial;
    return '$committed $partial';
  }

  DictationState copyWith({
    String? committed,
    String? partial,
    bool? listening,
    bool? available,
    String? error,
    bool clearError = false,
  }) => DictationState(
    committed: committed ?? this.committed,
    partial: partial ?? this.partial,
    listening: listening ?? this.listening,
    available: available ?? this.available,
    error: clearError ? null : (error ?? this.error),
  );
}

/// Drives the best available recognizer for open-ended dictation.
///
/// The on-device models are used when
/// available; otherwise Android's recognizer runs through
/// [SpeechToTextDictationSource]. In both cases finished segments are appended
/// to [DictationState.committed], the live partial never replaces them, and a
/// restart or engine switch keeps everything already dictated. Seeded text
/// (manual edits made between recordings) stays at the front.
class DictationController extends StateNotifier<DictationState> {
  DictationController({
    DictationSourceFactory? native,
    DictationSourceFactory? fallback,
  }) : _nativeFactory = native ?? _defaultNative,
       _fallbackFactory = fallback,
       super(const DictationState());

  static Future<DictationSource?> _defaultNative() =>
      NativeDictationSource.open();

  final DictationSourceFactory? _nativeFactory;
  final DictationSourceFactory? _fallbackFactory;

  /// speech_to_text keeps one platform recognizer per instance; reuse it
  /// across Record/Stop presses so initialization happens only once.
  SpeechToTextDictationSource? _reusableFallback;

  DictationSource? _source;
  bool _wantListening = false;
  bool _sourceIsFallback = false;
  int _generation = 0;

  static String _join(String first, String second) {
    final a = first.trim();
    final b = second.trim();
    if (a.isEmpty) return b;
    if (b.isEmpty) return a;
    return '$a $b';
  }

  /// Seed the committed buffer from the current document text so a resumed
  /// dictation appends after it rather than starting from scratch (e.g. after
  /// the user hand-edits the text between recordings).
  void setCommitted(String text) {
    state = state.copyWith(committed: text.trim(), partial: '');
  }

  bool _isCurrent(int generation) =>
      mounted && _wantListening && generation == _generation;

  Future<void> start() async {
    if (_wantListening || state.listening) return;
    _wantListening = true;
    final generation = ++_generation;
    state = state.copyWith(listening: true, available: true, clearError: true);
    await _startBestSource(generation);
  }

  Future<void> _startBestSource(int generation) async {
    // Prefer the bundled model: one continuous session, with no Android speech-session churn.
    var source = await _openPrimary();
    if (!_isCurrent(generation)) {
      await _safeStop(source);
      return;
    }
    if (source != null &&
        await _startOpened(source, generation, isFallback: false)) {
      return;
    }
    if (!_isCurrent(generation)) return;

    source = await _openFallback();
    if (!_isCurrent(generation)) {
      await _safeStop(source);
      return;
    }
    if (source != null &&
        await _startOpened(source, generation, isFallback: true)) {
      return;
    }
    if (!_isCurrent(generation)) return;

    _wantListening = false;
    state = state.copyWith(
      listening: false,
      available: false,
      error: 'Voice input is unavailable - check the microphone permission.',
    );
  }

  Future<DictationSource?> _openPrimary() async {
    try {
      return await _nativeFactory?.call();
    } catch (_) {
      return null;
    }
  }

  Future<DictationSource?> _openFallback() async {
    final factory = _fallbackFactory;
    if (factory != null) {
      try {
        return await factory();
      } catch (_) {
        return null;
      }
    }
    try {
      return _reusableFallback ??= SpeechToTextDictationSource();
    } catch (_) {
      return null;
    }
  }

  Future<bool> _startOpened(
    DictationSource source,
    int generation, {
    required bool isFallback,
  }) async {
    // Set before start(): the native adapter can replay queued segments
    // synchronously inside start(), and those callbacks must be accepted.
    _source = source;
    _sourceIsFallback = isFallback;
    bool started = false;
    try {
      started = await source.start(
        onEvent: (event) {
          if (!_isCurrent(generation) || _source != source) return;
          _apply(event);
        },
        onFailed: () => _onSourceFailed(source, generation),
      );
    } catch (_) {
      started = false;
    }
    if (!started) {
      if (_source == source) _source = null;
      await _safeStop(source);
      return false;
    }
    if (!_isCurrent(generation)) {
      // The user stopped while start() was awaiting; release the recorder.
      if (_source == source) _source = null;
      await _safeStop(source);
      return false;
    }
    // If onFailed fired synchronously inside start(), it already took over
    // switching engines. Either way this attempt is now owned; don't open a
    // second fallback concurrently.
    return true;
  }

  void _apply(DictationEvent event) {
    if (!mounted) return;
    if (event is DictationPartial) {
      state = state.copyWith(partial: event.text.trim());
      return;
    }
    final words = event.text.trim();
    if (words.isEmpty) return;
    state = state.copyWith(
      committed: _join(state.committed, words),
      partial: '',
    );
  }

  void _bankPartial() {
    final trailing = state.partial.trim();
    if (trailing.isEmpty) {
      if (state.partial.isNotEmpty) state = state.copyWith(partial: '');
      return;
    }
    state = state.copyWith(
      committed: _join(state.committed, trailing),
      partial: '',
    );
  }

  void _onSourceFailed(DictationSource source, int generation) {
    if (!_isCurrent(generation) || _source != source) return;
    // Preserve rough words from the engine that failed before the next
    // engine starts a fresh segment.
    _bankPartial();
    final wasFallback = _sourceIsFallback;
    _source = null;
    unawaited(_switchAfterFailure(source, generation, wasFallback));
  }

  Future<void> _switchAfterFailure(
    DictationSource source,
    int generation,
    bool wasFallback,
  ) async {
    await _safeStop(source);
    if (!_isCurrent(generation)) return;

    if (!wasFallback) {
      final fallback = await _openFallback();
      if (!_isCurrent(generation)) {
        await _safeStop(fallback);
        return;
      }
      if (fallback != null &&
          await _startOpened(fallback, generation, isFallback: true)) {
        return;
      }
      if (!_isCurrent(generation)) return;
    }

    _wantListening = false;
    if (mounted) {
      state = state.copyWith(
        listening: false,
        available: false,
        error: wasFallback
            ? 'Speech recognition stopped unexpectedly. Tap Record to try '
                  'again.'
            : 'Voice input is unavailable - check the microphone permission.',
      );
    }
  }

  Future<void> stop() async {
    if (!_wantListening && !state.listening && _source == null) return;
    _wantListening = false;
    _generation++;
    final source = _source;
    _source = null;

    // Commit the trailing partial in the same update as listening:false. The
    // editor mirrors this final state too, so words not yet finalized before
    // Stop are never lost.
    if (mounted) {
      final trailing = state.partial.trim();
      state = state.copyWith(
        committed: trailing.isEmpty
            ? state.committed
            : _join(state.committed, trailing),
        partial: '',
        listening: false,
      );
    }
    await _safeStop(source);
  }

  Future<void> _safeStop(DictationSource? source) async {
    if (source == null) return;
    try {
      await source.stop();
    } catch (_) {
      // Releasing an already-ended recorder is harmless.
    }
  }

  @override
  void dispose() {
    _wantListening = false;
    _generation++;
    final source = _source;
    _source = null;
    unawaited(_safeStop(source));
    super.dispose();
  }
}
