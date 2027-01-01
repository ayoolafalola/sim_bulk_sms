import 'dart:async';
import '../data/repositories/campaign_repository.dart';
import '../data/repositories/schedule_repository.dart';
import '../domain/models/channels.dart';
import '../domain/models/schedule.dart';
import '../domain/models/statuses.dart';
import '../features/campaigns/campaign_labels.dart';
import '../domain/services/send_limits.dart';
import '../features/scheduling/next_wake.dart';
import '../features/scheduling/schedule_runner.dart';
import '../features/sms_sending/send_orchestrator.dart';
import '../platform/email/email_sender.dart';
import '../platform/sms/sms_capability_service.dart';
import '../features/birthdays/birthday_runner.dart';
import 'background_host.dart';
import 'background_runner.dart';

/// How long the service waits after the last message for sent/delivery
/// callbacks before stopping. Later delivery reports are not recorded.
const deliveryWait = Duration(minutes: 2);

/// What the Android foreground service does with its queue: send requested
/// campaigns and due scheduled runs one at a time (never two at once), report
/// progress and results as notifications, set the next wake-up, then finish.
class BackgroundJob {
  BackgroundJob({
    required this.host, required this.sms, required this.orchestrator, required this.runner,
    required this.campaigns, required this.schedules, this.birthdays, this.reportRelay, this.claimRelay, this.claimPriority,
    this.signInEnded, this.shareReplies, this.repliesEvery = const Duration(minutes: 1),
    DateTime Function()? clock, Future<void> Function(Duration)? sleep,
    this.pollEvery = const Duration(seconds: 2), this.waitForCallbacks = deliveryWait,
    this.progressEvery = const Duration(seconds: 3),
    this.onFault, this.repliesLimit = const Duration(seconds: 30), this.stepLimit = const Duration(minutes: 2),
  })  : _clock = clock ?? DateTime.now,
        _sleep = sleep ?? ((d) => Future<void>.delayed(d));

  final BackgroundHost host;
  final SmsCapabilityService sms;
  final SendOrchestrator orchestrator;
  final ScheduleRunner runner;
  final CampaignRepository campaigns;
  final ScheduleRepository schedules;
  /// Birthday wishes (Comeriver Pro); null where not wired up (some tests).
  final BirthdayRunner? birthdays;
  /// Tells Contacts++ what happened to texts it relayed here, so results reach
  /// it with the app closed; null where not wired up (some tests).
  final Future<void> Function()? reportRelay;
  /// Claims texts waiting for this phone (sent from the browser or the API)
  /// and returns their campaigns, plus any claimed earlier that never started.
  /// Checked on every wake-up, so a missed or late push only delays them.
  /// Null where not wired up (some tests).
  final Future<List<int>> Function()? claimRelay;
  /// Claims only the texts that can't wait behind others (sign-in codes and
  /// urgent texts), in the middle of a send: when a push came in, and every
  /// [priorityEvery] in case one was missed.
  /// Null where not wired up (some tests).
  final Future<void> Function()? claimPriority;
  static const priorityEvery = Duration(minutes: 1);
  /// Shares replies to organisations' (and Contacts++'s own) texts, so a STOP
  /// arrives with the app closed. An incoming text wakes the service for it;
  /// during a long send it is repeated every [repliesEvery].
  /// Null where not wired up (some tests).
  final Future<void> Function()? shareReplies;
  /// True once when Contacts++ ended this phone's sign-in: texts from the web
  /// and organisations wait until someone signs in, so they are told.
  /// Null where not wired up (some tests).
  final Future<bool> Function()? signInEnded;
  final Duration pollEvery, waitForCallbacks, progressEvery, repliesEvery;
  /// Told of faults that don't stop the work, so they get fixed.
  final FaultReporter? onFault;
  /// Sending waits this long for the reply check, and for any other step
  /// before it ([stepLimit]): one that hangs must not hold up every text.
  final Duration repliesLimit, stepLimit;
  Future<void>? _sharing;
  bool _sharingLate = false, _toldStopped = false;
  Future<void>? _claiming;
  Future<void> _reports = Future<void>.value();
  int? _checksSeen;
  DateTime? _priorityClaimedAt;
  /// Priority campaigns sent whose results Contacts++ hasn't all been told of.
  final _unreported = <int>{};
  final DateTime Function() _clock;
  final Future<void> Function(Duration) _sleep;

  Future<void> run() async {
    // Pause on the notification: the same request as the app's Pause button.
    // The sender checks it before each message, so it stops after the current one.
    host.onPause = campaigns.requestPause;
    if (claimPriority != null) orchestrator.priorityDue = _priorityDue;
    final replies = shareReplies == null ? null : Timer.periodic(repliesEvery, (_) => _shareReplies());
    try {
      await _work();
    } finally {
      replies?.cancel();
      // Not cut off in the middle of storing what it read.
      if (!_sharingLate) await _shared(const Duration(seconds: 5));
    }
  }

  void _fault(String step, Object e, StackTrace st) => unawaited(onFault?.call(step, e, st).catchError((_) {}));

  Future<void> _work() async {
    while (true) {
      final job = await host.takeJob();
      if (job != null) {
        // Before sending: a STOP counts before more texts are claimed.
        await _shareReplies();
        try {
          if (job.campaignId != null) await _send(job.campaignId!, subscriptionId: job.subscriptionId);
          await _runDueSchedules();
        } catch (e, st) {
          _fault('send', e, st);
          // Once a run, in plain words: the fault itself is reported.
          if (!_toldStopped) {
            _toldStopped = true;
            await host.notifyResult('Some texts are still waiting', 'Open Messages++ to see them and send the rest.');
          }
        }
        continue;
      }
      await _reportRelay();
      await _tellSignInEnded();
      await host.scheduleWake(await nextWakeUp(schedules, campaigns, birthdays: birthdays, now: _clock()));
      if (await host.finish()) return;
    }
  }

  Future<void> _tellSignInEnded() async {
    try {
      if (await signInEnded?.call().within(stepLimit, 'sign-in check') ?? false) {
        await host.notifyResult('Signed out of Contacts++',
            'Texts from the web, the API and your organisations wait. Open Messages++ and sign in again.');
      }
    } catch (_) {/* not readable now: the Campaigns tab says it too */}
  }

  Future<void> _runDueSchedules() async {
    // Campaigns cut off mid-send (the app was killed or the phone restarted):
    // carry on with the recipients that were never tried.
    for (final id in await campaigns.interrupted()) {
      await campaigns.clearInterrupted(id);
      await _send(id);
    }
    // Campaigns paused at a send limit whose resume time has come.
    for (final id in await campaigns.dueResumes(_clock())) {
      await _send(id);
    }
    await _runRelay();
    await _runBirthdays();
    // One run at a time; keep going while runs are due (bounded for safety).
    for (var i = 0; i < 20; i++) {
      final canAuto = await _canAuto();
      final results = await runner.runDue(_clock(), platform: 'android', canAutoSend: canAuto);
      var sent = false;
      for (final r in results) {
        final name = r.campaignName ?? 'Scheduled campaign';
        if (r.outcome == ScheduleOutcome.started && r.campaignId != null) {
          await _send(r.campaignId!);
          sent = true;
        } else {
          if (r.outcome == ScheduleOutcome.needsAttention && r.campaignId != null) {
            // Texts wait for you, but its emails can go now.
            try {
              await orchestrator.runEmails(r.campaignId!);
            } catch (_) {/* email not set up or not needed: the reminder below still says what to do */}
          }
          await host.notifyResult(name, scheduleOutcomeLabel(r.outcome));
        }
      }
      if (!sent) return;
    }
  }

  /// Today's birthday wishes, if it's time: sent like any campaign; without automatic texting the
  /// emails go now and the texts wait for you.
  Future<void> _runBirthdays() async {
    final b = await birthdays?.runDue(_clock(), platform: 'android');
    if (b == null || b.campaignId == null) return;
    final canAuto = await _canAuto();
    if (canAuto || b.texts == 0) {
      await _send(b.campaignId!);
      return;
    }
    try {
      await orchestrator.runEmails(b.campaignId!);
    } catch (_) {/* email not set up: the texts still wait for you */}
    await host.notifyResult('Birthday wishes',
        '${b.people} ${b.people == 1 ? 'birthday' : 'birthdays'} today. Open Messages++ to send the texts.');
  }

  Future<bool> _canAuto() async {
    try {
      return (await sms.getCapabilities().within(stepLimit, 'capabilities')).canSendDirectly;
    } catch (e, st) {
      _fault('capabilities', e, st);
      return false;
    }
  }

  /// Texts from the browser or the API. Only claimed when this phone can send
  /// them by itself; otherwise they wait on the server (or in the app).
  Future<void> _runRelay() async {
    final claim = claimRelay;
    if (claim == null || !await _canAuto()) return;
    List<int> ids;
    try {
      ids = await claim().within(stepLimit, 'claim');
    } catch (e, st) {
      _fault('claim', e, st);
      return; // offline or signed out: tried again on the next wake-up
    }
    for (final id in ids) {
      await _send(id);
    }
  }

  /// The priority campaigns to send now. Never waits for the network: new
  /// texts are claimed, and results told, while the campaign goes on.
  Future<List<int>> _priorityDue() async {
    if (_claiming == null) {
      final asked = await host.checksAsked();
      final now = _clock(), last = _priorityClaimedAt;
      if (asked != _checksSeen || last == null || now.difference(last) >= priorityEvery) {
        _checksSeen = asked;
        _priorityClaimedAt = now;
        _claiming = _claimPriority();
      }
    }
    if (_unreported.isNotEmpty) {
      for (final id in _unreported.toList()) {
        final n = await campaigns.statusCounts(id);
        if ((n[RecipientStatus.pending] ?? 0) + (n[RecipientStatus.submitted] ?? 0) == 0) _unreported.remove(id);
      }
      // Soon, so Contacts++ doesn't also send the code another way.
      unawaited(_reportRelay());
    }
    final due = await campaigns.priorityDue();
    _unreported.addAll(due);
    return due;
  }

  Future<void> _claimPriority() async {
    await Future<void>.value(); // so [_claiming] is set before this can end
    try {
      await claimPriority!().within(stepLimit, 'claim priority');
    } catch (e, st) {
      _fault('claim priority', e, st);
      // Offline or signed out: tried again in a minute.
    } finally {
      _claiming = null;
    }
  }

  /// Sends what is due while no campaign is being sent.
  Future<void> _sendPriority() async {
    if (claimPriority == null || !await _canAuto()) return;
    for (final id in await _priorityDue()) {
      await orchestrator.runPriority(id);
    }
  }

  Future<void> _send(int campaignId, {int? subscriptionId}) async {
    await _sendCampaign(campaignId, subscriptionId: subscriptionId);
    if (claimPriority == null) return;
    // Claimed near the end of it: these don't wait for the next wake-up.
    await _claiming;
    final late = await _canAuto() ? await campaigns.priorityDue() : const <int>[];
    for (final id in late) {
      _unreported.add(id);
      await orchestrator.runPriority(id);
    }
  }

  Future<void> _sendCampaign(int campaignId, {int? subscriptionId}) async {
    final c = await campaigns.get(campaignId);
    if (c == null) return;
    // Its texts went in the middle of another campaign: only results are awaited.
    if (c.status == CampaignStatus.running && await campaigns.isPriority(campaignId) &&
        (await campaigns.pendingByChannel(campaignId)).sms == 0) {
      return;
    }
    // Already sent (asked for twice, e.g. by a push and a wake-up): nothing to do.
    if (_finished.contains(c.status)) return;
    final title = 'Sending ${c.name}';
    await host.progress(title: title, text: 'Starting…', total: c.recipientCount);
    final ticker = Timer.periodic(progressEvery, (_) async {
      final n = await campaigns.statusCounts(campaignId);
      final done = c.recipientCount - (n[RecipientStatus.pending] ?? 0);
      // Pause only while it is really sending (it does nothing before or after).
      final running = (await campaigns.get(campaignId))?.status == CampaignStatus.running;
      await host.progress(title: title, text: '$done of ${c.recipientCount}', done: done, total: c.recipientCount,
          campaignId: running ? campaignId : null);
    });
    LimitHit? hit;
    try {
      hit = await orchestrator.runAndroid(campaignId, subscriptionId: subscriptionId);
    } on SendBlockedException catch (e) {
      await host.notifyResult('${c.name} was not sent', e.toString());
      return;
    } on StateError catch (e) {
      await host.notifyResult('${c.name} was not sent', e.message);
      return;
    } on EmailNotReadyException catch (e) {
      await host.notifyResult('${c.name} was not sent', e.message);
      return;
    } finally {
      ticker.cancel();
    }
    // "Sent" goes back now; delivery reports follow after the wait.
    await _reportRelay();
    await host.progress(title: title, text: 'Waiting for delivery reports…', done: c.recipientCount, total: c.recipientCount);
    await _awaitCallbacks(campaignId);
    await _reportRelay();
    // Texts from Contacts++ added to this campaign while it was finishing:
    // send them too (the claim leaves a sending campaign to this loop).
    if (hit == null && (await campaigns.get(campaignId))?.status == CampaignStatus.running &&
        (await campaigns.pendingByChannel(campaignId)).sms > 0) {
      await campaigns.setStatus(campaignId, CampaignStatus.ready);
      return _sendCampaign(campaignId, subscriptionId: subscriptionId);
    }
    // The SIM's own notice said it already, or this campaign was already waiting
    // for a SIM: not again for each text that joins it.
    if (hit?.kind == LimitKind.simRefusing || (hit?.kind == LimitKind.noSim && c.pausedReason == 'no_sim')) return;
    final limit = hit == null
        ? ''
        : '${waitText(hit.kind, hit.resumeAt, email: hit.email, now: _clock())} ';
    final after = await campaigns.get(campaignId);
    final pausedByYou = after?.status == CampaignStatus.paused && after?.pausedReason == 'user';
    await host.notifyResult(
        await _resultTitle(campaignId, c.name), '$limit${_summary(await campaigns.statusCounts(campaignId))}',
        resumeCampaignId: pausedByYou ? campaignId : null);
  }

  /// Never stops sending: what couldn't be shared goes on the next try.
  /// Nor holds it up: past [repliesLimit] the texts go, and it isn't waited
  /// for again until it ends.
  Future<void> _shareReplies() async {
    final share = shareReplies;
    if (share == null || _sharingLate) return;
    _sharing ??= share().catchError((Object e, StackTrace st) => _fault('replies', e, st)).whenComplete(() {
      _sharing = null;
      _sharingLate = false;
    });
    await _shared(repliesLimit);
  }

  Future<void> _shared(Duration limit) async {
    try {
      await _sharing?.within(limit, 'replies');
    } on StepTimedOut catch (e, st) {
      _sharingLate = true;
      _fault('replies', e, st);
    }
  }

  /// Never stops sending: an unreported result goes back on the next try
  /// (next send, push, or opening the app).
  /// One at a time, so no result is told twice.
  Future<void> _reportRelay() => _reports = _reports.then((_) async {
        try {
          await reportRelay?.call().within(stepLimit, 'report');
        } catch (e, st) {
          _fault('report', e, st);
        }
      });

  /// Until every message has a sent/failed result and (if the carrier sends
  /// them) delivery reports, or [waitForCallbacks] has passed.
  Future<void> _awaitCallbacks(int campaignId) async {
    final deadline = _clock().add(waitForCallbacks);
    while (true) {
      await _sendPriority();
      // Texts only: emails get no delivery reports.
      final n = await campaigns.statusCounts(campaignId, channel: MessageChannel.sms);
      final waiting = (n[RecipientStatus.submitted] ?? 0) + (n[RecipientStatus.sent] ?? 0);
      if (waiting == 0 || !_clock().isBefore(deadline)) return;
      await _sleep(pollEvery);
    }
  }

  Future<String> _resultTitle(int campaignId, String name) async {
    final s = (await campaigns.get(campaignId))?.status;
    return switch (s) {
      CampaignStatus.paused => '$name paused',
      CampaignStatus.cancelled => '$name cancelled',
      _ => '$name finished',
    };
  }

  static const _finished = {
    CampaignStatus.completed, CampaignStatus.partiallyCompleted, CampaignStatus.failed, CampaignStatus.cancelled,
  };

  static String _summary(Map<RecipientStatus, int> n) {
    final parts = <String>[
      for (final s in const [
        RecipientStatus.delivered, RecipientStatus.sent, RecipientStatus.submitted, RecipientStatus.failed,
        RecipientStatus.unknown, RecipientStatus.cancelled, RecipientStatus.pending,
      ])
        if ((n[s] ?? 0) > 0) '${n[s]} ${recipientStatusLabel(s).toLowerCase()}',
    ];
    return parts.isEmpty ? 'Nothing to send.' : parts.join(', ');
  }
}
