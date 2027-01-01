import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:sim_bulk_sms/background/background_host.dart';
import 'package:sim_bulk_sms/background/background_job.dart';
import 'package:sim_bulk_sms/data/database/app_database.dart';
import 'package:sim_bulk_sms/data/repositories/attempt_repository.dart';
import 'package:sim_bulk_sms/data/repositories/campaign_repository.dart';
import 'package:sim_bulk_sms/domain/services/campaign_planner.dart';
import 'package:sim_bulk_sms/data/repositories/contact_repository.dart';
import 'package:sim_bulk_sms/data/repositories/group_repository.dart';
import 'package:sim_bulk_sms/data/repositories/schedule_repository.dart';
import 'package:sim_bulk_sms/domain/models/campaign.dart';
import 'package:sim_bulk_sms/domain/models/contact.dart';
import 'package:sim_bulk_sms/domain/models/schedule.dart';
import 'package:sim_bulk_sms/domain/models/statuses.dart';
import 'package:sim_bulk_sms/features/campaigns/campaign_composer.dart';
import 'package:sim_bulk_sms/features/scheduling/schedule_runner.dart';
import 'package:sim_bulk_sms/features/sms_sending/send_orchestrator.dart';
import 'package:sim_bulk_sms/platform/sms/sms_capability_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const androidOk = SmsCapabilities(platform: SmsPlatform.android, canSendDirectly: true,
    usesComposerHandoff: false, canSelectSim: false, blocker: DirectSendBlocker.none);
const androidNoPermission = SmsCapabilities(platform: SmsPlatform.android, canSendDirectly: false,
    usesComposerHandoff: false, canSelectSim: false, blocker: DirectSendBlocker.permissionDenied,
    messageForUser: 'SMS permission is required to send through your SIM.');

class FakeSms implements SmsCapabilityService {
  FakeSms(this.caps);
  SmsCapabilities caps;
  final controller = StreamController<SmsEvent>.broadcast();
  final sentTo = <String>[];
  bool callbacks = true; // emit sendSucceeded + deliveryReported for each send
  @override Future<SmsCapabilities> getCapabilities() async => caps;
  @override Future<bool> requestRequiredPermissions() async => true;
  @override Future<List<SimSubscription>> getAvailableSubscriptions() async => const [];
  @override Stream<SmsEvent> get events => controller.stream;
  @override
  Future<SmsOperationResult> sendMessage(SmsSendRequest r) async {
    sentTo.add(r.phoneE164);
    if (callbacks) {
      for (final t in ['sendSucceeded', 'deliveryReported']) {
        controller.add(SmsEvent(type: t, campaignRecipientId: r.campaignRecipientId, attemptId: r.attemptId));
      }
    }
    return const SmsOperationResult(RecipientStatus.submitted);
  }
}

class FakeHost implements BackgroundHost {
  int checks = 0;
  @override
  Future<int> checksAsked() async => checks;
  final queue = <BackgroundJobRequest>[];
  final results = <String>[];
  final progressLog = <String>[];
  final wakes = <DateTime?>[];
  /// Jobs to add the first time the service tries to finish (arrived meanwhile).
  List<BackgroundJobRequest> lateJobs = [];
  int finishes = 0;
  @override Future<BackgroundJobRequest?> takeJob() async => queue.isEmpty ? null : queue.removeAt(0);
  /// Campaign ids offered for Pause, one per progress update (null: no Pause button).
  final pauseOffers = <int?>[];
  /// Campaign ids offered for Resume, one per result.
  final resumeOffers = <int?>[];
  Future<void> Function(int campaignId)? pauseHandler;
  /// Pause tapped on the notification.
  Future<void> tapPause(int campaignId) => pauseHandler!(campaignId);
  @override set onPause(Future<void> Function(int campaignId)? handler) => pauseHandler = handler;
  @override
  Future<void> progress({required String title, String? text, int done = 0, int total = 0, int? campaignId}) async {
    progressLog.add('$title: $text');
    pauseOffers.add(campaignId);
  }
  @override
  Future<void> notifyResult(String title, String text, {int? resumeCampaignId}) async {
    results.add('$title — $text');
    resumeOffers.add(resumeCampaignId);
  }
  @override Future<bool> scheduleWake(DateTime? at) async { wakes.add(at); return true; }
  @override
  Future<bool> finish() async {
    finishes++;
    if (lateJobs.isNotEmpty) { queue.addAll(lateJobs); lateJobs = []; return false; }
    return true;
  }
  @override Future<void> stopped() async {}
  @override Future<void> failed() async {}
}

void main() {
  sqfliteFfiInit();
  late Database db;
  late CampaignRepository campaigns;
  late ScheduleRepository schedules;
  late CampaignComposer composer;
  late FakeSms sms;
  late FakeHost host;
  late SendOrchestrator orch;
  late DateTime now;
  late int groupId;

  final faults = <String>[];
  BackgroundJob job({Future<void> Function()? shareReplies, Future<bool> Function()? signInEnded,
          Future<List<int>> Function()? claimRelay, Future<void> Function()? reportRelay}) => BackgroundJob(
        shareReplies: shareReplies, signInEnded: signInEnded, claimRelay: claimRelay, reportRelay: reportRelay,
        onFault: (step, error, _) async => faults.add('$step: ${error.runtimeType}'),
        repliesLimit: const Duration(milliseconds: 50), stepLimit: const Duration(milliseconds: 50),
        host: host, sms: sms, orchestrator: orch, campaigns: campaigns, schedules: schedules,
        runner: ScheduleRunner(schedules: schedules, campaigns: campaigns, composer: composer),
        clock: () => now,
        sleep: (d) async { now = now.add(d); await Future<void>.delayed(Duration.zero); },
      );

  Future<int> campaign(int people) async {
    final contacts = ContactRepository(db);
    for (var i = 1; i <= people; i++) {
      final id = await contacts.add(Contact(name: 'P$i', phoneRaw: '+10$i', phoneNormalized: '+10$i'));
      await GroupRepository(db).addContacts(groupId, [id]);
    }
    final plan = await composer.plan(template: 'Hi {first_name}', groupIds: {groupId}, contactIds: {});
    return composer.save(name: 'Reminder', template: 'Hi {first_name}', platform: 'android', plan: plan,
        audience: CampaignAudience(groupIds: {groupId}));
  }

  setUp(() async {
    faults.clear();
    db = await openAppDatabase(databaseFactoryFfi, inMemoryDatabasePath);
    campaigns = CampaignRepository(db);
    schedules = ScheduleRepository(db);
    composer = CampaignComposer(contacts: ContactRepository(db), groups: GroupRepository(db), campaigns: campaigns);
    sms = FakeSms(androidOk);
    host = FakeHost();
    orch = SendOrchestrator(sms: sms, attempts: AttemptRepository(db), campaigns: campaigns, sleep: (_) async {})..start();
    now = DateTime(2026, 10, 25, 8); // Sunday 08:00
    groupId = await GroupRepository(db).create('G');
  });
  tearDown(() async { await pumpEventQueue(); await orch.flushEvents(); await orch.dispose(); await db.close(); });

  test('send job: sends everyone, waits for callbacks, reports, sets next wake-up, finishes', () async {
    final id = await campaign(3);
    await schedules.save(id, ScheduleSpec.weekly(weekdays: CampaignSchedule.bit(DateTime.sunday), minuteOfDay: 480),
        now: now);
    host.queue.add(BackgroundJobRequest.send(id));
    await job().run();
    expect(sms.sentTo, hasLength(3));
    expect(await campaigns.statusCounts(id), {RecipientStatus.delivered: 3});
    expect((await campaigns.get(id))!.status, CampaignStatus.completed);
    expect(host.results.single, 'Reminder finished — 3 delivered');
    expect(host.wakes.last, DateTime(2026, 11, 1, 8));
    expect(host.finishes, 1);
  });

  test('relayed texts: results go back to Contacts++ with the app closed, even if reporting fails', () async {
    final id = await campaign(2);
    host.queue.add(BackgroundJobRequest.send(id));
    var reports = 0;
    await BackgroundJob(
      host: host, sms: sms, orchestrator: orch, campaigns: campaigns, schedules: schedules,
      runner: ScheduleRunner(schedules: schedules, campaigns: campaigns, composer: composer),
      clock: () => now,
      sleep: (d) async { now = now.add(d); await Future<void>.delayed(Duration.zero); },
      reportRelay: () async {
        reports++;
        throw StateError('offline');
      },
    ).run();
    expect(sms.sentTo, hasLength(2));
    expect(reports, 3, reason: 'after sending, after delivery reports, before finishing');
    expect(host.finishes, 1);
  });

  test('campaign cut off mid-send (process killed): the restarted service carries on, no duplicates', () async {
    final id = await campaign(3);
    final attempts = AttemptRepository(db);
    final first = (await attempts.nextPending(id))!;
    final a = await attempts.beginAttempt(first.id, 'android');
    await attempts.applyResult(a, RecipientStatus.submitted);
    await attempts.markRunning(id);
    // --- process killed; the service restarts (START_REDELIVER_INTENT) ---
    await attempts.recoverInterrupted();
    final paused = (await campaigns.get(id))!;
    expect(paused.status, CampaignStatus.paused);
    expect(paused.pausedReason, 'interrupted');
    expect(await campaigns.interrupted(), [id]);
    host.queue.add(const BackgroundJobRequest.check());
    await job().run();
    expect(sms.sentTo, ['+102', '+103'], reason: 'only the untouched recipients');
    expect(await campaigns.statusCounts(id), {RecipientStatus.unknown: 1, RecipientStatus.delivered: 2});
    expect(await campaigns.interrupted(), isEmpty);
  });

  test('a campaign you paused yourself is not resumed', () async {
    final id = await campaign(2);
    await AttemptRepository(db).markRunning(id);
    await campaigns.requestPause(id);
    await AttemptRepository(db).recoverInterrupted();
    host.queue.add(const BackgroundJobRequest.check());
    await job().run();
    expect(sms.sentTo, isEmpty);
    expect((await campaigns.get(id))!.pausedReason, 'user');
  });

  test('interrupted campaign that cannot send now stays paused for you, without retrying every wake-up', () async {
    final id = await campaign(2);
    await AttemptRepository(db).markRunning(id);
    await AttemptRepository(db).recoverInterrupted();
    sms.caps = androidNoPermission;
    host.queue.add(const BackgroundJobRequest.check());
    await job().run();
    expect(sms.sentTo, isEmpty);
    expect((await campaigns.get(id))!.status, CampaignStatus.paused);
    expect(await campaigns.interrupted(), isEmpty);
    expect(host.results.single, startsWith('Reminder was not sent'));
  });

  BackgroundJob relayJob(Future<List<int>> Function() claim) => BackgroundJob(
        host: host, sms: sms, orchestrator: orch, campaigns: campaigns, schedules: schedules,
        runner: ScheduleRunner(schedules: schedules, campaigns: campaigns, composer: composer),
        clock: () => now,
        sleep: (d) async { now = now.add(d); await Future<void>.delayed(Duration.zero); },
        claimRelay: claim,
      );

  test('every wake-up claims texts from the browser or API and sends them', () async {
    final id = await campaign(2);
    var claims = 0;
    host.queue.add(const BackgroundJobRequest.check());
    await relayJob(() async {
      claims++;
      return [id];
    }).run();
    expect(claims, 1);
    expect(sms.sentTo, hasLength(2));
    expect((await campaigns.get(id))!.status, CampaignStatus.completed);
  });

  test('relay: texts added to a campaign while it was finishing are sent too', () async {
    final id = await campaign(1);
    sms.callbacks = false; // it waits for delivery reports, still "running"
    var added = false;
    host.queue.add(BackgroundJobRequest.send(id));
    await BackgroundJob(
      host: host, sms: sms, orchestrator: orch, campaigns: campaigns, schedules: schedules,
      runner: ScheduleRunner(schedules: schedules, campaigns: campaigns, composer: composer),
      clock: () => now,
      sleep: (d) async {
        if (!added) {
          added = true;
          await campaigns.appendRecipients(id, [const SnapshotRecipient(name: 'Late', phoneE164: '+2348035555555', renderedMessage: 'Hi')]);
        }
        now = now.add(d);
        await Future<void>.delayed(Duration.zero);
      },
    ).run();
    expect(sms.sentTo, hasLength(2));
    expect(sms.sentTo.last, '+2348035555555');
  });

  test('relay: a campaign asked for twice (push and wake-up) is sent once, quietly', () async {
    final id = await campaign(2);
    host.queue.addAll([BackgroundJobRequest.send(id), const BackgroundJobRequest.check()]);
    await relayJob(() async => [id]).run();
    expect(sms.sentTo, hasLength(2));
    expect(host.results, ['Reminder finished — 2 delivered']);
  });

  test('relay: nothing claimed when this phone cannot send texts by itself, or when offline', () async {
    sms.caps = androidNoPermission;
    var claims = 0;
    host.queue.add(const BackgroundJobRequest.check());
    await relayJob(() async {
      claims++;
      return const [];
    }).run();
    expect(claims, 0, reason: 'the texts wait on the server instead');
    sms.caps = androidOk;
    host.queue.add(const BackgroundJobRequest.check());
    await relayJob(() async => throw StateError('offline')).run();
    expect(host.results, isEmpty);
  });

  test('Pause on the notification: offered while sending, stops after the current message, offers Resume', () async {
    final id = await campaign(3);
    var sends = 0;
    final o = SendOrchestrator(sms: sms, attempts: AttemptRepository(db), campaigns: campaigns, sleep: (_) async {
      // Let the progress ticker run while texts are going out.
      await Future<void>.delayed(const Duration(milliseconds: 20));
      if (++sends == 1) await host.tapPause(id);
    });
    host.queue.add(BackgroundJobRequest.send(id));
    await BackgroundJob(
      host: host, sms: sms, orchestrator: o, campaigns: campaigns, schedules: schedules,
      runner: ScheduleRunner(schedules: schedules, campaigns: campaigns, composer: composer),
      clock: () => now,
      sleep: (d) async { now = now.add(d); await Future<void>.delayed(Duration.zero); },
      progressEvery: const Duration(milliseconds: 5),
    ).run();
    await o.dispose();
    expect(host.pauseOffers, contains(id), reason: 'Pause shown while sending');
    expect(host.pauseOffers.first, isNull, reason: 'not while starting');
    expect(host.pauseOffers.last, isNull, reason: 'not while waiting for delivery reports');
    expect(sms.sentTo, hasLength(1));
    final c = (await campaigns.get(id))!;
    expect(c.status, CampaignStatus.paused);
    expect(c.pausedReason, 'user');
    expect((await campaigns.statusCounts(id))[RecipientStatus.pending], 2);
    expect(host.results.single, startsWith('Reminder paused'));
    expect(host.resumeOffers.single, id);

    // A later wake-up leaves it paused; Resume on the notification sends the rest.
    host.queue.add(const BackgroundJobRequest.check());
    await job().run();
    expect(sms.sentTo, hasLength(1));
    host.queue.add(BackgroundJobRequest.send(id)); // what Resume asks the service for
    await job().run();
    expect(sms.sentTo, hasLength(3));
    expect((await campaigns.get(id))!.status, CampaignStatus.completed);
    expect(host.resumeOffers.last, isNull, reason: 'finished: nothing to resume');
  });

  test('check job: runs a due weekly schedule with the current members', () async {
    final id = await campaign(2);
    await schedules.save(id, ScheduleSpec.weekly(weekdays: CampaignSchedule.bit(DateTime.sunday), minuteOfDay: 480),
        now: DateTime(2026, 10, 21));
    host.queue.add(const BackgroundJobRequest.check());
    await job().run();
    expect(sms.sentTo, hasLength(2));
    final s = (await schedules.forCampaign(id))!;
    expect(s.lastOutcome, ScheduleOutcome.started);
    final run = (await campaigns.get(s.lastRunCampaignId!))!;
    expect(run.status, CampaignStatus.completed);
    expect(host.results.single, startsWith('Reminder · Sun 25 Oct 2026, 08:00 finished'));
  });

  test('missed run (phone was off) is skipped with a notification, nothing sent', () async {
    final id = await campaign(1);
    await schedules.save(id, ScheduleSpec.weekly(weekdays: CampaignSchedule.bit(DateTime.sunday), minuteOfDay: 480),
        now: DateTime(2026, 10, 21));
    now = DateTime(2026, 10, 25, 11); // 3 hours late
    host.queue.add(const BackgroundJobRequest.check());
    await job().run();
    expect(sms.sentTo, isEmpty);
    expect(host.results.single, 'Reminder — Skipped: more than 2 hours late');
  });

  test('SMS permission missing: nothing sent, campaign stays ready, you are told why', () async {
    final id = await campaign(2);
    sms.caps = androidNoPermission;
    host.queue.add(BackgroundJobRequest.send(id));
    await job().run();
    expect(sms.sentTo, isEmpty);
    expect((await campaigns.get(id))!.status, CampaignStatus.ready);
    expect(host.results.single, 'Reminder was not sent — SMS permission is required to send through your SIM.');
  });

  test('a job queued while finishing is still processed', () async {
    final a = await campaign(1);
    final b = await composer.resend(a, ResendMode.sameRecipients, platform: 'android');
    host.queue.add(BackgroundJobRequest.send(a));
    host.lateJobs = [BackgroundJobRequest.send(b)];
    await job().run();
    expect(sms.sentTo, hasLength(2));
    expect(host.finishes, 2);
    expect((await campaigns.get(b))!.status, CampaignStatus.completed);
  });

  test('no callbacks: waits up to 2 minutes, then reports honestly and stops', () async {
    final id = await campaign(2);
    sms.callbacks = false;
    host.queue.add(BackgroundJobRequest.send(id));
    final start = now;
    await job().run();
    expect(now.difference(start), greaterThanOrEqualTo(deliveryWait));
    expect(host.results.single, 'Reminder finished — 2 sending');
    expect((await campaigns.get(id))!.status, CampaignStatus.running); // recovery marks these unknown later
  });

  test('pause requested from the app screen stops the background sender', () async {
    final id = await campaign(3);
    sms.callbacks = false;
    var sends = 0;
    final o = SendOrchestrator(sms: sms, attempts: AttemptRepository(db), campaigns: campaigns, sleep: (_) async {
      if (++sends == 1) await campaigns.requestPause(id); // user taps Pause after the first message
    });
    await o.runAndroid(id);
    expect(sms.sentTo, hasLength(1));
    expect((await campaigns.get(id))!.status, CampaignStatus.paused);
    expect((await campaigns.statusCounts(id))[RecipientStatus.pending], 2);
  });

  test('cancel from the app screen: remaining recipients are never sent', () async {
    final id = await campaign(3);
    var sends = 0;
    final o = SendOrchestrator(sms: sms, attempts: AttemptRepository(db), campaigns: campaigns, sleep: (_) async {
      if (++sends == 1) {
        await AttemptRepository(db).cancelPending(id);
        await campaigns.setStatus(id, CampaignStatus.cancelled);
      }
    });
    await o.runAndroid(id);
    expect(sms.sentTo, hasLength(1));
    expect((await campaigns.get(id))!.status, CampaignStatus.cancelled);
  });

  test('nextWake is the earliest enabled run', () async {
    final a = await campaign(1);
    final b = await composer.resend(a, ResendMode.sameRecipients, platform: 'android');
    expect(await schedules.nextWake(), isNull);
    await schedules.save(a, ScheduleSpec.weekly(weekdays: CampaignSchedule.bit(DateTime.friday), minuteOfDay: 1080), now: now);
    final sb = await schedules.save(b, ScheduleSpec.once(DateTime(2026, 10, 26, 9)), now: now);
    expect(await schedules.nextWake(), DateTime(2026, 10, 26, 9));
    await schedules.setEnabled(sb, false, now: now);
    expect(await schedules.nextWake(), DateTime(2026, 10, 30, 18));
  });

  test('replies are shared before anything is sent, and a failure stops nothing', () async {
    final id = await campaign(2);
    var sentBefore = -1;
    host.queue.add(BackgroundJobRequest.send(id));
    await job(shareReplies: () async {
      if (sentBefore < 0) sentBefore = sms.sentTo.length;
      throw StateError('no messages');
    }).run();
    expect(sentBefore, 0);
    expect(sms.sentTo, hasLength(2));
  });

  test('a reply check, claim or report that hangs is given up on: the texts still go', () async {
    final id = await campaign(2);
    host.queue.addAll([BackgroundJobRequest.send(id), const BackgroundJobRequest.check()]);
    var checks = 0;
    await job(
      shareReplies: () { checks++; return Completer<void>().future; },
      claimRelay: () => Completer<List<int>>().future,
      reportRelay: () => Completer<void>().future,
    ).run().timeout(const Duration(seconds: 10));
    expect(sms.sentTo, hasLength(2));
    expect(host.finishes, 1);
    expect(checks, 1, reason: 'the one that hangs is not started again or waited for twice');
    expect(faults, containsAll(['replies: StepTimedOut', 'claim: StepTimedOut', 'report: StepTimedOut']));
  });

  test('a sign-in that Contacts++ ended is notified', () async {
    host.queue.add(const BackgroundJobRequest.check());
    await job(signInEnded: () async => true).run();
    expect(host.results.single, startsWith('Signed out of Contacts++ — '));
  });
}
