import 'dart:convert';

import 'package:path/path.dart' as p;

import '../../data/models/inbound_media.dart';
import '../../data/models/inbound_message.dart';
import '../../data/repositories/inbound_media_repository.dart';
import '../../data/repositories/inbound_message_repository.dart';
import '../../data/repositories/settings_repository.dart';
import '../phone/phone_bridge.dart';
import 'message_channels.dart';

/// Gives WhatsApp voice notes their audio.
///
/// WhatsApp's notification announces a voice note but holds no sound. When the
/// user has let Exa read WhatsApp's voice-note folder, this finds the file for
/// each announced note and attaches it to that message, where the ordinary
/// transcription pass turns it into words.
///
/// The folder also holds the notes the user sent, and file names say nothing
/// about who spoke. So a file is only used for a message that announced one,
/// and only when no other pairing is possible: words under the wrong name are
/// worse than a note Exa could not read.
class VoiceNoteCollector {
  VoiceNoteCollector({
    required this.messages,
    required this.media,
    required this.settings,
    this.phone = const PhoneBridge(),
  });

  final InboundMessageRepository messages;
  final InboundMediaRepository media;
  final SettingsRepository settings;
  final PhoneBridge phone;

  /// Files already given to a message, so a second message cannot take one.
  static const claimedKey = 'whatsapp_voice_notes_used';
  static const _claimedKept = 200;

  /// How long an announced note is looked for.
  static const lookBack = Duration(hours: 24);

  /// Attaches what it can. Returns how many notes got their audio; never
  /// throws.
  Future<int> collect({String? mediaDir, DateTime? now}) async {
    if (mediaDir == null) return 0;
    try {
      final at = now ?? DateTime.now();
      final since = at.subtract(lookBack);
      final waiting = [
        for (final m in await messages.find(
          channel: MessageChannels.whatsapp,
          since: since,
          limit: 200,
        ))
          if (m.sentAt != null &&
              m.source == MessageSource.notification &&
              m.isUnheardVoiceNote)
            m,
      ];
      // The steady state: no announced note is missing, no folder is opened.
      if (waiting.isEmpty) return 0;
      final claimed = await _claimed();
      final files = [
        for (final f in await phone.voiceNotes(since: since))
          if (!claimed.contains(f.id)) f,
      ];
      var attached = 0;
      for (final (message, file) in pair(waiting, files)) {
        final copy = await phone.copyVoiceNote(file.id);
        if (copy == null) continue;
        final row = await media.add(
          messageId: message.id,
          kind: InboundMedia.kindAudio,
          mimeType: 'audio/ogg',
          filePath: p.join(mediaDir, copy.file),
          fileName: copy.file,
          sizeBytes: copy.sizeBytes,
          contentHash: copy.contentHash,
        );
        if (row == null) continue;
        claimed.add(file.id);
        await _saveClaimed(claimed);
        if (message.body.isEmpty) {
          await messages.updateSummary(message.id, row.note);
        }
        // Whoever went through it before only learnt that a note had come.
        if (message.digested) {
          await messages.markDigested(message.id, digested: false);
        }
        attached++;
      }
      return attached;
    } catch (_) {
      return 0;
    }
  }

  /// The certain message-file pairs: each file fits exactly one message and
  /// each message exactly one file. Close arrivals come first; what is left
  /// may match a file that came late, by length.
  static List<(InboundMessage, VoiceNoteFile)> pair(
    List<InboundMessage> waiting,
    List<VoiceNoteFile> files,
  ) {
    final pairs = <(InboundMessage, VoiceNoteFile)>[];
    final messagesLeft = [...waiting];
    final filesLeft = [...files];
    for (final fits in [_arrivedWith, _arrivedLate]) {
      final found = [
        for (final m in messagesLeft)
          for (final f in filesLeft)
            if (fits(m, f)) (m, f),
      ];
      for (final pair in found) {
        if (found.where((o) => o.$1.id == pair.$1.id).length == 1 &&
            found.where((o) => o.$2.id == pair.$2.id).length == 1) {
          pairs.add(pair);
          messagesLeft.remove(pair.$1);
          filesLeft.remove(pair.$2);
        }
      }
    }
    return pairs;
  }

  /// Downloaded as the message came in, and of the announced length when one
  /// was announced.
  static bool _arrivedWith(InboundMessage m, VoiceNoteFile f) {
    final gap = f.modified.difference(m.sentAt!);
    return gap >= const Duration(seconds: -10) &&
        gap <= const Duration(minutes: 2) &&
        (m.announcedLength == null || _sameLength(m, f));
  }

  /// The phone was offline: message and file came together, long after it was
  /// sent. Only the length can tell notes apart then, so it is required.
  static bool _arrivedLate(InboundMessage m, VoiceNoteFile f) {
    final gap = f.modified.difference(m.createdAt);
    return gap >= const Duration(minutes: -15) &&
        gap <= const Duration(minutes: 2) &&
        !f.modified.isBefore(m.sentAt!) &&
        _sameLength(m, f);
  }

  static bool _sameLength(InboundMessage m, VoiceNoteFile f) {
    final said = m.announcedLength;
    if (said == null) return false;
    return (f.duration - said).abs() <= const Duration(milliseconds: 1200);
  }

  Future<List<String>> _claimed() async {
    try {
      final raw = await settings.getValue(claimedKey);
      return [...(jsonDecode(raw ?? '[]') as List).whereType<String>()];
    } catch (_) {
      return [];
    }
  }

  Future<void> _saveClaimed(List<String> ids) => settings.setValue(
        claimedKey,
        jsonEncode(ids.length > _claimedKept
            ? ids.sublist(ids.length - _claimedKept)
            : ids),
      );
}
