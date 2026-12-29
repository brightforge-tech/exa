import 'dart:async';

import 'package:exa_voice/exa_voice.dart';
import 'package:flutter/material.dart';

import '../../shared/theme/exa_theme.dart';

/// Chooses the microphone every Exa audio feature listens through. Headsets
/// and watches come and go, so the list refreshes while it is on screen.
class MicrophonePicker extends StatefulWidget {
  const MicrophonePicker({super.key});

  @override
  State<MicrophonePicker> createState() => _MicrophonePickerState();
}

class _MicrophonePickerState extends State<MicrophonePicker> {
  static const _voice = ExaVoice();

  Microphones? _mics;
  Timer? _timer;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _refresh();
    _timer = Timer.periodic(const Duration(seconds: 2), (_) => _refresh());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    final mics = await _voice.microphones();
    // An answer from before a tap must not undo it on screen.
    if (mounted && !_saving) setState(() => _mics = mics);
  }

  Future<void> _choose(String? id) async {
    if (id == null || _saving) return;
    _saving = true;
    try {
      final mics = await _voice.setMicrophone(id);
      if (mounted && mics != null) setState(() => _mics = mics);
    } finally {
      _saving = false;
    }
  }

  static String _hint(Microphone mic) {
    if (!mic.connected) {
      return 'Not connected. Exa uses the speaker mic until it is back.';
    }
    return switch (mic.kind) {
      'speaker' => 'Hears you from across the room',
      'phone' => 'The normal call mic, best held close',
      'bluetooth' =>
        'Exa also speaks through it. It stays in call mode while '
            'Exa listens, so music sounds worse and its battery drains faster.',
      _ => 'Plugged in',
    };
  }

  static IconData _icon(String kind) => switch (kind) {
    'speaker' => Icons.speaker_phone,
    'phone' => Icons.smartphone,
    'bluetooth' => Icons.bluetooth_audio,
    'usb' => Icons.usb,
    _ => Icons.headset_mic,
  };

  @override
  Widget build(BuildContext context) {
    final small = Theme.of(
      context,
    ).textTheme.bodySmall?.copyWith(color: ExaColors.textSecondary);
    final mics = _mics;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Text(
            mics == null
                ? 'Microphone choice is not available on this device.'
                : 'Used for the wake phrase, conversations, dictation and '
                      'recordings. A headset or watch appears here once it is '
                      'connected for calls. During a phone call, the call '
                      'keeps its own mic.',
            style: small,
          ),
        ),
        if (mics != null)
          RadioGroup<String>(
            groupValue: mics.choice,
            onChanged: _choose,
            child: Column(
              children: [
                for (final mic in mics.options)
                  RadioListTile<String>(
                    value: mic.id,
                    title: Text(mic.label),
                    subtitle: Text(_hint(mic)),
                    secondary: Icon(_icon(mic.kind)),
                  ),
              ],
            ),
          ),
        if (mics?.active case final active?)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Text('Listening now through: $active', style: small),
          ),
      ],
    );
  }
}
