import 'dart:async';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import 'voice_servers.dart';

enum PlaybackResult { complete, unavailable, interrupted }

/// A single cancellable response. Each write waits for AudioTrack space
/// off the UI thread, so a fast server cannot fill the phone's memory.
class PhononPlayback {
  PhononPlayback([this._client]);
  http.Client? _client;
  static const _channel = MethodChannel('com.brightforge.exa/pcm');
  static int _serial = 0;
  final int _id = ++_serial;
  bool _stopped = false;
  bool _opened = false;

  Future<PlaybackResult> play(
    VoiceServers servers,
    String text, {
    void Function()? onFirstAudio,
  }) async {
    if (_stopped) return PlaybackResult.interrupted;
    final pooled = _client == null;
    final client = _client ??= VoiceConnections.take(servers.phonon);
    var started = false;
    try {
      await for (final chunk in servers.audio(client, text)) {
        if (_stopped) return PlaybackResult.interrupted;
        if (!started) onFirstAudio?.call();
        _opened = true;
        await _channel
            .invokeMethod<void>('write', {'id': _id, 'data': chunk})
            .timeout(const Duration(seconds: 3));
        started = true;
        if (_stopped) return PlaybackResult.interrupted;
      }
      if (_stopped) return PlaybackResult.interrupted;
      if (pooled) {
        _client = null;
        VoiceConnections.release(servers.phonon, client);
      }
      await _channel
          .invokeMethod<void>('drain', {'id': _id})
          .timeout(const Duration(seconds: 4));
      return _stopped ? PlaybackResult.interrupted : PlaybackResult.complete;
    } catch (_) {
      // Never repeat a partly spoken answer from the beginning.
      return _stopped || started
          ? PlaybackResult.interrupted
          : PlaybackResult.unavailable;
    } finally {
      await stop();
    }
  }

  Future<void> stop() async {
    if (_stopped) return;
    _stopped = true;
    _client?.close();
    if (!_opened) return;
    try {
      await _channel.invokeMethod<void>('stop', {'id': _id});
    } catch (_) {
      // The engine may already have detached.
    }
  }
}
