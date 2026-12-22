// ignore_for_file: prefer_initializing_formals
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../data/models/inbound_media.dart';
import '../../data/models/recording.dart';
import '../../data/repositories/inbound_media_repository.dart';
import '../../data/repositories/inbound_message_repository.dart';
import '../../data/repositories/recording_repository.dart';
import '../../data/repositories/settings_repository.dart';
import '../messaging/message_channels.dart';
import 'recording_spool.dart';

/// Counts from one recording-library sync.
class RecordingSyncSummary {
  const RecordingSyncSummary({
    this.conversations = 0,
    this.calls = 0,
    this.voiceNotes = 0,
    this.transcriptsSynced = 0,
    this.skipped = 0,
  });

  final int conversations;
  final int calls;
  final int voiceNotes;
  final int transcriptsSynced;
  final int skipped;

  int get totalNew => conversations + calls + voiceNotes;

  bool get hasChanges => totalNew > 0 || transcriptsSynced > 0;

  String get summary {
    final parts = <String>[
      if (conversations > 0)
        '$conversations conversation${conversations == 1 ? '' : 's'}',
      if (calls > 0) '$calls call${calls == 1 ? '' : 's'}',
      if (voiceNotes > 0) '$voiceNotes voice note${voiceNotes == 1 ? '' : 's'}',
    ];
    if (parts.isEmpty) return '';
    return 'Saved ${parts.join(', ')} in Recordings.';
  }
}

/// Moves finalized native recordings and captured chat voice notes into the
/// SQLite recordings library.
///
/// Two independent sources feed one list:
/// - the native spool, drained even when the opt-in is off so anything saved
///   before turning recording off is never lost;
/// - captured chat audio, imported only while recording is enabled, tracked
///   by a durable keyset cursor and deduped through `origin_ref`.
class RecordingIngestService {
  RecordingIngestService({
    required RecordingRepository recordings,
    required RecordingSpoolReader spool,
    required SettingsRepository settings,
    required InboundMediaRepository media,
    required InboundMessageRepository messages,
  }) : _recordings = recordings,
       _spool = spool,
       _settings = settings,
       _media = media,
       _messages = messages;

  final RecordingRepository _recordings;
  final RecordingSpoolReader _spool;
  final SettingsRepository _settings;
  final InboundMediaRepository _media;
  final InboundMessageRepository _messages;

  static const _uuid = Uuid();
  static const _voiceNoteLimit = 25;

  /// Runs a full sync. Deliberately never throws: it is called from startup,
  /// settings, and the background chat-sync job, none of which may fail
  /// because one malformed file or missing directory was encountered.
  Future<RecordingSyncSummary> sync({DateTime? now}) async {
    final stamp = now ?? DateTime.now();
    var conversations = 0;
    var calls = 0;
    var voiceNotes = 0;
    var transcriptsSynced = 0;
    var skipped = 0;

    try {
      final entries = await _spool.drain();
      for (final entry in entries) {
        try {
          if (await _recordings.get(entry.id) != null) continue;
          final size = await _existingSize(entry.audioPath, entry.sizeBytes);
          final rec = Recording(
            id: entry.id,
            source: entry.source,
            title: null,
            contact: null,
            audioPath: entry.audioPath,
            mimeType: entry.mimeType,
            durationMs: entry.durationMs,
            sizeBytes: size,
            startedAt: entry.startedAt,
            endedAt: entry.endedAt,
            createdAt: stamp,
            updatedAt: stamp,
          );
          if (await _recordings.add(rec)) {
            if (entry.source == Recording.sourceCall) {
              calls++;
            } else {
              conversations++;
            }
          }
        } catch (_) {
          skipped++;
        }
      }
    } catch (_) {
      // Spool unavailable: continue with voice notes below.
    }

    try {
      final enabled = await _settings.recordingsEnabled();
      if (enabled) {
        final imported = await _syncVoiceNotes(stamp);
        voiceNotes = imported.$1;
        skipped += imported.$2;
        transcriptsSynced += await _syncVoiceNoteTranscripts();
      }
    } catch (_) {
      // Never let one bad voice note stop the library sync.
    }

    return RecordingSyncSummary(
      conversations: conversations,
      calls: calls,
      voiceNotes: voiceNotes,
      transcriptsSynced: transcriptsSynced,
      skipped: skipped,
    );
  }

  Future<int> _existingSize(String path, int declared) async {
    try {
      return await File(path).length();
    } catch (_) {
      return declared;
    }
  }

  Future<(int, int)> _syncVoiceNotes(DateTime now) async {
    final cursor = await _settings.recordingsVoiceNoteCursor();
    String? afterAt;
    String? afterId;
    if (cursor != null) {
      final split = cursor.lastIndexOf('|');
      if (split > 0) {
        afterAt = cursor.substring(0, split);
        afterId = cursor.substring(split + 1);
      }
    }
    var imported = 0;
    var skipped = 0;
    while (true) {
      final page = await _media.audioAfter(
        afterCreatedAt: afterAt,
        afterId: afterId,
        limit: _voiceNoteLimit,
      );
      if (page.isEmpty) break;
      for (final media in page) {
        try {
          final created = await _importVoiceNote(media, now);
          if (created != null) imported++;
        } catch (_) {
          skipped++;
        }
        final rowCursor = '${media.createdAt.toIso8601String()}|${media.id}';
        await _settings.setRecordingsVoiceNoteCursor(rowCursor);
        afterAt = media.createdAt.toIso8601String();
        afterId = media.id;
      }
      if (page.length < _voiceNoteLimit) break;
    }
    return (imported, skipped);
  }

  Future<Recording?> _importVoiceNote(InboundMedia media, DateTime now) async {
    final originRef = 'voice_note:${media.id}';
    if (await _recordings.getByOriginRef(originRef) != null) return null;

    final sourceFile = File(media.filePath);
    if (!await sourceFile.exists()) return null;

    final dirPath = await _spool.resolveRecordingsDir();
    if (dirPath == null) return null;
    final dir = Directory(dirPath);
    if (!await dir.exists()) await dir.create(recursive: true);

    final id = _uuid.v4();
    final ext = p.extension(media.filePath).isEmpty
        ? '.ogg'
        : p.extension(media.filePath);
    final targetPath = p.join(dir.path, '$id$ext');
    await sourceFile.copy(targetPath);

    final message = await _messages.getById(media.messageId);
    String? title;
    String? contact;
    if (message != null) {
      final sender = message.displaySender;
      final channel = MessageChannels.displayName(message.channel);
      title = message.isGroup
          ? 'Voice note in ${message.conversationTitle ?? 'group chat'}'
          : 'Voice note from $sender';
      contact = message.isGroup && message.conversationTitle != null
          ? '$channel · ${message.conversationTitle}'
          : channel;
    }

    final status = _mapMediaStatus(media);
    final done = status == Recording.statusDone;
    final startedAt = message?.sentAt ?? message?.createdAt ?? media.createdAt;
    final size = await File(targetPath).length();
    final recording = Recording(
      id: id,
      source: Recording.sourceVoiceNote,
      title: title,
      contact: contact,
      audioPath: targetPath,
      mimeType: media.mimeType ?? 'audio/ogg',
      durationMs: 0,
      sizeBytes: size,
      startedAt: startedAt,
      endedAt: startedAt,
      transcriptText: done ? media.transcriptText?.trim() : null,
      transcriptStatus: status,
      transcriptError: status == Recording.statusFailed
          ? 'The background voice-note transcription did not finish.'
          : null,
      originRef: originRef,
      createdAt: now,
      updatedAt: now,
    );
    final added = await _recordings.add(recording);
    if (!added) {
      // Another isolate inserted the same media concurrently; remove our copy.
      try {
        final target = File(targetPath);
        if (await target.exists()) await target.delete();
      } catch (_) {}
      return null;
    }
    return recording;
  }

  static String _mapMediaStatus(InboundMedia media) {
    switch (media.transcriptStatus) {
      case InboundMedia.statusDone:
        return media.isTranscribed
            ? Recording.statusDone
            : Recording.statusEmpty;
      case InboundMedia.statusEmpty:
        return Recording.statusEmpty;
      case InboundMedia.statusFailed:
        return Recording.statusFailed;
      case InboundMedia.statusUnsupported:
        return Recording.statusUnsupported;
      default:
        return Recording.statusNone;
    }
  }

  /// Copies transcripts that the background chat-sync pass produced after a
  /// voice note was already imported.
  Future<int> _syncVoiceNoteTranscripts() async {
    var updated = 0;
    final pending = await _recordings.voiceNotesAwaitingTranscript();
    for (final recording in pending) {
      try {
        final ref = recording.originRef;
        if (ref == null || !ref.startsWith('voice_note:')) continue;
        final media = await _media.get(ref.substring('voice_note:'.length));
        if (media == null ||
            media.transcriptStatus == InboundMedia.statusNone) {
          continue;
        }
        final next = _mapMediaStatus(media);
        if (next == Recording.statusNone) continue;
        final nextText = next == Recording.statusDone
            ? media.transcriptText?.trim()
            : null;
        if (recording.transcriptStatus == next &&
            (recording.transcriptText ?? '') == (nextText ?? '')) {
          continue;
        }
        await _recordings.recordTranscription(
          recording.id,
          text: nextText,
          status: next,
          error: switch (next) {
            Recording.statusFailed =>
              'The background voice-note transcription did not finish.',
            Recording.statusEmpty => 'No speech was found in this voice note.',
            Recording.statusUnsupported =>
              'This voice note cannot be transcribed on this device.',
            _ => null,
          },
        );
        updated++;
      } catch (_) {
        // Best effort; the existing row remains usable.
      }
    }
    return updated;
  }

  /// Deletes a recording row and its audio, but only when the file lives under
  /// Exa's recordings directory and no other row still names it. Chat-app
  /// media sidecars are never touched, even for an imported voice note.
  Future<bool> deleteRecording(Recording recording) async {
    final removed = await _recordings.delete(recording.id);
    if (!removed) return false;
    try {
      if (await _recordings.countByAudioPath(recording.audioPath) > 0) {
        return true;
      }
      final dirPath = await _spool.resolveRecordingsDir();
      if (dirPath == null) return true;
      final normalizedPath = p.normalize(p.absolute(recording.audioPath));
      final normalizedDir = p.normalize(p.absolute(dirPath));
      if (!p.equals(p.dirname(normalizedPath), normalizedDir)) return true;
      final file = File(normalizedPath);
      if (await file.exists()) await file.delete();
    } catch (_) {
      // Best effort: a missing/locked file never blocks removing the row.
    }
    return true;
  }
}
