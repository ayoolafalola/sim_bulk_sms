import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sim_bulk_sms/app/app.dart';
import 'package:sim_bulk_sms/app/capability_providers.dart';
import 'package:sim_bulk_sms/app/providers.dart';
import 'package:sim_bulk_sms/app/router.dart';
import 'package:sim_bulk_sms/app/sending_providers.dart';
import 'package:sim_bulk_sms/data/database/app_database.dart';
import 'package:sim_bulk_sms/data/repositories/settings_repository.dart';
import 'package:sim_bulk_sms/platform/contacts_plus/contacts_plus_auth.dart';
import 'package:sim_bulk_sms/platform/contacts_plus/contacts_number_service.dart';
import 'package:sim_bulk_sms/platform/sms/sms_capability_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../support/fakes.dart';

const iphone = SmsCapabilities(
    platform: SmsPlatform.ios,
    canSendDirectly: false,
    usesComposerHandoff: true,
    canSelectSim: false,
    blocker: DirectSendBlocker.none);

/// The member's Contacts++ number, with one conversation.
class FakeNumbers extends ContactsNumberService {
  FakeNumbers() : super(ContactsPlusAuth());
  final sent = <(String, String, String)>[];
  final texts = <NumberText>[
    NumberText(id: 't1', incoming: true, text: 'Hi from Lagos', at: DateTime(2026, 12, 9, 9)),
  ];

  @override
  Future<NumberQuote> quote(String numberId, String to) async =>
      const NumberQuote(countryIso: 'US', centsPerSegment: 1);

  @override
  Future<({NumberSendOutcome outcome, String? error, String? errorCode})> send(
      String numberId, String to, String body) async {
    sent.add((numberId, to, body));
    texts.add(NumberText(id: 't${texts.length + 1}', incoming: false, text: body, at: DateTime(2026, 12, 9, 10)));
    return (outcome: NumberSendOutcome.sent, error: null, errorCode: null);
  }

  @override
  Future<List<NumberText>> thread(String numberId, String other) async =>
      other == '+13125550123' ? [...texts] : const [];

  @override
  Future<List<NumberThread>> threads() async => const [];
}

void main() {
  sqfliteFfiInit();

  testWidgets('an iPhone texts from your Contacts++ number in the conversation, and sees the replies', (t) async {
    t.view.physicalSize = const Size(1080, 2400);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    late Database db;
    await t.runAsync(() async {
      db = await openAppDatabase(databaseFactoryFfi, inMemoryDatabasePath);
      await SettingsRepository(db).setFlag('onboarding_done', true);
    });
    addTearDown(() => t.runAsync(db.close));
    final numbers = FakeNumbers();
    await t.pumpWidget(ProviderScope(
      overrides: [
        databaseProvider.overrideWithValue(db),
        capabilitiesProvider.overrideWith((ref) async => iphone),
        messagesServiceProvider.overrideWithValue(null),
        smsServiceProvider.overrideWithValue(FakeSmsService(iphone)),
        contactsNumberServiceProvider.overrideWithValue(numbers),
        numberTextingProvider.overrideWith((ref) async => const NumberTexting(
            numbers: [ContactsNumber(id: 'n1', number: '+13203131447', countryIso: 'US')], availableCents: 300)),
      ],
      child: const SimBulkSmsApp(),
    ));
    appRouter.go('/messages/compose?to=%2B13125550123');
    Future<void> settle({Finder? until}) async {
      for (var i = 0; i < 60; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
        await t.pump(const Duration(milliseconds: 200));
        if (i >= 3 && (until == null || until.evaluate().isNotEmpty)) return;
      }
    }

    await settle(until: find.text('Hi from Lagos'));
    expect(find.text('Hi from Lagos'), findsOneWidget);
    expect(find.text('Send from your Messages app'), findsNothing);
    expect(find.text('Contacts++ number'), findsWidgets, reason: 'the chip and the bubble say where texts go from');

    await t.enterText(find.widgetWithText(TextField, 'Text from your Contacts++ number'), 'See you at 6');
    await t.tap(find.byTooltip('Send'));
    await settle(until: find.text('See you at 6'));
    expect(numbers.sent.single, ('n1', '+13125550123', 'See you at 6'));
    expect(find.text('See you at 6'), findsOneWidget);
  });
}
