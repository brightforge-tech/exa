import 'dart:async';

import 'package:exa_voice/exa_voice.dart';
import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../services/voice/native_listening.dart';
import '../../services/voice/speech_profile.dart';
import '../../services/voice/utterance_listener.dart';

class SpeechProfileScreen extends StatefulWidget {
  const SpeechProfileScreen({super.key});

  @override
  State<SpeechProfileScreen> createState() => _SpeechProfileScreenState();
}

class _SpeechProfileScreenState extends State<SpeechProfileScreen>
    with WidgetsBindingObserver {
  static const _voice = ExaVoice();
  final _pairs = TextEditingController();
  final _correctionFocus = FocusNode();
  final _sample = TextEditingController();
  bool _trinidadian = false;
  bool _places = false;
  bool _savedPlaces = false;
  bool _nativeAvailable = false;
  bool _loading = true;
  bool _saving = false;
  bool _practicing = false;
  String? _error;
  UtteranceListener? _listener;
  NativeListening? _mic;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  Future<void> _load() async {
    final profile = await SpeechProfile.read();
    final available = NativeListening.enabled && await _voice.hasNativeAsr();
    final places = available && await _voice.localPlaceNames() == true;
    if (!mounted) return;
    setState(() {
      _trinidadian = profile.trinidadian;
      _pairs.text = profile.pairs;
      _nativeAvailable = available;
      _savedPlaces = _places = places;
      _loading = false;
    });
  }

  SpeechProfile get _profile => SpeechProfile(
    trinidadian: _trinidadian,
    corrections: SpeechProfile.parsePairs(_pairs.text),
  );

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final profile = _profile;
      await profile.save();
      if (_places != _savedPlaces &&
          await _voice.localPlaceNames(enabled: _places) != _places) {
        throw const FormatException(
          'Corrections saved. Could not update place names.',
        );
      }
      _savedPlaces = _places;
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Saved for your next conversation.')),
        );
      }
    } on FormatException catch (e) {
      _error = e.message;
    } catch (_) {
      _error = 'Could not save your speech settings. Please try again.';
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _stop() {
    _listener?.cancel();
    unawaited(_mic?.close());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _stop();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stop();
    _pairs.dispose();
    _correctionFocus.dispose();
    _sample.dispose();
    super.dispose();
  }

  Future<void> _practice() async {
    setState(() {
      _practicing = true;
      _error = null;
    });
    NativeListening? mic;
    try {
      if (!await Permission.microphone.request().isGranted) {
        _error = 'Allow microphone access to practice.';
        return;
      }
      if (!mounted ||
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
        return;
      }
      mic = await NativeListening.practice(_voice);
      if (mic == null) {
        _error =
            'Microphone unavailable. End any active conversation and try again.';
        return;
      }
      if (!mounted ||
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
        return;
      }
      _mic = mic;
      final listener = UtteranceListener(
        mic,
        maxLength: const Duration(seconds: 25),
      );
      _listener = listener;
      unawaited(mic.failed.then((_) => listener.cancel()));
      setState(() => _sample.clear());
      final heard = await listener.listen(
        onWords: (text) {
          if (mounted) setState(() => _sample.text = text);
        },
      );
      if (mounted && heard == null && _sample.text.isEmpty) {
        _error = 'No speech recognized. Try again or type what Exa heard.';
      }
    } catch (_) {
      _error = 'Practice unavailable. You can still type a sample.';
    } finally {
      await mic?.close();
      _mic = null;
      _listener = null;
      if (mounted) setState(() => _practicing = false);
    }
  }

  void _teach() {
    final text = _sample.text.trim();
    final previous = _pairs.text.trimRight();
    _pairs.text = previous.isEmpty ? '$text = ' : '$previous\n$text = ';
    _pairs.selection = TextSelection.collapsed(offset: _pairs.text.length);
    _correctionFocus.requestFocus();
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final busy = _saving || _practicing;
    String? preview;
    String? invalid;
    try {
      preview = _profile.interpret(_sample.text);
    } on FormatException catch (e) {
      invalid = e.message;
    }
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('Speech recognition')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : SafeArea(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Text(
                      'For voice sessions and headset conversations. Dictation and spoken approvals keep their original wording.',
                    ),
                    SwitchListTile.adaptive(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Trinidadian English'),
                      subtitle: const Text(
                        'Understand common requests and wait longer after unfinished phrases like “remind meh to”.',
                      ),
                      value: _trinidadian,
                      onChanged: busy
                          ? null
                          : (value) => setState(() => _trinidadian = value),
                    ),
                    if (_nativeAvailable)
                      SwitchListTile.adaptive(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Trinidad and Tobago place names'),
                        subtitle: const Text(
                          'Give names like Chaguanas and Piarco extra weight on the phone. May use more processing power. Save before testing.',
                        ),
                        value: _places,
                        onChanged: busy
                            ? null
                            : (value) => setState(() => _places = value),
                      ),
                    const Divider(),
                    Text('Try a phrase', style: theme.textTheme.titleMedium),
                    const SizedBox(height: 6),
                    const Text(
                      'Speak at your normal speed or type a sample. Practice stays here. No actions run and no audio is saved.',
                    ),
                    if (_nativeAvailable)
                      OutlinedButton.icon(
                        onPressed: _saving
                            ? null
                            : _practicing
                            ? (_listener == null ? null : _stop)
                            : _practice,
                        icon: Icon(_practicing ? Icons.stop : Icons.mic),
                        label: Text(
                          _practicing
                              ? (_listener == null
                                    ? 'Starting…'
                                    : 'Listening… Stop')
                              : 'Practice on this phone',
                        ),
                      ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _sample,
                      enabled: !busy,
                      maxLines: 3,
                      minLines: 1,
                      decoration: const InputDecoration(
                        labelText: 'What Exa heard',
                        hintText: 'Wah ah have to do today?',
                      ),
                      onChanged: (_) => setState(() {}),
                    ),
                    if (preview != null && preview.trim().isNotEmpty) ...[
                      const SizedBox(height: 12),
                      Text(
                        'Exa understands',
                        style: theme.textTheme.labelLarge,
                      ),
                      SelectableText(preview),
                      TextButton(
                        onPressed: busy ? null : _teach,
                        child: const Text('Use this phrase in a correction'),
                      ),
                    ],
                    const SizedBox(height: 20),
                    Text(
                      'Personal corrections',
                      style: theme.textTheme.titleMedium,
                    ),
                    const Text(
                      'One per line. Put what Exa heard first, then = and what you meant. Matches inside longer requests too. Remove a line to forget it.',
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      key: const ValueKey('corrections'),
                      controller: _pairs,
                      focusNode: _correctionFocus,
                      enabled: !busy,
                      autocorrect: false,
                      minLines: 3,
                      maxLines: 8,
                      decoration: InputDecoration(
                        hintText: 'pee arco = Piarco',
                        errorText: invalid,
                        errorMaxLines: 3,
                      ),
                      onChanged: (_) => setState(() => _error = null),
                    ),
                    if (_error != null)
                      Text(
                        _error!,
                        style: TextStyle(color: theme.colorScheme.error),
                      ),
                    const SizedBox(height: 16),
                    FilledButton(
                      onPressed: busy || invalid != null ? null : _save,
                      child: const Text('Save'),
                    ),
                  ],
                ),
              ),
            ),
    );
  }
}
