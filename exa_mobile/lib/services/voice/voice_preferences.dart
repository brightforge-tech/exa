import '../../data/secure_storage.dart';
import 'voice_servers.dart';

class VoicePreferences {
  static const _key = 'voice_servers_v1';

  static Future<VoiceServers?> read() async {
    try {
      final raw = await appSecureStorage.read(key: _key);
      return raw == null ? null : VoiceServers.decode(raw);
    } catch (_) {
      // Voice must remain usable even when the keystore is unavailable.
      return null;
    }
  }

  static Future<void> save(VoiceServers? servers) {
    VoiceConnections.closeIdle();
    return servers == null
        ? appSecureStorage.delete(key: _key)
        : appSecureStorage.write(key: _key, value: servers.encode());
  }
}
