import 'dart:io';

import 'package:exa_mobile/data/database/app_database.dart';
import 'package:exa_mobile/data/models/inbound_media.dart';
import 'package:exa_mobile/data/models/inbound_message.dart';
import 'package:exa_mobile/data/repositories/inbound_media_repository.dart';
import 'package:exa_mobile/data/repositories/inbound_message_repository.dart';
import 'package:exa_mobile/data/repositories/settings_repository.dart';
import 'package:exa_mobile/services/messaging/message_ingest_service.dart';
import 'package:exa_mobile/services/messaging/message_spool_reader.dart';
import 'package:exa_mobile/services/phone/phone_bridge.dart';
import 'package:exa_mobile/services/transcription/audio_transcriber.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Phone extends PhoneBridge {
  _Phone(this.dir, this.files);
  final String dir;
  final List<VoiceNoteFile> files;
  int listed = 0;

  @override
  Future<List<VoiceNoteFile>> voiceNotes({required DateTime since}) async {
    listed++;
    return files;
  }

  @override
  Future<({String file, int sizeBytes, String contentHash})?> copyVoiceNote(
      String id) async {
    final scratch = File(p.join(dir, 'x'));
    await scratch.writeAsString('audio of $id');
    final hash = (await InboundMediaRepository.sha256Of(scratch.path))!;
    await scratch.rename(p.join(dir, '$hash.ogg'));
    return (
      file: '$hash.ogg',
      sizeBytes: 'audio of $id'.length,
      contentHash: hash,
    );
  }
}

/// Says back what is in the file, so a note given to the wrong message shows.
class _Ears implements AudioTranscriber {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  @override
  Future<bool> get isConfigured async => true;

  @override
  Future<TranscriptionResult> transcribeFile(String path,
          {String? mimeType, Duration? timeout}) async =>
      TranscriptionResult(
        status: TranscriptionStatus.done,
        text: 'words from ${await File(path).readAsString()}',
      );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late AppDatabase database;
  late Directory home;
  late String mediaDir;
  late InboundMessageRepository messages;
  final sent = DateTime.now().subtract(const Duration(minutes: 5));

  setUp(() async {
    database = AppDatabase();
    await database.open(overridePath: inMemoryDatabasePath);
    home = await Directory.systemTemp.createTemp('notes');
    mediaDir = p.join(home.path, 'exa_media', 'incoming');
    await Directory(mediaDir).create(recursive: true);
    messages = InboundMessageRepository(
      database,
      media: InboundMediaRepository(database),
    );
  });
  tearDown(() async {
    await database.close();
    await home.delete(recursive: true);
  });

  Future<InboundMessage> note(String who,
          {String? length, Duration after = Duration.zero}) async =>
      (await messages.add(InboundMessage(
        id: '',
        channel: 'whatsapp',
        conversationId: who.toLowerCase(),
        conversationTitle: who,
        sender: who,
        body: length == null ? '' : '\u{1F3A4} Voice message ($length)',
        summary: length == null ? InboundMedia.unheardVoiceNote : null,
        sentAt: sent.add(after),
        source: MessageSource.notification,
        externalId: '$who$after',
        createdAt: sent.add(after),
        media: const [],
      )))!;

  VoiceNoteFile file(String id, int seconds,
          {Duration after = const Duration(seconds: 3)}) =>
      VoiceNoteFile(
        id: id,
        modified: sent.add(after),
        duration: Duration(seconds: seconds, milliseconds: 400),
      );

  Future<_Phone> pass(List<VoiceNoteFile> files) async {
    final phone = _Phone(mediaDir, files);
    await MessageIngestService(
      messages: messages,
      settings: SettingsRepository(database),
      spool: MessageSpoolReader(
        overridePath: p.join(home.path, MessageSpoolReader.fileName),
      ),
      audioTranscriber: _Ears(),
      phone: phone,
    ).transcribePending(maxItems: 9);
    return phone;
  }

  Future<String> said(InboundMessage m) async =>
      (await messages.getById(m.id))!.displayBody;

  for (final length in ['0:12', null]) {
    test('a note reads as its words (${length ?? 'blank text'})', () async {
      final m = await note('Ana', length: length);
      await messages.markDigested(m.id);
      await pass([file('a', 12)]);
      expect(await said(m), 'words from audio of a');
      // Gone through before it had words, so it is offered again.
      expect((await messages.getById(m.id))!.digested, isFalse);
    });
  }

  test('two notes at once are told apart by length', () async {
    final ana = await note('Ana', length: '0:12');
    final bo = await note('Bo', length: '0:31');
    await pass([file('b', 31), file('a', 12)]);
    expect(await said(ana), 'words from audio of a');
    expect(await said(bo), 'words from audio of b');
  });

  test('when it could be either, neither is guessed', () async {
    final ana = await note('Ana');
    final bo = await note('Bo');
    await pass([file('a', 12), file('b', 31)]);
    expect(await said(ana), InboundMedia.unheardVoiceNote);
    expect(await said(bo), InboundMedia.unheardVoiceNote);
  });

  test("a note the user sent is not taken for the other person's", () async {
    final m = await note('Ana', length: '0:12');
    await pass([file('mine', 40)]);
    expect(await said(m), contains('Voice message'));
  });

  test('one file is never used for two messages', () async {
    final first = await note('Ana', length: '0:12');
    await pass([file('a', 12)]);
    final second =
        await note('Bo', length: '0:12', after: const Duration(seconds: 20));
    await pass([file('a', 12, after: const Duration(seconds: 21))]);
    expect(await said(first), 'words from audio of a');
    expect(await said(second), contains('Voice message'));
  });

  test('ordinary messages never open the folder', () async {
    await messages.add(InboundMessage(
      id: '',
      channel: 'whatsapp',
      conversationId: 'ana',
      sender: 'Ana',
      body: '\u{1F3A4} karaoke tonight?',
      sentAt: sent,
      source: MessageSource.notification,
      externalId: 'k',
      createdAt: sent,
      media: const [],
    ));
    expect((await pass([file('a', 12)])).listed, 0);
  });
}
