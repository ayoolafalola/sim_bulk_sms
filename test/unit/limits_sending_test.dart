import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:sim_bulk_sms/background/background_host.dart';
import 'package:sim_bulk_sms/background/background_job.dart';
import 'package:sim_bulk_sms/data/database/app_database.dart';
import 'package:sim_bulk_sms/data/repositories/attempt_repository.dart';
import 'package:sim_bulk_sms/data/repositories/campaign_repository.dart';
import 'package:sim_bulk_sms/data/repositories/contact_repository.dart';
import 'package:sim_bulk_sms/data/repositories/group_repository.dart';
import 'package:sim_bulk_sms/data/repositories/schedule_repository.dart';
import 'package:sim_bulk_sms/data/repositories/settings_repository.dart';
import 'package:sim_bulk_sms/domain/models/pro.dart';
import 'package:sim_bulk_sms/domain/models/send_settings.dart';
import 'package:sim_bulk_sms/domain/models/statuses.dart';
import 'package:sim_bulk_sms/domain/services/campaign_planner.dart';
import 'package:sim_bulk_sms/domain/services/send_limits.dart';
import 'package:sim_bulk_sms/features/campaigns/campaign_composer.dart';
import 'package:sim_bulk_sms/features/scheduling/next_wake.dart';
import 'package:sim_bulk_sms/features/scheduling/schedule_runner.dart';
import 'package:sim_bulk_sms/features/sms_sending/send_orchestrator.dart';
import 'package:sim_bulk_sms/platform/contacts_plus/contacts_number_service.dart';
import 'package:sim_bulk_sms/platform/sms/sms_capability_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const androidOk = SmsCapabilities(
    platform: SmsPlatform.android,
    canSendDirectly: true,
    usesComposerHandoff: false,
    canSelectSim: false,
    blocker: DirectSendBlocker.none);

class FakeSms implements SmsCapabilityService {
  final controller = StreamController<SmsEvent>.broadcast();
  final sentTo = <String>[];
  final bodies = <String>[];
  @override
  Future<SmsCapabilities> getCapabilities() async => androidOk;
  @override
  Future<bool> requestRequiredPermissions() async => true;
  @override
  Future<List<SimSubscription>> getAvailableSubscriptions() async => const [];
  @override
  Stream<SmsEvent> get events => controller.stream;
  @override
  Future<SmsOperationResult> sendMessage(SmsSendRequest r) async {
    sentTo.add(r.phoneE164);
    bodies.add(r.body);
    controller.add(SmsEvent(type: 'sendSucceeded', campaignRecipientId: r.campaignRecipientId, attemptId: r.attemptId));
    return const SmsOperationResult(RecipientStatus.submitted);
  }
}

/// A phone with two SIMs; [gone] SIMs refuse texts.
class FakeDualSim extends FakeSms {
  final simsUsed = <int?>[];
  final gone = <int>{};
  @override
  Future<SmsCapabilities> getCapabilities() async => const SmsCapabilities(
      platform: SmsPlatform.android,
      canSendDirectly: true,
      usesComposerHandoff: false,
      canSelectSim: true,
      blocker: DirectSendBlocker.none);
  @override
  Future<List<SimSubscription>> getAvailableSubscriptions() async =>
      const [SimSubscription(id: 1, slotIndex: 0), SimSubscription(id: 2, slotIndex: 1)];
  @override
  Future<SmsOperationResult> sendMessage(SmsSendRequest r) async {
    simsUsed.add(r.subscriptionId);
    if (gone.contains(r.subscriptionId)) {
      return const SmsOperationResult(RecipientStatus.failed, errorCode: 'subscription_unavailable');
    }
    return super.sendMessage(r);
  }
}

/// Texts from a Contacts++ number; [refuseAfter] texts, it says the credit ran out.
class FakeNumbers implements NumberSender {
  FakeNumbers({this.refuseAfter});
  final int? refuseAfter;
  final sent = <(String, String)>[];
  @override
  Future<({NumberSendOutcome outcome, String? error, String? errorCode})> send(
      String numberId, String to, String body) async {
    if (refuseAfter != null && sent.length >= refuseAfter!) {
      return (outcome: NumberSendOutcome.refused, error: 'Add call credit to send texts.', errorCode: 'no_credit');
    }
    sent.add((numberId, to));
    return (outcome: NumberSendOutcome.sent, error: null, errorCode: null);
  }
}

/// A phone that can't send texts by itself (an iPhone).
class FakeIphone extends FakeSms {
  @override
  Future<SmsCapabilities> getCapabilities() async => const SmsCapabilities(
      platform: SmsPlatform.ios,
      canSendDirectly: false,
      usesComposerHandoff: true,
      canSelectSim: false,
      blocker: DirectSendBlocker.none);
}

class FakeHost implements BackgroundHost {
  int checks = 0;
  @override
  Future<int> checksAsked() async => checks;
  final queue = <BackgroundJobRequest>[];
  final results = <String>[];
  final wakes = <DateTime?>[];
  @override
  Future<BackgroundJobRequest?> takeJob() async => queue.isEmpty ? null : queue.removeAt(0);
  @override
  Future<void> progress({required String title, String? text, int done = 0, int total = 0, int? campaignId}) async {}
  @override
  Future<void> notifyResult(String title, String text, {int? resumeCampaignId}) async => results.add('$title — $text');
  @override
  set onPause(Future<void> Function(int campaignId)? handler) {}
  @override
  Future<bool> scheduleWake(DateTime? at) async {
    wakes.add(at);
    return true;
  }

  @override
  Future<bool> finish() async => true;
  @override
  Future<void> stopped() async {}
  @override
  Future<void> failed() async {}
}

void main() {
  sqfliteFfiInit();
  late Database db;
  late CampaignRepository campaigns;
  late AttemptRepository attempts;
  late SettingsRepository settings;
  late FakeSms sms;
  final sleeps = <Duration>[];

  SendOrchestrator orchestrator() {
    final o = SendOrchestrator(
        sms: sms, attempts: attempts, campaigns: campaigns, settings: settings, sleep: (d) async => sleeps.add(d))
      ..start();
    addTearDown(() async {
      await pumpEventQueue();
      await o.flushEvents();
    });
    return o;
  }

  Future<int> campaign(int n) async {
    final id = await campaigns.createDraft(name: 'Big', template: 'x', platform: 'android');
    await campaigns.saveSnapshot(id, [
      for (var i = 1; i <= n; i++) SnapshotRecipient(name: 'R$i', phoneE164: '+100$i', renderedMessage: 'x'),
    ]);
    return id;
  }

  setUp(() async {
    db = await openAppDatabase(databaseFactoryFfi, inMemoryDatabasePath);
    campaigns = CampaignRepository(db);
    attempts = AttemptRepository(db);
    settings = SettingsRepository(db);
    sms = FakeSms();
    sleeps.clear();
  });
  tearDown(() => db.close());

  test('settings round-trip and defaults', () async {
    expect((await settings.load()).delaySeconds, 3);
    await settings.save(const SendSettings(delaySeconds: 7, hourlyLimit: 0, dailyLimit: 50, defaultRegion: 'GH'));
    final s = await settings.load();
    expect((s.delaySeconds, s.hourlyLimit, s.dailyLimit, s.defaultRegion), (7, 0, 50, 'GH'));
  });

  test('uses the configured delay between messages', () async {
    await settings.save(const SendSettings(delaySeconds: 5, hourlyLimit: 0, dailyLimit: 0));
    await orchestrator().runAndroid(await campaign(3));
    expect(sleeps, everyElement(const Duration(seconds: 5)));
    expect(sms.sentTo, hasLength(3));
  });

  test("Comeriver's own relayed texts go without the free signature; others keep it", () async {
    await settings.save(const SendSettings(delaySeconds: 1, hourlyLimit: 0, dailyLimit: 0));
    final own = await campaign(1);
    await campaigns.setSignatureOff(own);
    await orchestrator().runAndroid(own);
    await orchestrator().runAndroid(await campaign(1));
    expect(sms.bodies, ['x', 'x\n$freeSignature']);
  });

  test('all SIMs: texts take turns, each SIM keeps the delay and limits', () async {
    final dual = sms = FakeDualSim();
    await settings.save(const SendSettings(delaySeconds: 4, hourlyLimit: 2, dailyLimit: 0, useAllSims: true));
    expect((await settings.load()).useAllSims, isTrue);
    final hit = await orchestrator().runAndroid(await campaign(5));
    expect(dual.simsUsed, [1, 2, 1, 2], reason: 'two an hour on each of two SIMs');
    expect(hit!.kind, LimitKind.hourly);
    expect(sleeps, everyElement(const Duration(seconds: 2)));
  });

  test('all SIMs: a SIM that goes away leaves the turn; one SIM chosen is kept', () async {
    final dual = sms = FakeDualSim()..gone.add(2);
    await settings.save(const SendSettings(delaySeconds: 1, hourlyLimit: 0, dailyLimit: 0, useAllSims: true));
    await orchestrator().runAndroid(await campaign(4));
    expect(dual.simsUsed, [1, 2, 1, 1]);
    expect(dual.sentTo, hasLength(3));

    dual.simsUsed.clear();
    await orchestrator().runAndroid(await campaign(2), subscriptionId: 1);
    expect(dual.simsUsed, [1, 1]);
  });

  test('one SIM chosen in Send settings or on the web: every text goes from it', () async {
    final dual = sms = FakeDualSim();
    await settings.save(const SendSettings(delaySeconds: 1, hourlyLimit: 0, dailyLimit: 0, simRules: {2: SimRule()}, otherSimsOn: false));
    expect((await settings.load()).simSlot, 2);
    await orchestrator().runAndroid(await campaign(3));
    expect(dual.simsUsed, [2, 2, 2]);

    // The web can't use a SIM that is off here, whatever it asks for.
    dual.simsUsed.clear();
    final fromWeb = await campaign(2);
    await campaigns.setSimChoice(fromWeb, 'all');
    await orchestrator().runAndroid(fromWeb);
    expect(dual.simsUsed, [2, 2]);

    // Nor one that isn't in the phone: the one that is on sends.
    dual.simsUsed.clear();
    final gone = await campaign(1);
    await campaigns.setSimChoice(gone, '3');
    await orchestrator().runAndroid(gone);
    expect(dual.simsUsed, [2]);
    expect(dual.sentTo, hasLength(6));
  });

  test('hourly limit: sends up to the limit, then pauses with a resume time', () async {
    await settings.save(const SendSettings(delaySeconds: 1, hourlyLimit: 2, dailyLimit: 0));
    final id = await campaign(5);
    final before = DateTime.now();
    final hit = await orchestrator().runAndroid(id);
    expect(sms.sentTo, hasLength(2));
    expect(hit!.kind, LimitKind.hourly);
    final c = (await campaigns.get(id))!;
    expect(c.status, CampaignStatus.paused);
    expect(c.pausedReason, 'hourly_limit');
    expect(c.resumeAt!.difference(before).inMinutes, inInclusiveRange(59, 60));
    expect((await campaigns.statusCounts(id))[RecipientStatus.pending], 3);
    expect(await campaigns.nextResume(), isNotNull);
    expect(await campaigns.dueResumes(DateTime.now()), isEmpty);
    expect(await campaigns.dueResumes(c.resumeAt!), [id]);
  });

  /// A sign-in code Contacts++ handed over.
  Future<int> code(String to) async {
    final id = await campaigns.createDraft(name: 'API · Sign-in codes', template: 'Code', platform: 'android');
    await campaigns.setSignatureOff(id);
    await campaigns.setPriority(id);
    await campaigns.saveSnapshot(id, [SnapshotRecipient(name: to, phoneE164: to, renderedMessage: 'Code')]);
    return id;
  }

  test('campaigns stop before the part of the limit kept for sign-in codes, which still go', () async {
    await settings.save(const SendSettings(delaySeconds: 1, hourlyLimit: 4, dailyLimit: 0, hourlyKeep: 2));
    expect((await settings.load()).hourlyKeep, 2);
    final id = await campaign(5);
    expect((await orchestrator().runAndroid(id))!.kind, LimitKind.hourly);
    expect(sms.sentTo, hasLength(2));

    await orchestrator().runAndroid(await code('+15550001'));
    await orchestrator().runAndroid(await code('+15550002'));
    expect(sms.sentTo.skip(2), ['+15550001', '+15550002']);

    // The whole limit is used: it fails at once, so another way is tried.
    final third = await code('+15550003');
    expect(await orchestrator().runAndroid(third), isNull);
    expect(sms.sentTo, hasLength(4));
    expect((await db.query('campaign_recipients', where: 'campaign_id = ?', whereArgs: [third])).single['last_error_code'],
        'cannot_send_now');
  });

  test('a code that arrives during a campaign goes before its next text, also a second one', () async {
    await settings.save(const SendSettings(delaySeconds: 3, hourlyLimit: 0, dailyLimit: 0));
    final id = await campaign(6);
    final host = FakeHost()..queue.add(BackgroundJobRequest.send(id));
    final schedules = ScheduleRepository(db);
    final composer =
        CampaignComposer(contacts: ContactRepository(db), groups: GroupRepository(db), campaigns: campaigns);
    var claims = 0, reports = 0;
    int? codes;
    // A push comes in after the first and the third text.
    final pushes = sms.events.listen((_) {
      if (sms.sentTo.length == 1 || sms.sentTo.length == 3) host.checks++;
    });
    addTearDown(pushes.cancel);
    await BackgroundJob(
      host: host,
      sms: sms,
      orchestrator: orchestrator(),
      campaigns: campaigns,
      schedules: schedules,
      runner: ScheduleRunner(schedules: schedules, campaigns: campaigns, composer: composer),
      claimPriority: () async {
        claims++;
        if (claims == 2) codes = await code('+15550001');
        if (claims == 3) {
          await campaigns.appendRecipients(
              codes!, [const SnapshotRecipient(name: 'B', phoneE164: '+15550002', renderedMessage: 'Code')]);
        }
      },
      reportRelay: () async => reports++,
      sleep: (_) async {},
      waitForCallbacks: Duration.zero,
    ).run();
    expect(sms.sentTo, hasLength(8));
    expect(sms.sentTo.indexOf('+15550001'), inInclusiveRange(1, 3));
    expect(sms.sentTo.indexOf('+15550002'), inInclusiveRange(3, 6));
    expect(sms.sentTo.toSet(), hasLength(8), reason: 'nobody twice');
    expect((await campaigns.get(id))!.status, CampaignStatus.completed);
    expect((await campaigns.get(codes!))!.status, CampaignStatus.completed);
    expect(reports, greaterThan(1));
  });

  test('starting while at the limit waits and resumes by itself', () async {
    await settings.save(const SendSettings(delaySeconds: 1, hourlyLimit: 1, dailyLimit: 0));
    await orchestrator().runAndroid(await campaign(1)); // uses the hour's only slot
    final b = await campaign(2);
    final hit = await orchestrator().runAndroid(b);
    expect(hit, isNotNull);
    expect(sms.sentTo, hasLength(1));
    final c = (await campaigns.get(b))!;
    expect(c.status, CampaignStatus.paused);
    expect(c.resumeAt, isNotNull);
  });

  test('pausing yourself clears the automatic resume', () async {
    await settings.save(const SendSettings(delaySeconds: 1, hourlyLimit: 1, dailyLimit: 0));
    final id = await campaign(3);
    await orchestrator().runAndroid(id);
    await attempts.markRunning(id); // as if it resumed
    await campaigns.requestPause(id);
    final c = (await campaigns.get(id))!;
    expect(c.pausedReason, 'user');
    expect(c.resumeAt, isNull);
    expect(await campaigns.nextResume(), isNull);
  });

  test('background service resumes a limit-paused campaign when its time comes, and wakes up for it', () async {
    await settings.save(const SendSettings(delaySeconds: 1, hourlyLimit: 0, dailyLimit: 0));
    final id = await campaign(2);
    await attempts.markRunning(id);
    final resumeAt = DateTime.now().subtract(const Duration(minutes: 1));
    await campaigns.pauseForLimit(id, LimitKind.daily, resumeAt);
    final schedules = ScheduleRepository(db);
    expect(await nextWakeUp(schedules, campaigns), isNotNull);

    final host = FakeHost()..queue.add(const BackgroundJobRequest.check());
    final composer =
        CampaignComposer(contacts: ContactRepository(db), groups: GroupRepository(db), campaigns: campaigns);
    await BackgroundJob(
      host: host,
      sms: sms,
      orchestrator: orchestrator(),
      campaigns: campaigns,
      schedules: schedules,
      runner: ScheduleRunner(schedules: schedules, campaigns: campaigns, composer: composer),
      sleep: (_) async {},
      waitForCallbacks: Duration.zero,
    ).run();
    expect(sms.sentTo, hasLength(2));
    expect((await campaigns.get(id))!.status, CampaignStatus.completed);
    expect(host.wakes.last, isNull); // nothing left to wake for
  });

  test('a send that hits the limit is reported with its resume time', () async {
    await settings.save(const SendSettings(delaySeconds: 1, hourlyLimit: 1, dailyLimit: 0));
    final id = await campaign(3);
    final host = FakeHost()..queue.add(BackgroundJobRequest.send(id));
    final schedules = ScheduleRepository(db);
    final composer =
        CampaignComposer(contacts: ContactRepository(db), groups: GroupRepository(db), campaigns: campaigns);
    await BackgroundJob(
      host: host,
      sms: sms,
      orchestrator: orchestrator(),
      campaigns: campaigns,
      schedules: schedules,
      runner: ScheduleRunner(schedules: schedules, campaigns: campaigns, composer: composer),
      sleep: (_) async {},
      waitForCallbacks: Duration.zero,
    ).run();
    expect(host.results.single, startsWith('Big paused — Hourly limit reached. Resumes automatically at '));
    expect(host.wakes.last, (await campaigns.get(id))!.resumeAt);
  });

  test('the Contacts++ number chosen in Send settings sends every text, on any phone, without the SIM', () async {
    sms = FakeIphone();
    final numbers = FakeNumbers();
    await settings.save(const SendSettings(delaySeconds: 1, hourlyLimit: 1, dailyLimit: 0).withNumber('n1'));
    expect((await settings.load()).simChoice, 'number:n1');
    final id = await campaign(3);
    final o = SendOrchestrator(
        sms: sms,
        attempts: attempts,
        campaigns: campaigns,
        settings: settings,
        numbers: numbers,
        sleep: (d) async => sleeps.add(d))
      ..start();
    expect(await o.runAndroid(id), isNull, reason: "the SIM's hourly limit is for the SIM");
    expect(numbers.sent, [('n1', '+1001'), ('n1', '+1002'), ('n1', '+1003')]);
    expect(sms.sentTo, isEmpty);
    expect((await campaigns.get(id))!.status, CampaignStatus.completed);
  });

  test('out of call credit, sending from the number pauses instead of failing the rest', () async {
    final numbers = FakeNumbers(refuseAfter: 1);
    await settings.save(const SendSettings(delaySeconds: 1, hourlyLimit: 0, dailyLimit: 0).withNumber('n1'));
    final id = await campaign(3);
    await SendOrchestrator(
            sms: sms,
            attempts: attempts,
            campaigns: campaigns,
            settings: settings,
            numbers: numbers,
            sleep: (d) async {})
        .runAndroid(id);
    expect(numbers.sent, hasLength(1));
    final c = await campaigns.get(id);
    expect(c!.status, CampaignStatus.paused);
    final statuses = (await campaigns.recipients(id)).map((r) => r.status).toList();
    expect(statuses, [RecipientStatus.sent, RecipientStatus.failed, RecipientStatus.pending]);
  });

  test("a SIM chosen on the web wins over the number in Send settings", () async {
    final numbers = FakeNumbers();
    await settings.save(const SendSettings(delaySeconds: 1, hourlyLimit: 0, dailyLimit: 0).withNumber('n1'));
    final id = await campaign(1);
    await campaigns.setSimChoice(id, 'all');
    await SendOrchestrator(
            sms: sms,
            attempts: attempts,
            campaigns: campaigns,
            settings: settings,
            numbers: numbers,
            sleep: (d) async {})
        .runAndroid(id);
    expect(numbers.sent, isEmpty);
    expect(sms.sentTo, ['+1001']);
  });
}
