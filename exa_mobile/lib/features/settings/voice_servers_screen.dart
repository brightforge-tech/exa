import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/voice/phonon_playback.dart';
import '../../services/voice/voice_preferences.dart';
import '../../services/voice/voice_servers.dart';

class VoiceServersScreen extends StatefulWidget {
  const VoiceServersScreen({super.key});

  @override
  State<VoiceServersScreen> createState() => _VoiceServersScreenState();
}

class _VoiceServersScreenState extends State<VoiceServersScreen> {
  final _qwen = TextEditingController();
  final _qwenKey = TextEditingController();
  final _phonon = TextEditingController();
  final _phononKey = TextEditingController();
  VoiceServers? _saved;
  PhononPlayback? _playback;
  bool _busy = true;
  String? _status;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final servers = await VoicePreferences.read();
    if (!mounted) return;
    setState(() {
      _saved = servers;
      _busy = false;
    });
  }

  @override
  void dispose() {
    _playback?.stop();
    for (final field in [_qwen, _qwenKey, _phonon, _phononKey]) {
      field.dispose();
    }
    super.dispose();
  }

  // Accept the operator's two labelled URL/key pairs in either order.
  // Never display the clipboard contents or write them until Save.
  Future<void> _paste() async {
    final clip = await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted) return;
    final text = (clip?.text ?? '').replaceAll('\\', '');
    final urls = RegExp(
      r'https://[^\s]+',
    ).allMatches(text).map((m) => m[0]!).toList();
    final phonon = urls
        .where((url) => RegExp(r'/v1/?$').hasMatch(url))
        .singleOrNull;
    final qwen = urls.where((url) => url != phonon).singleOrNull;
    final phKey = RegExp(r'\bph-[\w-]+').firstMatch(text)?[0];
    final qwKey = RegExp(r'\bsk-[\w-]+').firstMatch(text)?[0];
    if (phonon == null || qwen == null || phKey == null || qwKey == null) {
      setState(
        () => _status =
            'Copy both server addresses and keys, or enter them below.',
      );
      return;
    }
    _phonon.text = phonon;
    _qwen.text = qwen;
    _phononKey.text = phKey;
    _qwenKey.text = qwKey;
    setState(() => _status = 'Check both addresses before saving.');
  }

  Future<void> _save({bool disconnect = false}) async {
    setState(() => _busy = true);
    try {
      final servers = disconnect
          ? null
          : VoiceServers(
              qwenUrl: _qwen.text,
              phononUrl: _phonon.text,
              qwenKey: _qwenKey.text,
              phononKey: _phononKey.text,
            );
      await VoicePreferences.save(servers);
      if (!mounted) return;
      _saved = servers;
      _qwenKey.clear();
      _phononKey.clear();
      _status = disconnect
          ? 'Disconnected. Exa will use the phone voice.'
          : 'Connected settings saved. Start a new voice session to use them.';
    } on FormatException catch (e) {
      _status = e.message;
    } catch (_) {
      _status = 'Could not update secure storage.';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _test({bool quick = false}) async {
    final servers = _saved!;
    setState(() {
      _busy = true;
      _status = quick
          ? 'Preparing a quick reply…'
          : 'Asking Qwen for a greeting…';
    });
    try {
      final timer = Stopwatch()..start();
      final reply = quick
          ? await VoiceTurn(servers.reply).reply('Hello Exa')
          : await servers.reply(
              'Hello Exa',
              timeout: const Duration(seconds: 15),
            );
      final qwenMs = timer.elapsedMilliseconds;
      if (!mounted) return;
      setState(() => _status = 'Playing a test with Phonon…');
      final player = _playback = PhononPlayback();
      int? audioMs;
      final result = await player.play(
        servers,
        reply ?? 'Hello from Exa.',
        onFirstAudio: () => audioMs = timer.elapsedMilliseconds,
      );
      _status = [
        if (quick)
          'Local greeting.'
        else if (reply == null)
          'Qwen did not return a greeting.'
        else
          'Qwen answered in $qwenMs ms.',
        result == PlaybackResult.complete
            ? 'Phonon played. First audio received in $audioMs ms total.'
            : 'Phonon playback failed.',
      ].join(' ');
    } finally {
      _playback = null;
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _field(
    TextEditingController controller,
    String label, {
    bool secret = false,
  }) => Padding(
    padding: const EdgeInsets.only(top: 14),
    child: TextField(
      controller: controller,
      enabled: !_busy,
      autocorrect: false,
      enableSuggestions: false,
      obscureText: secret,
      enableIMEPersonalizedLearning: false,
      keyboardType: secret ? TextInputType.visiblePassword : TextInputType.url,
      decoration: InputDecoration(
        labelText: label,
        border: const OutlineInputBorder(),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Voice servers')),
    body: ListView(
      padding: const EdgeInsets.all(20),
      children: [
        Text(
          _saved == null ? 'Connect Qwen and Phonon' : 'Voice servers enabled',
          style: Theme.of(context).textTheme.titleLarge,
        ),
        const SizedBox(height: 12),
        const Text(
          'Qwen receives short conversational turns as text. Phonon receives '
          'the text Exa reads aloud, locked or not, which may include '
          'personal information. Your existing agent handles tasks. Use '
          'servers you trust.',
        ),
        const SizedBox(height: 16),
        if (_saved == null) ...[
          OutlinedButton.icon(
            onPressed: _busy ? null : _paste,
            icon: const Icon(Icons.content_paste),
            label: const Text('Paste both server details'),
          ),
          _field(_qwen, 'Qwen HTTPS address'),
          _field(_qwenKey, 'Qwen access key', secret: true),
          _field(_phonon, 'Phonon HTTPS address ending in /v1'),
          _field(_phononKey, 'Phonon access key', secret: true),
          const SizedBox(height: 16),
          FilledButton(
            onPressed: _busy ? null : () => _save(),
            child: const Text('Save and enable'),
          ),
        ] else ...[
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text(VoiceServers.model),
            subtitle: Text(_saved!.qwen.toString()),
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Phonon 31M · English'),
            subtitle: Text(_saved!.phonon.toString()),
          ),
          FilledButton.icon(
            onPressed: _busy ? null : _test,
            icon: const Icon(Icons.volume_up_outlined),
            label: const Text('Test both servers'),
          ),
          OutlinedButton.icon(
            onPressed: _busy ? null : () => _test(quick: true),
            icon: const Icon(Icons.bolt_outlined),
            label: const Text('Test quick reply'),
          ),
          TextButton(
            onPressed: _busy ? null : () => _save(disconnect: true),
            child: const Text('Disconnect and remove keys'),
          ),
        ],
        if (_busy) const LinearProgressIndicator(),
        if (_status != null)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Text(_status!, semanticsLabel: _status),
          ),
      ],
    ),
  );
}
