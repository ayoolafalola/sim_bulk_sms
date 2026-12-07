import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sim_bulk_sms/app/providers.dart';
import 'package:sim_bulk_sms/app/sending_providers.dart';
import 'package:sim_bulk_sms/data/database/app_database.dart';
import 'package:sim_bulk_sms/data/repositories/settings_repository.dart';
import 'package:sim_bulk_sms/features/settings/send_settings_screen.dart';
import 'package:sim_bulk_sms/platform/sms/sms_capability_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../support/fakes.dart';

const dualSim = SmsCapabilities(platform: SmsPlatform.android, canSendDirectly: true,
    usesComposerHandoff: false, canSelectSim: true, blocker: DirectSendBlocker.none);

void main() {
  sqfliteFfiInit();

  testWidgets('Send settings: send from one chosen SIM, every SIM, or ask each time', (t) async {
    t.view.physicalSize = const Size(1080, 3200);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    late Database db;
    await t.runAsync(() async => db = await openAppDatabase(databaseFactoryFfi, inMemoryDatabasePath));
    addTearDown(() => t.runAsync(db.close));
    final settings = SettingsRepository(db);
    await t.pumpWidget(ProviderScope(
      overrides: [
        databaseProvider.overrideWithValue(db),
        smsServiceProvider.overrideWithValue(FakeSmsService(dualSim, sims: const [
          SimSubscription(id: 4, slotIndex: 1, carrier: 'Airtel'),
          SimSubscription(id: 3, slotIndex: 0, carrier: 'MTN NG'),
        ])),
      ],
      child: const MaterialApp(home: SendSettingsScreen()),
    ));
    Future<void> settle() async {
      for (var i = 0; i < 10; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
        await t.pump(const Duration(milliseconds: 100));
      }
    }

    await settle();
    expect(find.text('Send texts from'), findsOneWidget);
    expect(find.text('Ask each time'), findsOneWidget);
    expect(find.text('SIM 1 · MTN NG'), findsOneWidget);
    expect(find.text('All SIMs in turn'), findsOneWidget);

    await t.tap(find.text('SIM 2 · Airtel'));
    await t.pump(const Duration(milliseconds: 500));
    await settle();
    var saved = await t.runAsync(settings.load);
    expect(saved!.simSlot, 2);
    expect(saved.simChoice, '2');

    await t.tap(find.text('All SIMs in turn'));
    await t.pump(const Duration(milliseconds: 500));
    await settle();
    saved = await t.runAsync(settings.load);
    expect(saved!.simChoice, 'all');

    await t.tap(find.text('Ask each time'));
    await t.pump(const Duration(milliseconds: 500));
    await settle();
    saved = await t.runAsync(settings.load);
    expect(saved!.simChoice, isNull);
  });
}
