import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:warranty_cave/data/services.dart';
import 'package:warranty_cave/domain/models.dart';
import 'plan_edit_access_test.dart' show warranty;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('archive on calendar day three following spring clock change', () {
    expect(
      warranty(
        1,
        PlanTier.free,
        expiry: DateTime(2026, 3, 29),
      ).isArchived(now: DateTime(2026, 4, 1)),
      isTrue,
    );
  });
  for (final month in [4, 5]) {
    test('seven days before 1/$month in Skopje at 09:00', () async {
      AndroidFlutterLocalNotificationsPlugin.registerWith();
      const tzChannel = MethodChannel('flutter_timezone');
      const channel = MethodChannel(
        'dexterous.com/flutter/local_notifications',
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        tzChannel,
        (call) async => 'Europe/Skopje',
      );
      final schedules = <Map>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'zonedSchedule')
          schedules.add(call.arguments as Map);
        return call.method == 'initialize' ? true : null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(channel, null);
        messenger.setMockMethodCallHandler(tzChannel, null);
      });
      final year = DateTime.now().year + 1;
      await LocalNotificationService().scheduleFor(
        warranty(1, PlanTier.free, expiry: DateTime(year, month, 1)),
        const AppSettings(notificationConsentGranted: true, reminder7: true),
      );
      expect(schedules.single['timeZoneName'], 'Europe/Skopje');
      expect(
        DateTime.parse(schedules.single['scheduledDateTime'] as String),
        DateTime(year, month, 1 - 7, 9),
      );
    });
  }
}
