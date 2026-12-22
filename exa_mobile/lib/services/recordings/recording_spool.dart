import 'dart:convert';
import 'dart:io';

import 'package:exa_voice/exa_voice.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../../data/models/recording.dart';
import '../../data/repositories/settings_repository.dart';

/// One validated line from the native recording spool.
class RecordingSpoolEntry {
  const RecordingSpoolEntry({
    required this.id,
    required this.source,
    required this.audioPath,
    required this.mimeType,
    required this.durationMs,
    required this.sizeBytes,
    required this.startedAt,
    required this.endedAt,
  });

  final String id;
  final String source;
  final String audioPath;
  final String mimeType;
  final int durationMs;
  final int sizeBytes;
  final DateTime startedAt;
  final DateTime endedAt;
}

/// Reads the native conversation recorder's handover spool.
///
/// Mirrors `MessageSpoolReader`: the Kotlin foreground service runs without a
/// Flutter engine, so finalized WAV files are announced by appending JSON
/// lines to `<filesDir>/exa_recordings_spool.jsonl`. The drain runs both in
/// the app and in the WorkManager isolate, and renames the live file before
/// reading so recordings finishing mid-drain are not lost.
///
/// A line is trusted only after its WAV file exists under the recordings
/// directory with the expected `<id>.wav` name and a RIFF/WAVE header. Path
/// traversal, malformed JSON, wrong sources and truncated files are skipped,
/// never thrown.
class RecordingSpoolReader {
  RecordingSpoolReader({
    this.settings,
    this.voice = const ExaVoice(),
    this.overridePath,
  });

  final SettingsRepository? settings;
  final ExaVoice voice;
  final String? overridePath;

  static const settingsKey = 'recording_spool_path';
  static const fileName = 'exa_recordings_spool.jsonl';
  static const recordingsDirName = 'recordings';
  static const _drainingSuffix = '.draining';
  static const _uuid = Uuid();

  static final _idPattern = RegExp(r'^[A-Za-z0-9_-]{4,80}$');

  /// Where the native recorder writes finalized WAV files. Relative to the
  /// spool, matching `RecordingSpool.recordingsDir` in Kotlin.
  static String recordingsDirFor(String spoolPath) =>
      p.join(p.dirname(spoolPath), recordingsDirName);

  Future<String?> resolvePath() async {
    if (overridePath != null) return overridePath;

    final cached = await settings?.getValue(settingsKey);
    if (cached != null && cached.isNotEmpty) return cached;

    String? native;
    try {
      native = await voice.recordingSpoolPath();
    } catch (_) {
      native = null;
    }
    if (native != null && native.isNotEmpty) {
      await settings?.setValue(settingsKey, native);
      return native;
    }

    try {
      final dir = await getApplicationSupportDirectory();
      return p.join(dir.path, fileName);
    } catch (_) {
      return null;
    }
  }

  Future<String?> resolveRecordingsDir() async {
    final path = await resolvePath();
    return path == null ? null : recordingsDirFor(path);
  }

  /// Takes every finalized recording currently announced by the spool.
  /// Never throws: a bad spool degrades to "nothing new this run".
  Future<List<RecordingSpoolEntry>> drain() async {
    final path = await resolvePath();
    if (path == null) return const [];
    final recordingsDir = recordingsDirFor(path);
    final entries = <RecordingSpoolEntry>[];
    try {
      final leftovers = await _leftovers(path);
      for (final leftover in leftovers) {
        entries.addAll(await _consume(leftover, recordingsDir));
      }
      final source = File(path);
      if (await source.exists()) {
        final target = File('$path$_drainingSuffix.${_uuid.v4()}');
        await source.rename(target.path);
        entries.addAll(await _consume(target, recordingsDir));
      }
    } on FileSystemException {
      // Another isolate renamed it first, or the directory vanished.
      return entries;
    } catch (_) {
      return entries;
    }
    return entries;
  }

  Future<List<File>> _leftovers(String path) async {
    try {
      final dir = Directory(p.dirname(path));
      if (!await dir.exists()) return const [];
      final base = p.basename(path);
      return dir
          .listSync()
          .whereType<File>()
          .where((f) => p.basename(f.path).startsWith('$base$_drainingSuffix'))
          .toList();
    } catch (_) {
      return const [];
    }
  }

  Future<List<RecordingSpoolEntry>> _consume(
    File file,
    String recordingsDir,
  ) async {
    final entries = <RecordingSpoolEntry>[];
    try {
      final lines = await file.readAsLines();
      for (final entry in parseLines(lines)) {
        if (await _fileOk(entry, recordingsDir)) entries.add(entry);
      }
    } catch (_) {
      // Keep whatever parsed before a read failure.
    } finally {
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {
        // A leftover survives until the next drain; rows are idempotent.
      }
    }
    return entries;
  }

  /// Parses valid line shapes without touching the filesystem. Malformed
  /// lines and invalid entries are skipped so one bad line never blocks the
  /// rest of the queue.
  static List<RecordingSpoolEntry> parseLines(Iterable<String> lines) {
    final entries = <RecordingSpoolEntry>[];
    for (final line in lines) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is! Map) continue;
        final entry = _fromMap(decoded);
        if (entry != null) entries.add(entry);
      } catch (_) {
        // Skip a corrupt line.
      }
    }
    return entries;
  }

  static RecordingSpoolEntry? _fromMap(Map<Object?, Object?> raw) {
    final id = raw['id'];
    final source = raw['source'];
    final audioPath = raw['audio_path'];
    if (id is! String || !_idPattern.hasMatch(id)) return null;
    if (source != Recording.sourceConversation &&
        source != Recording.sourceCall) {
      return null;
    }
    if (audioPath is! String || audioPath.isEmpty) return null;
    final started = DateTime.tryParse(raw['started_at'] as String? ?? '');
    final ended = DateTime.tryParse(raw['ended_at'] as String? ?? '');
    if (started == null || ended == null) return null;
    final duration = (raw['duration_ms'] as num?)?.toInt() ?? 0;
    final size = (raw['size_bytes'] as num?)?.toInt() ?? 0;
    if (duration < 0 || size < 0) return null;
    final mime = raw['mime_type'] as String?;
    return RecordingSpoolEntry(
      id: id,
      source: source as String,
      audioPath: audioPath,
      mimeType: (mime == null || mime.isEmpty) ? 'audio/wav' : mime,
      durationMs: duration,
      sizeBytes: size,
      // Native writes UTC instants (Instant.toString); the UI formats local
      // wall-clock time, so normalize here for every row created from the log.
      startedAt: started.toLocal(),
      endedAt: ended.toLocal(),
    );
  }

  static Future<bool> _fileOk(
    RecordingSpoolEntry entry,
    String recordingsDir,
  ) async {
    try {
      final file = File(entry.audioPath);
      if (!await file.exists()) return false;
      final normalizedPath = p.normalize(p.absolute(file.path));
      final normalizedDir = p.normalize(p.absolute(recordingsDir));
      if (!p.equals(p.dirname(normalizedPath), normalizedDir)) return false;
      if (p.basename(normalizedPath) != '${entry.id}.wav') return false;
      final length = await file.length();
      if (length < 44) return false;
      if (entry.sizeBytes > 0 && length != entry.sizeBytes) return false;
      final raf = await file.open(mode: FileMode.read);
      try {
        final header = await raf.read(12);
        if (header.length < 12) return false;
        final riff = String.fromCharCodes(header.sublist(0, 4));
        final wave = String.fromCharCodes(header.sublist(8, 12));
        if (riff != 'RIFF' || wave != 'WAVE') return false;
      } finally {
        await raf.close();
      }
      return true;
    } catch (_) {
      return false;
    }
  }
}
