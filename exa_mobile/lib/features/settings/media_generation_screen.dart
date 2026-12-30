import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/repositories/settings_repository.dart';
import '../../shared/providers.dart';

final mediaBaseUrlProvider = FutureProvider.autoDispose<String>(
  (ref) => ref.watch(settingsRepositoryProvider).getMediaBaseUrl(),
);
final mediaImageModelProvider = FutureProvider.autoDispose<String>(
  (ref) => ref.watch(settingsRepositoryProvider).getMediaImageModel(),
);
final mediaVideoModelProvider = FutureProvider.autoDispose<String>(
  (ref) => ref.watch(settingsRepositoryProvider).getMediaVideoModel(),
);
final hasMediaKeyProvider = FutureProvider.autoDispose<bool>(
  (ref) => ref.watch(settingsRepositoryProvider).hasMediaApiKey(),
);

/// Settings > Media generation: where "generate an image" and "make a
/// video" go. The chat AI provider cannot do this - Claude and DeepSeek
/// have no image or video endpoints - so media has its own OpenAI-
/// compatible endpoint and key. Defaults are OpenAI; any compatible
/// server implementing `/images/generations` and/or `/videos` works
/// by changing the base URL.
class MediaGenerationScreen extends ConsumerWidget {
  const MediaGenerationScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.read(settingsRepositoryProvider);
    final baseUrl =
        ref.watch(mediaBaseUrlProvider).value ??
        SettingsRepository.defaultMediaBaseUrl;
    final imageModel =
        ref.watch(mediaImageModelProvider).value ??
        SettingsRepository.defaultMediaImageModel;
    final videoModel =
        ref.watch(mediaVideoModelProvider).value ??
        SettingsRepository.defaultMediaVideoModel;
    final hasKey = ref.watch(hasMediaKeyProvider).value ?? false;

    return Scaffold(
      appBar: AppBar(title: const Text('Media generation')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(
            hasKey
                ? 'Ready. Ask Exa to "generate an image of ..." or '
                      '"make a video of ..." and the result is saved as a '
                      'file in this chat.'
                : 'Not set up yet. Add a media API key below and Exa can '
                      'generate images and videos when you ask. This key is '
                      'separate from your chat AI key, which cannot generate '
                      'media.',
          ),
          const SizedBox(height: 16),
          _Field(
            label: 'API key',
            hint: hasKey ? 'Saved (stored in secure storage)' : 'sk-...',
            obscure: true,
            onSave: (value) async {
              if (value.trim().isNotEmpty) {
                await settings.setMediaApiKey(value.trim());
              }
              ref.invalidate(hasMediaKeyProvider);
            },
          ),
          _Field(
            label: 'Base URL',
            hint: SettingsRepository.defaultMediaBaseUrl,
            initial: baseUrl,
            onSave: (value) async {
              if (value.trim().isNotEmpty) {
                await settings.setMediaBaseUrl(value.trim());
              }
              ref.invalidate(mediaBaseUrlProvider);
            },
          ),
          _Field(
            label: 'Image model',
            hint: SettingsRepository.defaultMediaImageModel,
            initial: imageModel,
            onSave: (value) async {
              if (value.trim().isNotEmpty) {
                await settings.setMediaImageModel(value.trim());
              }
              ref.invalidate(mediaImageModelProvider);
            },
          ),
          _Field(
            label: 'Video model',
            hint: SettingsRepository.defaultMediaVideoModel,
            initial: videoModel,
            onSave: (value) async {
              if (value.trim().isNotEmpty) {
                await settings.setMediaVideoModel(value.trim());
              }
              ref.invalidate(mediaVideoModelProvider);
            },
          ),
          const SizedBox(height: 8),
          const Text(
            'Video generation can take several minutes and costs '
            'more than an image. Generated files are kept on this '
            'device in Files, and can be cleared with Clear all data.',
          ),
        ],
      ),
    );
  }
}

class _Field extends StatefulWidget {
  const _Field({
    required this.label,
    required this.hint,
    required this.onSave,
    this.initial,
    this.obscure = false,
  });

  final String label;
  final String hint;
  final String? initial;
  final bool obscure;
  final Future<void> Function(String value) onSave;

  @override
  State<_Field> createState() => _FieldState();
}

class _FieldState extends State<_Field> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initial ?? '',
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: TextField(
        controller: controller,
        obscureText: widget.obscure,
        decoration: InputDecoration(
          labelText: widget.label,
          hintText: widget.hint,
          suffixIcon: IconButton(
            icon: const Icon(Icons.check),
            tooltip: 'Save',
            onPressed: () async {
              await widget.onSave(controller.text);
              if (!context.mounted) return;
              ScaffoldMessenger.of(
                context,
              ).showSnackBar(SnackBar(content: Text('${widget.label} saved')));
            },
          ),
        ),
        onSubmitted: (value) => widget.onSave(value),
      ),
    );
  }
}
