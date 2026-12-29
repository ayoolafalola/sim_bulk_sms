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

  testWidgets('Send settings: switch SIMs on and off, each with its own limits, and the whole phone\'s', (t) async {
    t.view.physicalSize = const Size(1080, 6000);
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
    // Both on, as before there were switches: ask each time, or take turns.
    expect(find.text('SIMs that may send'), findsOneWidget);
    expect(find.text('SIM 1 · MTN NG'), findsOneWidget);
    expect(find.text('Ask each time'), findsOneWidget);
    await t.tap(find.text('Take turns'));
    await settle();
    var saved = await t.runAsync(settings.load);
    expect(saved!.simChoice, 'all');

    // MTN off: only Airtel may send, and there's nothing left to choose.
    await t.tap(find.byType(Switch).first);
    await settle();
    saved = await t.runAsync(settings.load);
    expect((saved!.isOn(1), saved.isOn(2)), (false, true));
    expect(find.text('Off: no campaign, web or API text goes from it.'), findsOneWidget);
    expect(find.text('Take turns'), findsNothing);

    // Airtel's own hourly limit; the settings for other SIMs stay.
    await t.tap(find.text('SIM 2 · Airtel'));
    await settle();
    expect(find.text('Delay between messages: 3 s'), findsOneWidget);
    await t.enterText(find.descendant(of: find.byType(BottomSheet), matching: find.byType(TextField)).first, '40');
    await t.tap(find.text('Done'));
    await settle();
    saved = await t.runAsync(settings.load);
    expect((saved!.forSlot(2).hourlyLimit, saved.hourlyLimit), (40, 100));
    expect(find.text('3 s apart · 40 an hour · 300 a day'), findsOneWidget);

    // The whole phone's limits: off until set, under Advanced.
    expect(find.text("Off: only each SIM's own limits"), findsOneWidget);
    await t.tap(find.text('Advanced: whole phone'));
    await settle();
    await t.ensureVisible(find.text('Daily limit'));
    await t.tap(find.text('Daily limit'));
    await settle();
    saved = await t.runAsync(settings.load);
    expect((saved!.phoneDailyLimit, saved.phoneHourlyLimit), (300, 0));

    expect(find.text('Last hour 0 · last 24 hours 0 of 300'), findsOneWidget); // the whole phone
    expect(find.text('Last hour 0 of 40 · last 24 hours 0 of 300'), findsOneWidget); // Airtel, without tapping it

    // None on: says that texts wait.
    await t.ensureVisible(find.text('SIM 2 · Airtel'));
    await t.tap(find.byType(Switch).at(1));
    await settle();
    expect(find.textContaining('No SIM in the phone is on'), findsOneWidget);
  });

  Future<(Database, SettingsRepository)> open(WidgetTester t, NumberTexting? texting,
      {Future<void> Function(SettingsRepository)? before}) async {
    t.view.physicalSize = const Size(1080, 3600);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    late Database db;
    await t.runAsync(() async => db = await openAppDatabase(databaseFactoryFfi, inMemoryDatabasePath));
    addTearDown(() => t.runAsync(db.close));
    if (before != null) await t.runAsync(() => before(SettingsRepository(db)));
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

  testWidgets('Send settings: part of a limit is kept for codes, on a phone that sends them', (t) async {
    final (db, settings) = await open(t, null, before: (settings) async {});
    await t.tap(find.text('SIM 1 · MTN NG'));
    await t.pumpAndSettle();
    expect(find.text('Keep for sign-in codes and urgent texts'), findsNothing);
    await t.tap(find.text('Done'));
    await t.pumpAndSettle();

    await t.runAsync(() => db.insert('campaigns', {
          'name': 'API · Sign-in codes', 'message_template': 'x', 'status': 'completed', 'platform': 'android',
          'priority': 1, 'created_at': '2026-12-29', 'updated_at': '2026-12-29',
        }));
    await t.pumpWidget(const SizedBox());
    await t.pumpWidget(ProviderScope(
      overrides: [
        databaseProvider.overrideWithValue(db),
        smsServiceProvider.overrideWithValue(
            FakeSmsService(dualSim, sims: const [SimSubscription(id: 3, slotIndex: 0, carrier: 'MTN NG')])),
        numberTextingProvider.overrideWith((ref) async => null),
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
    await t.tap(find.text('SIM 1 · MTN NG'));
    await settle();
    expect(find.text('Nothing is kept: campaigns may use all 100.'), findsOneWidget);
    await t.enterText(find.widgetWithText(TextField, 'Keep for sign-in codes and urgent texts').first, '10');
    await settle();
    expect(find.text('Campaigns stop at 90. The other 10 stay free for codes.'), findsOneWidget);
    final saved = await t.runAsync(settings.load);
    expect((saved!.forSlot(1).hourlyKeep, saved.forSlot(1).ordinary.hourlyLimit), (10, 90));
    expect(find.textContaining('kept for sign-in codes: 10 an hour'), findsOneWidget);
  });

  testWidgets('Send settings: a paused SIM says why and when it is tried again', (t) async {
    await open(t, null, before: (settings) async => settings.setSimHealth(
        '{"1":{"label":"SIM 1 · MTN NG","refused":5,"paused_at":"2026-12-27T08:00:00Z","retry_at":"2026-12-27T08:05:00Z","tries":0}}'));
    expect(find.textContaining('Paused: it refused 5 texts in a row. One is tried again at '), findsOneWidget);
    expect(find.text('Try now'), findsOneWidget);
  });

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
