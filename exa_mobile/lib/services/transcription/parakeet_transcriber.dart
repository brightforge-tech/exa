import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:exa_voice/exa_voice.dart';
import 'package:path/path.dart' as p;

import '../../data/models/inbound_media.dart';
import '../files/file_service.dart';
import 'audio_transcriber.dart';

/// On-device transcription of saved recordings using the Parakeet model
/// bundled with Exa's voice recognizer.
///
/// The native side shares the same offline model as live Exa sessions and
/// accepts WAV recordings plus common compressed chat voice notes. It never
/// uploads audio anywhere.
class ParakeetAudioTranscriber implements AudioTranscriber {
  ParakeetAudioTranscriber({this.voice = const ExaVoice()});

  final ExaVoice voice;

  @override
  Future<bool> get isConfigured async {
    try {
      return await voice.hasParakeet();
    } catch (_) {
      return false;
    }
  }

  @override
  Future<TranscriptionResult> transcribeFile(
    String path, {
    String? mimeType,
    Duration? timeout,
  }) async {
    final name = p.basename(path);
    final file = File(path);
    if (!await file.exists()) {
      return TranscriptionResult(
        status: TranscriptionStatus.unsupported,
        detail: 'Audio file is missing: $name',
      );
    }
    final int sizeBytes;
    try {
      sizeBytes = await file.length();
    } on FileSystemException {
      return TranscriptionResult(
        status: TranscriptionStatus.unsupported,
        detail: 'Audio file is missing: $name',
      );
    }
    if (sizeBytes == 0) {
      return TranscriptionResult(
        status: TranscriptionStatus.unsupported,
        detail: 'Audio file is empty: $name',
      );
    }
    if (sizeBytes > FileService.maxMediaAudioBytes) {
      return TranscriptionResult(
        status: TranscriptionStatus.unsupported,
        detail:
            'Audio file is too large '
            '(${InboundMedia.formatBytes(sizeBytes)}; limit '
            '${InboundMedia.formatBytes(FileService.maxMediaAudioBytes)}): '
            '$name',
      );
    }

    final raw = await voice.transcribeRecordingFile(path);
    if (raw == null) {
      return const TranscriptionResult(
        status: TranscriptionStatus.unavailable,
        detail: 'On-device transcription is not available on this phone.',
      );
    }
    final status = raw['status'] as String?;
    final detail = raw['detail'] as String?;
    switch (status) {
      case 'done':
        final text = (raw['text'] as String?)?.trim() ?? '';
        if (text.isEmpty) {
          return const TranscriptionResult(
            status: TranscriptionStatus.empty,
            detail: 'No speech was found in this recording.',
          );
        }
        return TranscriptionResult(
          status: TranscriptionStatus.done,
          text: _cap(text),
        );
      case 'empty':
        return TranscriptionResult(
          status: TranscriptionStatus.empty,
          detail: detail ?? 'No speech was found in this recording.',
        );
      case 'unsupported':
        return TranscriptionResult(
          status: TranscriptionStatus.unsupported,
          detail:
              detail ?? 'This audio file cannot be transcribed on this phone.',
        );
      case 'failed':
        return TranscriptionResult(
          status: TranscriptionStatus.failed,
          detail: detail ?? 'On-device transcription did not finish.',
        );
      case 'unavailable':
        return TranscriptionResult(
          status: TranscriptionStatus.unavailable,
          detail:
              detail ??
              'On-device transcription is not available on this phone.',
        );
      default:
        return const TranscriptionResult(
          status: TranscriptionStatus.failed,
          detail: 'On-device transcription returned an unexpected answer.',
        );
    }
  }

  @override
  Future<TranscriptionResult> transcribeBytes(
    Uint8List bytes, {
    required String fileName,
    String? mimeType,
    Duration? timeout,
  }) async {
    return const TranscriptionResult(
      status: TranscriptionStatus.unavailable,
      detail: 'On-device transcription only reads saved recording files.',
    );
  }

  static String _cap(String text) {
    const marker = '[truncated]';
    if (text.length <= AudioTranscriber.maxTranscriptChars) return text;
    final keep = AudioTranscriber.maxTranscriptChars - marker.length - 1;
    return '${text.substring(0, keep)} $marker';
  }
}

/// Prefers on-device Parakeet for saved files, falling back to the configured
/// local AI transcription server when on-device reading fails or the audio
/// format is not supported locally. In-memory audio goes straight to the
/// server because the on-device path is file-based.
class FallbackAudioTranscriber implements AudioTranscriber {
  FallbackAudioTranscriber({required this.primary, required this.fallback});

  final AudioTranscriber primary;
  final AudioTranscriber fallback;

  static Future<bool> _configured(AudioTranscriber transcriber) async {
    try {
      return await transcriber.isConfigured;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> get isConfigured async {
    if (await _configured(primary)) return true;
    return _configured(fallback);
  }

  @override
  Future<TranscriptionResult> transcribeFile(
    String path, {
    String? mimeType,
    Duration? timeout,
  }) async {
    TranscriptionResult? first;
    if (await _configured(primary)) {
      try {
        first = await primary.transcribeFile(
          path,
          mimeType: mimeType,
          timeout: timeout,
        );
      } catch (e) {
        first = TranscriptionResult(
          status: TranscriptionStatus.failed,
          detail: 'On-device transcription failed (${e.runtimeType}).',
        );
      }
      if (first.status == TranscriptionStatus.done ||
          first.status == TranscriptionStatus.empty) {
        return first;
      }
    }

    TranscriptionResult? second;
    if (await _configured(fallback)) {
      try {
        second = await fallback.transcribeFile(
          path,
          mimeType: mimeType,
          timeout: timeout,
        );
        if (second.status != TranscriptionStatus.unavailable) return second;
      } catch (e) {
        if (first != null) return first;
        return TranscriptionResult(
          status: TranscriptionStatus.failed,
          detail: 'Transcription failed (${e.runtimeType}).',
        );
      }
    }
    if (first != null) return first;
    if (second != null) return second;
    // Neither is configured: the fallback gives the standard unavailable
    // guidance pointing at Settings > AI provider.
    return fallback.transcribeFile(path, mimeType: mimeType, timeout: timeout);
  }

  @override
  Future<TranscriptionResult> transcribeBytes(
    Uint8List bytes, {
    required String fileName,
    String? mimeType,
    Duration? timeout,
  }) async {
    try {
      return await fallback.transcribeBytes(
        bytes,
        fileName: fileName,
        mimeType: mimeType,
        timeout: timeout,
      );
    } catch (e) {
      return TranscriptionResult(
        status: TranscriptionStatus.failed,
        detail: 'Transcription failed (${e.runtimeType}).',
      );
    }
  }
}
