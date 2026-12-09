import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sim_bulk_sms/app/providers.dart';
import 'package:sim_bulk_sms/app/sending_providers.dart';
import 'package:sim_bulk_sms/data/database/app_database.dart';
import 'package:sim_bulk_sms/data/repositories/settings_repository.dart';
import 'package:sim_bulk_sms/features/settings/send_settings_screen.dart';
import 'package:sim_bulk_sms/platform/contacts_plus/contacts_number_service.dart';
import 'package:sim_bulk_sms/platform/sms/sms_capability_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../support/fakes.dart';

const dualSim = SmsCapabilities(
    platform: SmsPlatform.android,
    canSendDirectly: true,
    usesComposerHandoff: false,
    canSelectSim: true,
    blocker: DirectSendBlocker.none);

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

  Future<(Database, SettingsRepository)> open(WidgetTester t, NumberTexting? texting) async {
    t.view.physicalSize = const Size(1080, 3600);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    late Database db;
    await t.runAsync(() async => db = await openAppDatabase(databaseFactoryFfi, inMemoryDatabasePath));
    addTearDown(() => t.runAsync(db.close));
    await t.pumpWidget(ProviderScope(
      overrides: [
        databaseProvider.overrideWithValue(db),
        smsServiceProvider.overrideWithValue(FakeSmsService(dualSim, sims: const [
          SimSubscription(id: 3, slotIndex: 0, carrier: 'MTN NG'),
          SimSubscription(id: 4, slotIndex: 1, carrier: 'Airtel'),
        ])),
        numberTextingProvider.overrideWith((ref) async => texting),
      ],
      child: const MaterialApp(home: SendSettingsScreen()),
    ));
    for (var i = 0; i < 10; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
      await t.pump(const Duration(milliseconds: 100));
    }
    return (db, SettingsRepository(db));
  }

  testWidgets('Send settings: texts can go from your Contacts++ number, paid from call credit', (t) async {
    final (_, settings) = await open(
        t,
        const NumberTexting(
            numbers: [ContactsNumber(id: 'n1', number: '+13203131447', countryIso: 'US')], availableCents: 450));
    expect(find.text('Contacts++ number · +13203131447'), findsOneWidget);
    expect(find.textContaining(r'Paid from Contacts++ call credit ($4.50 left)'), findsOneWidget);
    expect(find.text('Get a Contacts++ number'), findsNothing);

    await t.tap(find.text('Contacts++ number · +13203131447'));
    await t.pump(const Duration(milliseconds: 500));
    for (var i = 0; i < 6; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
      await t.pump(const Duration(milliseconds: 100));
    }
    final saved = await t.runAsync(settings.load);
    expect(saved!.numberId, 'n1');
    expect(saved.simChoice, 'number:n1');
    expect(saved.simSlot, isNull);
  });

  testWidgets('Send settings: without a Contacts++ number, says what one is and where to get it', (t) async {
    await open(t, const NumberTexting());
    expect(find.text('Get a Contacts++ number'), findsOneWidget);
    expect(find.text('Text from a Contacts++ number'), findsOneWidget);
  });

  testWidgets('Send settings: before Messages++ may use a Contacts++ number, one tap allows it', (t) async {
    await open(t, const NumberTexting.notAllowed());
    expect(find.text('Text from your Contacts++ number'), findsOneWidget);
    expect(find.text('Allow'), findsOneWidget);
    expect(find.text('Get a number'), findsOneWidget);
    expect(find.text('Get a Contacts++ number'), findsNothing);
  });
}
