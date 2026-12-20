import 'package:exa_voice/exa_voice.dart';
import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../services/voice/wake_phrase.dart';

/// "Teach Exa your voice": the user says the wake phrase a few times, and
/// each take the listener would have missed is learned as a pronunciation
/// of its own. Returns the new status when something was saved.
Future<VoiceStatus?> showWakeTraining(
    BuildContext context, VoiceStatus status) {
  return showDialog<VoiceStatus>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _WakeTraining(status: status),
  );
}

class _WakeTraining extends StatefulWidget {
  const _WakeTraining({required this.status});

  final VoiceStatus status;

  @override
  State<_WakeTraining> createState() => _WakeTrainingState();
}

enum _Take { waiting, listening, alreadyHeard, learned, tooQuiet, unclear }

class _WakeTrainingState extends State<_WakeTraining> {
  static const _voice = ExaVoice();
  static const _takes = 3;

  final _results = <_Take>[];
  final _learned = <String>[];
  bool _running = false;
  bool _saving = false;
  String? _error;

  String get _phrase => widget.status.wakePhrase;

  Future<void> _start() async {
    if (!await Permission.microphone.request().isGranted) {
      setState(() => _error = 'Allow microphone access to teach Exa.');
      return;
    }
    setState(() {
      _running = true;
      _error = null;
      _results.clear();
      _learned.clear();
    });
    for (var i = 0; i < _takes && mounted; i++) {
      setState(() => _results.add(_Take.listening));
      // A moment between takes, so the last one's tail is not recorded.
      await Future<void>.delayed(const Duration(milliseconds: 400));
      final take = await _voice.learnWakeWord();
      if (!mounted) return;
      if (take.error != null) {
        setState(() {
          _results.removeLast();
          _error = take.error;
          _running = false;
        });
        return;
      }
      final _Take outcome;
      if (take.peak < 0.02) {
        outcome = _Take.tooQuiet;
      } else if (take.woke) {
        outcome = _Take.alreadyHeard;
      } else if (take.tokens.isEmpty) {
        outcome = _Take.unclear;
      } else {
        outcome = _Take.learned;
        _learned.add(take.tokens);
      }
      setState(() => _results[_results.length - 1] = outcome);
    }
    if (mounted) setState(() => _running = false);
  }

  Future<void> _save() async {
    setState(() => _saving = true);
    final built = WakePhrase.forPhrase(
      _phrase,
      learned: [
        ...WakePhrase.learnedFrom(widget.status.wakeKeywords),
        ..._learned,
      ],
    ).value;
    if (built == null) {
      setState(() {
        _saving = false;
        _error = 'Could not use what was heard. Try again.';
      });
      return;
    }
    final status = await _voice.configureWakeWord(
        phrase: built.phrase, keywords: built.keywords);
    if (mounted) Navigator.of(context).pop(status);
  }

  String _label(_Take take) => switch (take) {
        _Take.waiting => '',
        _Take.listening => 'Say "$_phrase" now',
        _Take.alreadyHeard => 'Heard: Exa already wakes for this',
        _Take.learned => 'Learned: Exa will wake for this now',
        _Take.tooQuiet => 'Too quiet: hold the phone closer',
        _Take.unclear => 'Not clear enough: try again',
      };

  IconData _icon(_Take take) => switch (take) {
        _Take.listening => Icons.mic,
        _Take.alreadyHeard || _Take.learned => Icons.check_circle,
        _ => Icons.error_outline,
      };

  @override
  Widget build(BuildContext context) {
    final done = !_running && _results.length == _takes;
    return AlertDialog(
      title: const Text('Teach Exa your voice'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Say "$_phrase" the way you normally do, $_takes times, '
              'one at a time. Exa learns the ones it would have missed.'),
          const SizedBox(height: 12),
          for (final (i, take) in _results.indexed)
            ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: Icon(_icon(take)),
              title: Text('${i + 1}. ${_label(take)}'),
            ),
          if (done && _learned.isEmpty &&
              _results.every((t) => t == _Take.alreadyHeard))
            const Text('Exa already hears you well. Nothing to change.'),
          if (_error != null)
            Text(_error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error)),
        ],
      ),
      actions: [
        TextButton(
          onPressed: _running || _saving
              ? null
              : () => Navigator.of(context).pop(),
          child: Text(done && _learned.isEmpty ? 'Close' : 'Cancel'),
        ),
        if (!done)
          FilledButton(
            onPressed: _running ? null : _start,
            child: Text(_running ? 'Listening…' : 'Start'),
          )
        else if (_learned.isNotEmpty)
          FilledButton(
            onPressed: _saving ? null : _save,
            child: const Text('Save'),
          )
        else
          FilledButton(onPressed: _start, child: const Text('Try again')),
      ],
    );
  }
}
