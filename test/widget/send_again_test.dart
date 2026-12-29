import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sim_bulk_sms/app/capability_providers.dart';
import 'package:sim_bulk_sms/app/providers.dart';
import 'package:sim_bulk_sms/data/database/app_database.dart';
import 'package:sim_bulk_sms/data/repositories/campaign_repository.dart';
import 'package:sim_bulk_sms/features/campaigns/campaign_detail_screen.dart';
import 'package:sim_bulk_sms/features/relay/relay_controller.dart';
import 'package:sim_bulk_sms/features/relay/relay_runner.dart';
import 'package:sim_bulk_sms/platform/sms/sms_capability_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Transport implements RelayTransport {
  Map<String, String?>? answers;
  @override
  Future<List<RelayBatch>> claim({bool priorityOnly = false}) async => const [
        RelayBatch(id: 'b1', name: 'App texts', source: 'api', jobs: [
          RelayJob(id: 'j1', to: '+2348031111111', body: 'Hi', name: 'Bola'),
        ]),
      ];
  @override
  Future<void> report(List<Map<String, dynamic>> results) async {}
  @override
  Future<void> reportSims(List<Map<String, Object?>> sims) async {}
  @override
  Future<Map<String, String?>> takeBack(List<String> jobIds) async => answers ?? (throw Exception('offline'));
}

const _android = SmsCapabilities(platform: SmsPlatform.android, canSendDirectly: true,
    usesComposerHandoff: false, canSelectSim: false, blocker: DirectSendBlocker.none);

void main() {
  sqfliteFfiInit();

  testWidgets('Send again on a text from Contacts++ asks it first, and makes no copy', (t) async {
    late Database db;
    late int id;
    final transport = _Transport();
    late RelayRunner runner;
    await t.runAsync(() async {
      db = await openAppDatabase(databaseFactoryFfi, inMemoryDatabasePath);
      runner = RelayRunner(db: db, transport: transport, campaigns: CampaignRepository(db));
      id = (await runner.claim()).single;
      await db.update('campaign_recipients', {'status': 'failed'});
      await db.update('campaigns', {'status': 'failed'});
    });
    addTearDown(() => t.runAsync(db.close));
    await t.pumpWidget(ProviderScope(
      overrides: [
        databaseProvider.overrideWithValue(db),
        relayRunnerProvider.overrideWithValue(runner),
        capabilitiesProvider.overrideWith((ref) async => _android),
      ],
      child: MaterialApp(home: CampaignDetailScreen(campaignId: id)),
    ));
    Future<void> settle() async {
      for (var i = 0; i < 10; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
        await t.pump(const Duration(milliseconds: 100));
      }
    }

    Future<(String, int)> state() async => (await t.runAsync(() async => (
          (await db.query('campaign_recipients')).single['status'] as String,
          (await db.query('campaigns')).length,
        )))!;

    await settle();
    // Being sent again by itself: said so, and nothing goes twice.
    transport.answers = {'j1': 'already'};
    await t.tap(find.text('Send again'));
    await settle();
    expect(find.textContaining('wasn\'t sent twice'), findsOneWidget);
    expect(await state(), ('failed', 1));

    // Contacts++ can't be asked: the person decides.
    transport.answers = null;
    await t.tap(find.text('Send again'));
    await settle();
    expect(find.text('Send without checking?'), findsOneWidget);
    await t.tap(find.text('Cancel'));
    await settle();
    expect(await state(), ('failed', 1));

    transport.answers = {'j1': null};
    await t.tap(find.text('Send again'));
    await settle();
    expect(await state(), ('pending', 1));
  });
}
