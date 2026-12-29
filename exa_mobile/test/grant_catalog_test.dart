import 'package:exa_mobile/device/device_control.dart';
import 'package:exa_mobile/device/grant_catalog.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('adb commands name the app that is really installed', () {
    final status = DeviceAdminStatus.fromMap({'package': 'com.example.exa'});
    for (final spec in GrantCatalog.entries) {
      final command = spec.commandFor(status.packageName);
      expect(command, isNot(contains(GrantSpec.packageSlot)));
      if (spec.adbCommand != null) expect(command, contains('com.example.exa'));
    }
    final listener = GrantCatalog.entries.firstWhere(
      (e) => e.id == DeviceGrants.notificationListener,
    );
    expect(
      listener.commandFor(status.packageName),
      endsWith(
        'com.example.exa/com.brightforge.exa.messaging.ExaNotificationListener',
      ),
    );
  });
}
