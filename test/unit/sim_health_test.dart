import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:sim_bulk_sms/data/database/app_database.dart';
import 'package:sim_bulk_sms/data/repositories/attempt_repository.dart';
import 'package:sim_bulk_sms/data/repositories/campaign_repository.dart';
import 'package:sim_bulk_sms/data/repositories/settings_repository.dart';
import 'package:sim_bulk_sms/domain/models/send_settings.dart';
import 'package:sim_bulk_sms/domain/models/statuses.dart';
import 'package:sim_bulk_sms/domain/services/campaign_planner.dart';
import 'package:sim_bulk_sms/domain/services/send_limits.dart';
import 'package:sim_bulk_sms/domain/services/sim_refusal.dart';
import 'package:sim_bulk_sms/features/campaigns/campaign_labels.dart';
import 'package:sim_bulk_sms/features/sms_sending/send_orchestrator.dart';
import 'package:sim_bulk_sms/features/sms_sending/sim_health.dart';
import 'package:sim_bulk_sms/platform/sms/sms_capability_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const glo = SimSubscription(id: 11, slotIndex: 0, carrier: 'Glo', isDefault: true);
const mtn = SimSubscription(id: 22, slotIndex: 1, carrier: 'MTN');

/// A phone whose SIMs answer as told: null sends, a code refuses.
class FakePhone implements SmsCapabilityService {
  FakePhone(this.subs);
  List<SimSubscription> subs;
  final controller = StreamController<SmsEvent>.broadcast();
  final sent = <({int? sim, String to})>[];
  String? Function(int? sim, String to) refuse = (_, __) => null;

  @override
  Future<SmsCapabilities> getCapabilities() async => SmsCapabilities(
      platform: SmsPlatform.android,
      canSendDirectly: true,
      usesComposerHandoff: false,
      canSelectSim: subs.length > 1,
      blocker: DirectSendBlocker.none);
  @override
  Future<bool> requestRequiredPermissions() async => true;
  @override
  Future<List<SimSubscription>> getAvailableSubscriptions() async => subs;
  @override
  Stream<SmsEvent> get events => controller.stream;
  @override
  Future<SmsOperationResult> sendMessage(SmsSendRequest r) async {
    sent.add((sim: r.subscriptionId, to: r.phoneE164));
    final code = refuse(r.subscriptionId, r.phoneE164);
    controller.add(SmsEvent(
        type: code == null ? 'sendSucceeded' : 'sendFailed',
        campaignRecipientId: r.campaignRecipientId,
        attemptId: r.attemptId,
        errorCode: code,
        errorMessage: code == null ? null : 'Not enough airtime'));
    return const SmsOperationResult(RecipientStatus.submitted);
  }
}

void main() {
  sqfliteFfiInit();
  late Database db;
  late CampaignRepository campaigns;
  late AttemptRepository attempts;
  late SettingsRepository settings;
  late FakePhone phone;
  late SendOrchestrator orch;
  late DateTime now;
  final changes = <SimChange>[];

  const gloOnly = SendSettings(
      delaySeconds: 1, hourlyLimit: 0, dailyLimit: 0, simRules: {1: SimRule(), 2: SimRule(on: false)}, otherSimsOn: false);
  const both = SendSettings(delaySeconds: 1, hourlyLimit: 0, dailyLimit: 0, useAllSims: true);

  Future<int> campaign(int n, {String name = 'Big'}) async {
    final id = await campaigns.createDraft(name: name, template: 'x', platform: 'android');
    await campaigns.saveSnapshot(id, [
      for (var i = 1; i <= n; i++) SnapshotRecipient(name: 'R$i', phoneE164: '+100$i', renderedMessage: 'x'),
    ]);
    return id;
  }

  Future<LimitHit?> run(int id) async {
    final hit = await orch.runAndroid(id);
    await pumpEventQueue();
    await orch.flushEvents();
    return hit;
  }

  setUp(() async {
    db = await openAppDatabase(databaseFactoryFfi, inMemoryDatabasePath);
    campaigns = CampaignRepository(db);
    attempts = AttemptRepository(db);
    settings = SettingsRepository(db);
    phone = FakePhone(const [glo, mtn]);
    now = DateTime.now();
    changes.clear();
    orch = SendOrchestrator(
        sms: phone,
        attempts: attempts,
        campaigns: campaigns,
        settings: settings,
        clock: () => now,
        // Results come back between two texts, as on a phone.
        sleep: (d) async {
          now = now.add(d);
          await pumpEventQueue();
          await orch.flushEvents();
        },
        onSimChange: (c, _) async => changes.add(c))
      ..start();
  });
  tearDown(() async {
    await pumpEventQueue();
    await orch.flushEvents();
    await orch.dispose();
    await db.close();
  });

  group('which SIMs may send', () {
    test('one that is off is never given, whoever asks for it', () {
      const subs = [glo, mtn];
      expect(simsFor(null, subs, gloOnly), [glo]);
      expect(simsFor('all', subs, gloOnly), [glo]);
      expect(simsFor('2', subs, gloOnly), [glo], reason: 'MTN is off');
      expect(simsFor(null, subs, gloOnly, picked: 22), [glo]);
      expect(simsFor(null, const [mtn], gloOnly), isEmpty, reason: 'the only one that may send was taken out');
      expect(simsFor(null, const [], gloOnly), isEmpty, reason: "the phone doesn't say which SIM it would use");
    });

    test('nothing set up: the default SIM; taking turns: all that are on', () {
      expect(simsFor(null, const [glo, mtn], const SendSettings()), [glo]);
      expect(simsFor(null, const [], const SendSettings()), [null]);
      expect(simsFor(null, const [glo, mtn], both), [glo, mtn]);
      expect(simsFor('2', const [glo, mtn], both), [mtn]);
    });

    test('the choice made before there were switches carries over', () async {
      for (final e in {'sim_slot': '1', 'use_all_sims': '0'}.entries) {
        await db.insert('app_settings', {'key': e.key, 'value': e.value}, conflictAlgorithm: ConflictAlgorithm.replace);
      }
      final s = await settings.load();
      expect((s.isOn(1), s.isOn(2)), (true, false));
      await settings.save(s.withSimRule(1, delaySeconds: 9, hourlyLimit: 40));
      final again = await settings.load();
      expect((again.isOn(1), again.isOn(2)), (true, false));
      expect((again.forSlot(1).delaySeconds, again.forSlot(1).hourlyLimit, again.forSlot(1).dailyLimit), (9, 40, 300));
    });

    test('turning one off leaves the others as they were', () {
      final s = const SendSettings().withSimOn(2, false, known: [1, 2]);
      expect((s.isOn(1), s.isOn(2), s.simSlot), (true, false, 1));
      expect(s.withSimOn(2, true, known: [1, 2]).simSlot, isNull);
    });
  });

  test('the only SIM that is on was taken out: texts wait, none go from the other', () async {
    await settings.save(gloOnly);
    phone.subs = const [mtn];
    final id = await campaign(2);
    final hit = await run(id);
    expect(hit!.kind, LimitKind.noSim);
    expect(phone.sent, isEmpty);
    final c = (await campaigns.get(id))!;
    expect((c.status, c.pausedReason), (CampaignStatus.paused, 'no_sim'));
    phone.subs = const [glo, mtn];
    await run(id);
    expect(phone.sent.map((s) => s.sim), [11, 11]);
  });

  test("each SIM keeps its own limit; the other carries on until the phone's own total", () async {
    await settings.save(both.withSimRule(1, hourlyLimit: 1).withSimRule(2, hourlyLimit: 10).copyWith(phoneHourlyLimit: 4));
    final id = await campaign(8);
    final hit = await run(id);
    expect(phone.sent.map((s) => s.sim), [11, 22, 22, 22]);
    expect(hit!.kind, LimitKind.hourly);
  });

  test("the phone's shortest gap holds between texts from different SIMs", () async {
    await settings.save(both.copyWith(phoneDelaySeconds: 5));
    final start = now;
    await run(await campaign(3));
    expect(phone.sent, hasLength(3));
    expect(now.difference(start), greaterThanOrEqualTo(const Duration(seconds: 10)));
  });

  test('two refusals: said once, sending goes on', () async {
    await settings.save(gloOnly);
    phone.refuse = (_, to) => const {'+1001', '+1002', '+1003'}.contains(to) ? 'generic_failure' : null;
    final id = await campaign(6);
    expect(await run(id), isNull);
    expect(changes, [SimChange.refusing]);
    expect(phone.sent, hasLength(6));
    expect((await SimHealth(settings: settings, attempts: attempts).of(1)).name, 'ok', reason: 'it sent again');
    final n = await campaigns.statusCounts(id);
    expect((n[RecipientStatus.failed], n[RecipientStatus.sent]), (3, 3));
  });

  test('five in a row: that SIM pauses, its texts wait, one tries again, then all go', () async {
    await settings.save(gloOnly);
    phone.refuse = (_, __) => 'generic_failure';
    final id = await campaign(8);
    final hit = await run(id);
    expect(phone.sent, hasLength(5));
    expect(phone.sent.map((s) => s.sim).toSet(), {11}, reason: 'none from MTN, which is off');
    expect(changes, [SimChange.refusing, SimChange.paused]);
    expect(hit!.kind, LimitKind.simRefusing);
    expect(hit.resumeAt.difference(now).inMinutes, inInclusiveRange(4, 5));
    var c = (await campaigns.get(id))!;
    expect((c.status, c.pausedReason), (CampaignStatus.paused, 'sim_refusing'));
    expect((await campaigns.statusCounts(id))[RecipientStatus.pending], 8, reason: 'refused ones wait too');

    // After 5 minutes one is tried; still refused: 15 minutes.
    now = hit.resumeAt.add(const Duration(seconds: 1));
    final again = await run(id);
    expect(phone.sent, hasLength(6));
    expect(again!.resumeAt.difference(now).inMinutes, inInclusiveRange(14, 15));
    expect(changes, [SimChange.refusing, SimChange.paused, SimChange.stillPaused]);

    // It works again: that one goes, and the rest follow.
    phone.refuse = (_, __) => null;
    now = again.resumeAt.add(const Duration(seconds: 1));
    expect(await run(id), isNull);
    expect(changes.last, SimChange.recovered);
    c = (await campaigns.get(id))!;
    expect(c.status, CampaignStatus.completed);
    expect((await campaigns.statusCounts(id))[RecipientStatus.sent], 8);
  });

  test('taking turns: one SIM pauses, the other sends everything, the refused ones too', () async {
    await settings.save(both);
    phone.refuse = (sim, _) => sim == 11 ? 'no_service' : null;
    final id = await campaign(14);
    expect(await run(id), isNull);
    expect(phone.sent.where((s) => s.sim == 11), hasLength(5));
    expect((await campaigns.statusCounts(id))[RecipientStatus.sent], 14);
    expect(changes, [SimChange.refusing, SimChange.paused]);
  });

  test('bad numbers and texts that went in part don\'t pause a SIM', () async {
    expect(simRefused('partly_sent'), isFalse);
    expect(simRefused('error_8'), isFalse);
    expect(simRefused('error_30'), isTrue);
    await settings.save(gloOnly);
    phone.refuse = (_, __) => 'partly_sent';
    final id = await campaign(7);
    expect(await run(id), isNull);
    expect(phone.sent, hasLength(7));
    expect(changes, isEmpty);
    expect((await campaigns.statusCounts(id))[RecipientStatus.failed], 7, reason: 'not sent twice by itself');
  });

  test("a sign-in code doesn't wait for a paused SIM: it fails at once, so another way is used", () async {
    await settings.save(gloOnly);
    phone.refuse = (_, __) => 'generic_failure';
    await run(await campaign(5));
    final sent = phone.sent.length;
    final code = await campaign(1, name: 'API · Sign-in codes');
    await campaigns.setSignatureOff(code);
    await campaigns.setPriority(code);
    await run(code);
    expect(phone.sent, hasLength(sent));
    expect((await campaigns.statusCounts(code))[RecipientStatus.failed], 1);
    // A member's own campaign of that name waits like any other.
    final own = await campaign(1, name: 'API · Sign-in codes');
    expect((await run(own))!.kind, LimitKind.simRefusing);
  });

  test('the notices say what happened and what comes next', () {
    final at = DateTime(2026, 12, 27, 9, 5);
    final paused = SimState(label: 'SIM 1 · Glo', refused: 5, reason: 'No airtime', pausedAt: at, retryAt: at);
    final text = simChangeText(SimChange.paused, paused, now: at)!;
    expect(text.title, 'Sending from SIM 1 · Glo is paused');
    expect(text.text, contains('It refused 5 texts in a row. The phone says: No airtime.'));
    expect(simChangeText(SimChange.stillPaused, paused), isNull);
    expect(simChangeText(SimChange.refusing, const SimState(label: 'SIM 1 · Glo', refused: 2))!.text, startsWith('Still sending.'));
  });
}
