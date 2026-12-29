import 'dart:async';
import '../../data/repositories/attempt_repository.dart';
import '../../data/repositories/campaign_repository.dart';
import '../../data/repositories/settings_repository.dart';
import '../../domain/models/campaign.dart';
import '../../domain/models/channels.dart';
import '../../domain/models/email_settings.dart';
import '../../domain/models/pro.dart';
import '../../domain/models/send_settings.dart';
import '../../domain/services/email_body.dart';
import '../../platform/contacts_plus/contacts_chat_service.dart';
import '../../platform/contacts_plus/contacts_number_service.dart';
import '../../platform/email/email_sender.dart';
import '../../domain/services/send_limits.dart';
import '../../domain/models/statuses.dart';
import '../../platform/sms/sms_capability_service.dart';
import 'sim_health.dart';

/// One message handed to the Messages app, waiting for "Did you send it?".
class ManualSend {
  const ManualSend(
      {required this.attemptId,
      required this.name,
      required this.phone,
      required this.body,
      required this.position,
      required this.total});
  final int attemptId;
  final String name, phone, body;

  /// 1-based position in the campaign, for "12 of 40".
  final int position, total;
}

enum TextMatch { all, some, none }

/// A batch of recipients who get the same text, handed to the Messages app in one go.
class ManualBatch {
  const ManualBatch(
      {required this.attemptIds,
      required this.names,
      required this.phones,
      required this.body,
      required this.from,
      required this.total});
  final List<int> attemptIds;
  final List<String> names, phones;
  final String body;

  /// 1-based position of the batch's first recipient among the campaign's texts, for "21–40 of 95".
  final int from, total;
  int get to => from + phones.length - 1;
}

/// Contacts++ chats for campaign texts (see [SendOrchestrator.sendChatsFirst]).
abstract interface class ChatSender {
  Future<Map<String, ChatTarget?>> reachability(Iterable<String> numbers);
  Future<({ChatOutcome outcome, String? conversationId, String? error})> send(ChatTarget target, String body,
      {required String clientId});
}

class ContactsChatSender implements ChatSender {
  ContactsChatSender(this.service);
  final ContactsChatService service;
  @override
  Future<Map<String, ChatTarget?>> reachability(Iterable<String> numbers) => service.reachability(numbers);
  @override
  Future<({ChatOutcome outcome, String? conversationId, String? error})> send(ChatTarget target, String body,
          {required String clientId}) =>
      service.send(target, body, clientId: clientId);
}

/// Texts from the member's Contacts++ number (see [SendOrchestrator.numbers]).
abstract interface class NumberSender {
  Future<({NumberSendOutcome outcome, String? error, String? errorCode})> send(String numberId, String to, String body);
}

class ContactsNumberSender implements NumberSender {
  ContactsNumberSender(this.service);
  final ContactsNumberService service;
  @override
  Future<({NumberSendOutcome outcome, String? error, String? errorCode})> send(
          String numberId, String to, String body) =>
      service.send(numberId, to, body);
}

class SendBlockedException implements Exception {
  SendBlockedException(this.blocker, [this.message]);
  final DirectSendBlocker blocker;
  final String? message;
  @override
  String toString() => message ?? 'Sending is blocked: ${blocker.name}';
}

/// Coordinates the persistent queue with the platform SMS service and the email sender.
/// - Android: throttled automatic loop (`runAndroid`) for texts and emails; SMS results arrive via events.
/// - Emails only (`runEmails`): wherever texts need the user (iOS, Messages-app fallback).
/// - iOS: one composer per call (`sendNextViaComposer`); the user taps Send each time.
/// It never reports a result the platform or email service didn't report.
class SendOrchestrator {
  SendOrchestrator({
    required this.sms,
    required this.attempts,
    required this.campaigns,
    this.settings,
    this.emailSender,
    this.chats,
    this.chatFirstEnabled,
    this.numbers,
    this.onSimChange,
    DateTime Function()? clock,
    this.interval = const Duration(milliseconds: 1500),
    this.numberInterval = const Duration(milliseconds: 2100),
    this.emailInterval = const Duration(milliseconds: 500),
    Future<void> Function(Duration)? sleep,
  })  : _sleep = sleep ?? ((d) => Future<void>.delayed(d)),
        _clock = clock ?? DateTime.now;

  final SmsCapabilityService sms;
  final AttemptRepository attempts;
  final CampaignRepository campaigns;

  /// Send delay and hourly/daily limits. Without it: [interval] and no limits.
  final SettingsRepository? settings;
  final Duration interval; // throttle between Android sends; avoids carrier burst limits
  /// Between texts from the Contacts++ number (the server takes 30 a minute).
  final Duration numberInterval;
  final Duration emailInterval;

  /// Builds the email sender from the current email settings (null when email is off).
  final Future<EmailSender?> Function()? emailSender;
  final Future<void> Function(Duration) _sleep;

  /// Contacts++ chats (signed in to Contacts++). Null: texts only.
  final ChatSender? chats;

  /// Settings › "Chat with Contacts++ members first". Null: on.
  final Future<bool> Function()? chatFirstEnabled;

  /// Texts from the member's Contacts++ number, when a campaign or Send
  /// settings chose it ("number:<id>"). Null: SIMs only.
  final NumberSender? numbers;

  /// Told when a SIM starts refusing texts, is paused, or works again.
  final Future<void> Function(SimChange change, SimState state)? onSimChange;
  final DateTime Function() _clock;
  late final SimHealth? _health = settings == null
      ? null
      : SimHealth(settings: settings!, attempts: attempts, clock: _clock, onChange: onSimChange);

  /// The priority campaigns with something to send now (set by the background
  /// service). Asked before each text and every few seconds between texts;
  /// what it names goes before the next text of the campaign being sent.
  Future<List<int>> Function()? priorityDue;

  StreamSubscription<SmsEvent>? _sub;
  Future<void> _chain = Future<void>.value();
  bool _active = false;
  bool _stop = false;

  /// Subscribe once at app start. Callbacks can arrive after a run loop has ended.
  void start() => _sub ??= sms.events.listen((e) => _chain = _chain.then((_) => _onEvent(e)));
  Future<void> dispose() async {
    await _sub?.cancel();
    _sub = null;
  }

  /// Completes when all received events have been persisted (used by tests).
  Future<void> flushEvents() => _chain;

  Future<void> _onEvent(SmsEvent e) async {
    final next = switch (e.type) {
      'sendSucceeded' => RecipientStatus.sent,
      'sendFailed' => RecipientStatus.failed,
      'deliveryReported' => RecipientStatus.delivered,
      // Sent, but the carrier reported it could not deliver it.
      'deliveryFailed' => RecipientStatus.failed,
      _ => null,
    };
    if (next == null) return;
    final cid = await attempts.applyResult(e.attemptId, next, errorCode: e.errorCode, errorMessage: e.errorMessage);
    if (cid == null) return;
    // Before finishing the campaign: texts a SIM just refused may have to wait.
    if (e.type == 'sendSucceeded' || e.type == 'sendFailed') await _health?.onResult(e.attemptId);
    await attempts.finalizeCampaign(cid);
  }

  void pause() => _stop = true;

  Future<void> cancel(int campaignId) async {
    _stop = true;
    await attempts.cancelPending(campaignId);
    await campaigns.setStatus(campaignId, CampaignStatus.cancelled);
  }

  /// Sends a ready/paused campaign's pending texts (Android) and emails. Returns
  /// the limit that paused it, if a send limit was reached (it then resumes by
  /// itself at [LimitHit.resumeAt]).
  Future<LimitHit?> runAndroid(int campaignId, {int? subscriptionId}) =>
      _runAutomatic(campaignId, subscriptionId: subscriptionId);

  /// Sends only the pending emails, where texts need the user (iOS, or Android
  /// without direct sending). Texts stay pending; the campaign then waits for you.
  Future<LimitHit?> runEmails(int campaignId) => _runAutomatic(campaignId, emailsOnly: true);

  /// Sends a priority campaign's waiting texts, also in the middle of another
  /// campaign ([pace]: that one's, so the SIMs keep their delays).
  Future<void> runPriority(int campaignId, {SendPace? pace}) async {
    try {
      // Given more texts while the last ones waited for their results.
      if ((await campaigns.get(campaignId))?.status == CampaignStatus.running) {
        await campaigns.setStatus(campaignId, CampaignStatus.ready);
      }
      await _runAutomatic(campaignId, pace: pace);
    } on SendBlockedException {
      // The campaign being sent says so; these are tried again with the next text.
    } on StateError {
      // Cancelled meanwhile.
    }
  }

  /// Waits [d] between texts, looking out for priority texts meanwhile.
  Future<void> _rest(Duration d) async {
    const slice = Duration(seconds: 2);
    while (priorityDue != null && d > slice && !_stop) {
      await _sleep(slice);
      d -= slice;
      await priorityDue!();
    }
    await _sleep(d);
  }

  /// With [pace], this runs inside another campaign's run: pausing or
  /// stopping that one doesn't stop these texts.
  Future<LimitHit?> _runAutomatic(int campaignId,
      {int? subscriptionId, bool emailsOnly = false, SendPace? pace}) async {
    final inside = pace != null;
    if (_active && !inside) throw StateError('A campaign is already being sent.');
    final campaign = await campaigns.get(campaignId);
    if (campaign == null) throw StateError('Campaign not found.');
    final startable = {CampaignStatus.ready, CampaignStatus.paused, if (emailsOnly) CampaignStatus.awaitingUserAction};
    if (!startable.contains(campaign.status)) {
      throw StateError('Campaign is ${campaign.status.name}; it must be confirmed (ready) or paused to send.');
    }
    // Like iMessage: Contacts++ members get a chat (no SIM, no tap); the rest get texts.
    await sendChatsFirst(campaignId);
    final pending = await campaigns.pendingByChannel(campaignId);
    final doSms = !emailsOnly && pending.sms > 0;
    final cfg = await settings?.load();
    // From the Contacts++ number: the server sends, on any phone, no SIM.
    final numberId = subscriptionId == null && campaign.subscriptionId == null
        ? numberIdOf(campaign.simChoice ?? cfg?.simChoice)
        : null;
    final viaNumber = doSms && numberId != null && numbers != null;
    if (doSms && !viaNumber) {
      final caps = await sms.getCapabilities();
      if (caps.platform != SmsPlatform.android) throw StateError('Texts can\'t be sent automatically on this phone.');
      if (!caps.canSendDirectly) throw SendBlockedException(caps.blocker, caps.messageForUser);
    }
    EmailSender? mailer;
    if (pending.email > 0) {
      mailer = await emailSender?.call();
      if (mailer == null) throw EmailNotReadyException('Set up email in Settings › Email first.');
      await mailer.prepare();
    }
    if (!doSms && pending.email == 0) return null;

    final emailCfg = await settings?.loadEmail() ?? const EmailSettings();
    final signature = await _signature(campaignId);
    final pro = await settings?.loadPro() ?? const ProStatus();
    final priority = await campaigns.isPriority(campaignId);
    if (!inside) {
      _active = true;
      _stop = false;
    }
    bool stopping() => _stop && !inside;
    var halted = false;
    LimitHit? hit;
    try {
      await attempts.markRunning(campaignId);
      var stoppedElsewhere = false;
      final turns = _SimTurns(this, campaign, subscriptionId ?? campaign.subscriptionId,
          priority: priority, pace: pace ?? SendPace(_clock()));
      while (!stopping()) {
        // Sign-in codes and urgent texts go before this campaign's next one.
        if (!priority && priorityDue != null) {
          for (final id in await priorityDue!()) {
            if (id != campaignId) await runPriority(id, pace: turns.pace);
          }
        }
        // Pause/cancel may come from another engine (the app screen while the
        // background service sends): the database status is the signal.
        final now = await campaigns.get(campaignId);
        if (now == null || now.status != CampaignStatus.running) {
          stoppedElsewhere = true;
          break;
        }
        final r = await attempts.nextPending(campaignId, channel: doSms ? null : MessageChannel.email);
        if (r == null) break;
        // The SIM limits protect the SIM: the server limits the number's texts.
        _SimTurn? turn;
        if (r.isEmail) {
          hit = await _emailLimitHit(emailCfg, pro);
        } else if (!viaNumber) {
          turn = await turns.next();
          hit = turn.hit;
        }
        if (hit != null && !r.isEmail && priority) {
          // A sign-in code or urgent text is no use later: whoever sent it tries another way now.
          await attempts.failPending(campaignId, 'cannot_send_now', 'No SIM could send it right away');
          hit = null;
          continue;
        }
        if (turn != null && turn.wait > Duration.zero) {
          turns.waited(turn.wait);
          await _rest(turn.wait);
          continue; // paused, cancelled or changed meanwhile: look again
        }
        if (hit != null) {
          await campaigns.pauseForLimit(campaignId, hit.kind, hit.resumeAt, email: hit.email);
          stoppedElsewhere = true; // status set: don't overwrite it below
          break;
        }
        final int attemptId;
        try {
          attemptId = await attempts.beginAttempt(r.id, r.isEmail ? 'email' : 'android');
        } on AttemptRefusedException {
          continue; // e.g. cancelled between nextPending and here: never send it
        }
        // Persist "submitted" BEFORE sending: a crash now yields `unknown`, not a duplicate.
        await attempts.applyResult(attemptId, RecipientStatus.submitted);
        if (r.isEmail) {
          halted = !await _sendEmail(mailer!, emailCfg, campaign, r, attemptId, signature);
          if (halted) break;
          if (!_stop) await _sleep(emailInterval);
          continue;
        }
        final body = withSignature(r.renderedMessage, signature);
        await attempts.setSentBody(attemptId, body);
        if (viaNumber) {
          halted = !await _sendFromNumber(numberId, r, attemptId, body);
          if (halted) break;
          if (!_stop) await _sleep(numberInterval);
          continue;
        }
        final sim = turn!.sim;
        // Named before it goes, so its result is counted for the right SIM.
        if (sim != null) await attempts.setSim(attemptId, simName(sim));
        if (turn.trying) await _health?.trying(sim?.slot, attemptId);
        final res = await sms.sendMessage(SmsSendRequest(
            campaignRecipientId: r.id, attemptId: attemptId, phoneE164: r.phone, body: body, subscriptionId: sim?.id));
        turns.sent(sim);
        if (res.storedMessageId != null) await attempts.linkStoredMessage(attemptId, res.storedMessageId!);
        if (res.sim != null) await attempts.setSim(attemptId, res.sim!);
        if (res.status == RecipientStatus.failed) {
          await attempts.applyResult(attemptId, RecipientStatus.failed,
              errorCode: res.errorCode, errorMessage: res.errorMessage);
          // Taking turns across SIMs: one that went away leaves the turn and the
          // rest carry on (being on in Send settings is the permission).
          // Otherwise never silently switch SIM or push on without permission.
          if (res.errorCode == 'subscription_unavailable' && turns.canDrop(sim)) {
            turns.drop(sim);
          } else if (res.errorCode == 'subscription_unavailable' || res.errorCode == 'permission_denied') {
            halted = true;
            break;
          }
        } else if (turn.trying) {
          await _awaitTry(sim?.slot, attemptId);
        }
        if (!stopping()) {
          final pause = await turns.pauseAfterSend();
          turns.waited(pause);
          await _rest(pause);
        }
      }
      if (stoppedElsewhere) {
        // Paused or cancelled by the user, or waiting on a limit: leave that status.
      } else if (stopping() || halted) {
        final cur = await campaigns.get(campaignId);
        if (cur?.status == CampaignStatus.running) await campaigns.setStatus(campaignId, CampaignStatus.paused);
      } else if (emailsOnly && (await campaigns.pendingByChannel(campaignId)).sms > 0) {
        await campaigns.setStatus(campaignId, CampaignStatus.awaitingUserAction); // the texts are up to you
      } else {
        await attempts.finalizeCampaign(campaignId); // stays running until in-flight callbacks arrive
      }
    } finally {
      if (!inside) _active = false;
    }
    return hit;
  }

  /// Sends one text from the Contacts++ number and records the outcome.
  /// Returns false when sending should stop: out of credit, today's limit,
  /// signed out, or no answer (it may have gone; never sent twice).
  Future<bool> _sendFromNumber(String numberId, CampaignRecipient r, int attemptId, String body) async {
    await attempts.setSim(attemptId, AttemptRepository.contactsNumberSim);
    final res = await numbers!.send(numberId, r.phone, body);
    switch (res.outcome) {
      case NumberSendOutcome.sent:
        await attempts.applyResult(attemptId, RecipientStatus.sent);
        return true;
      case NumberSendOutcome.refused:
        await attempts.applyResult(attemptId, RecipientStatus.failed,
            errorCode: res.errorCode, errorMessage: res.error);
        return !const {'no_credit', 'daily_limit', 'signed_out', 'not_allowed'}.contains(res.errorCode);
      case NumberSendOutcome.uncertain:
        await attempts.applyResult(attemptId, RecipientStatus.unknown,
            errorCode: res.errorCode, errorMessage: res.error);
        return false;
    }
  }

  /// Sends one email row and records the outcome. Returns false when sending
  /// should stop (the service refused the login or address: every email would fail).
  Future<bool> _sendEmail(
      EmailSender mailer, EmailSettings cfg, Campaign c, CampaignRecipient r, int attemptId, String? signature) async {
    final body = emailBodies(r.renderedMessage, cfg, signature: signature);
    await attempts.setSentBody(attemptId, body.text);
    final res = await mailer.send(OutgoingEmail(
      id: 'cr-${r.id}-a$attemptId',
      campaignId: c.id,
      toAddress: r.email ?? '',
      toName: r.name,
      subject: r.subject ?? c.name,
      text: body.text,
      html: body.html,
    ));
    if (res.providerId != null) await attempts.setOperationId(attemptId, res.providerId!);
    final next = switch (res.outcome) {
      EmailOutcome.sent => RecipientStatus.sent,
      EmailOutcome.failed => RecipientStatus.failed,
      EmailOutcome.unknown => RecipientStatus.unknown,
    };
    await attempts.applyResult(attemptId, next, errorCode: res.errorCode, errorMessage: res.errorMessage);
    return !const {'auth', 'not_found', 'gmail_auth'}.contains(res.errorCode);
  }

  /// The campaign signature right now (none without settings, e.g. in some
  /// tests, and none on Comeriver's own texts relayed from Contacts++).
  Future<String?> _signature(int campaignId) async =>
      await campaigns.signatureOff(campaignId) ? null : await settings?.signature();

  /// The email limit reached right now, if any. The free app allows [FreeLimits.emailsPerDay] a day.
  Future<LimitHit?> _emailLimitHit(EmailSettings cfg, ProStatus pro) async {
    var daily = cfg.dailyLimit;
    if (!pro.has(ProFeature.unlimitedEmail)) {
      daily = daily <= 0 ? FreeLimits.emailsPerDay : daily.clamp(0, FreeLimits.emailsPerDay);
    }
    if (cfg.hourlyLimit <= 0 && daily <= 0) return null;
    final now = DateTime.now();
    final h = checkLimits(
        sent: await attempts.emailSendTimesSince(now.subtract(const Duration(hours: 24))),
        now: now,
        settings: SendSettings(hourlyLimit: cfg.hourlyLimit, dailyLimit: daily));
    return h == null ? null : LimitHit(h.kind, h.resumeAt, email: true);
  }

  /// After trying a paused SIM with one text: its result decides whether the
  /// rest follow. No answer in a minute: they wait for the next try.
  Future<void> _awaitTry(int? slot, int attemptId) async {
    for (var i = 0; i < 30 && !_stop; i++) {
      await flushEvents();
      if ((await _health?.of(slot))?.trying != attemptId) return;
      await _sleep(const Duration(seconds: 2));
    }
  }

  /// Sends the campaign's pending texts to Contacts++ members who accept chats
  /// from you as Contacts++ chats, before any SIM or composer sending.
  /// - Refused by Contacts++ (nothing sent): the row goes back to `pending`
  ///   and gets a text as usual.
  /// - No answer: `unknown`, never followed by an automatic text.
  /// Returns how many went as chats. [onProgress] reports (done, total).
  Future<int> sendChatsFirst(int campaignId, {void Function(int done, int total)? onProgress}) async {
    final chats = this.chats;
    if (chats == null || !(await chatFirstEnabled?.call() ?? true)) return 0;
    final campaign = await campaigns.get(campaignId);
    if (campaign == null) return 0;
    final pending = (await campaigns.recipients(campaignId))
        .where((r) => !r.isEmail && r.status == RecipientStatus.pending && r.phone.isNotEmpty)
        .toList();
    if (pending.isEmpty) return 0;
    final reach = await chats.reachability(pending.map((r) => r.phone));
    final targets = [
      for (final r in pending)
        if (reach[r.phone] != null) r
    ];
    if (targets.isEmpty) return 0;
    final before = campaign.status;
    if (before != CampaignStatus.running) await attempts.markRunning(campaignId);
    final signature = await _signature(campaignId);
    var sent = 0;
    for (var i = 0; i < targets.length; i++) {
      final r = targets[i];
      final int attemptId;
      try {
        attemptId = await attempts.beginAttempt(r.id, 'contacts_chat');
      } on AttemptRefusedException {
        continue;
      }
      final clientId = ContactsChatService.newClientId();
      final body = withSignature(r.renderedMessage, signature);
      await attempts.setOperationId(attemptId, clientId);
      await attempts.setSentBody(attemptId, body);
      await attempts.applyResult(attemptId, RecipientStatus.submitted);
      final res = await chats.send(reach[r.phone]!, body, clientId: clientId);
      switch (res.outcome) {
        case ChatOutcome.sent:
          await attempts.applyResult(attemptId, RecipientStatus.sent);
          sent++;
        case ChatOutcome.refused:
          await attempts.applyResult(attemptId, RecipientStatus.failed,
              errorCode: 'chat_refused', errorMessage: res.error);
          await attempts.requeue(r.id); // a text goes instead
        case ChatOutcome.uncertain:
          await attempts.applyResult(attemptId, RecipientStatus.unknown,
              errorCode: 'chat_no_answer', errorMessage: res.error);
      }
      onProgress?.call(i + 1, targets.length);
    }
    // Everything settled: completed. Otherwise the campaign goes back to
    // where it was, for the texts and emails that follow.
    if (await attempts.finalizeCampaign(campaignId) == null && before != CampaignStatus.running) {
      final now = await campaigns.get(campaignId);
      if (now?.status == CampaignStatus.running) await campaigns.setStatus(campaignId, before);
    }
    return sent;
  }

  /// iOS: presents one composer. Returns the recipient's resulting status, or null if nothing is pending.
  /// A cancelled composer is recorded as `cancelled`, never `sent`. The campaign stays
  /// `awaitingUserAction` until every recipient is settled.
  Future<RecipientStatus?> sendNextViaComposer(int campaignId) async {
    if (_active) throw StateError('A composer is already open.');
    final campaign = await campaigns.get(campaignId);
    if (campaign == null) throw StateError('Campaign not found.');
    if (campaign.status == CampaignStatus.draft || campaign.status == CampaignStatus.cancelled) {
      throw StateError('Campaign is ${campaign.status.name}; confirm it first.');
    }
    final caps = await sms.getCapabilities();
    if (caps.platform != SmsPlatform.ios || !caps.usesComposerHandoff) {
      throw SendBlockedException(caps.blocker, caps.messageForUser ?? 'The message composer is unavailable.');
    }
    await sendChatsFirst(campaignId);
    _active = true;
    try {
      final r = await attempts.nextPending(campaignId, channel: MessageChannel.sms);
      if (r == null) {
        await attempts.finalizeCampaign(campaignId);
        return null;
      }
      await campaigns.setStatus(campaignId, CampaignStatus.awaitingUserAction);
      final attemptId = await attempts.beginAttempt(r.id, 'ios');
      await attempts.applyResult(attemptId, RecipientStatus.awaitingUserAction);
      final body = withSignature(r.renderedMessage, await _signature(campaignId));
      await attempts.setSentBody(attemptId, body);
      final res = await sms
          .sendMessage(SmsSendRequest(campaignRecipientId: r.id, attemptId: attemptId, phoneE164: r.phone, body: body));
      await attempts.applyResult(attemptId, res.status, errorCode: res.errorCode, errorMessage: res.errorMessage);
      await attempts.finalizeCampaign(campaignId);
      return res.status;
    } finally {
      _active = false;
    }
  }

  /// Messages-app fallback (Android without direct sending): prepares the next
  /// pending recipient and returns what to open, or null if none is left. The
  /// campaign waits on the user until [finishManualSend] records the answer.
  Future<ManualSend?> startManualSend(int campaignId) async {
    final campaign = await campaigns.get(campaignId);
    if (campaign == null) throw StateError('Campaign not found.');
    if (campaign.status == CampaignStatus.draft ||
        campaign.status == CampaignStatus.cancelled ||
        campaign.status == CampaignStatus.running) {
      throw StateError('Campaign is ${campaign.status.name}; it can\'t be sent from the Messages app now.');
    }
    await sendChatsFirst(campaignId);
    final r = await attempts.nextPending(campaignId, channel: MessageChannel.sms);
    if (r == null) {
      await attempts.finalizeCampaign(campaignId);
      return null;
    }
    await campaigns.setStatus(campaignId, CampaignStatus.awaitingUserAction);
    final attemptId = await attempts.beginAttempt(r.id, 'android_manual');
    await attempts.applyResult(attemptId, RecipientStatus.awaitingUserAction);
    final texts = (await campaigns.recipients(campaignId)).where((x) => !x.isEmail).toList();
    final left = texts.where((x) => x.status == RecipientStatus.pending).length;
    final body = withSignature(r.renderedMessage, await _signature(campaignId));
    await attempts.setSentBody(attemptId, body);
    return ManualSend(
        attemptId: attemptId,
        name: r.name,
        phone: r.phone,
        body: body,
        position: texts.length - left,
        total: texts.length);
  }

  /// How the waiting texts can go: all the same (20 people at once), some the
  /// same (those together), or each different (one at a time).
  Future<TextMatch> textMatch(int campaignId) async {
    final texts = [
      for (final r in await campaigns.recipients(campaignId))
        if (!r.isEmail && r.status == RecipientStatus.pending) r.renderedMessage
    ];
    final different = texts.toSet().length;
    return different <= 1
        ? TextMatch.all
        : different < texts.length
            ? TextMatch.some
            : TextMatch.none;
  }

  /// Messages-app fallback, all at once: prepares up to [size] pending recipients that get
  /// the same text, or null if none is left. Answer with [finishManualBatch].
  Future<ManualBatch?> startManualBatch(int campaignId, {int size = 20, String platform = 'android_manual'}) async {
    final campaign = await campaigns.get(campaignId);
    if (campaign == null) throw StateError('Campaign not found.');
    if (campaign.status == CampaignStatus.draft ||
        campaign.status == CampaignStatus.cancelled ||
        campaign.status == CampaignStatus.running) {
      throw StateError('Campaign is ${campaign.status.name}; it can\'t be sent from the Messages app now.');
    }
    await sendChatsFirst(campaignId);
    final texts = (await campaigns.recipients(campaignId)).where((r) => !r.isEmail).toList();
    final pending = texts.where((r) => r.status == RecipientStatus.pending).toList();
    if (pending.isEmpty) {
      await attempts.finalizeCampaign(campaignId);
      return null;
    }
    final text = pending.first.renderedMessage;
    final batch = pending.where((r) => r.renderedMessage == text).take(size).toList();
    await campaigns.setStatus(campaignId, CampaignStatus.awaitingUserAction);
    final body = withSignature(text, await _signature(campaignId));
    final ids = <int>[];
    for (final r in batch) {
      final id = await attempts.beginAttempt(r.id, platform);
      await attempts.applyResult(id, RecipientStatus.awaitingUserAction);
      await attempts.setSentBody(id, body);
      ids.add(id);
    }
    final from = texts.length - pending.length + 1;
    return ManualBatch(
        attemptIds: ids,
        names: [for (final r in batch) r.name],
        phones: [for (final r in batch) r.phone],
        body: body,
        from: from,
        total: texts.length);
  }

  /// The user's answer for a whole batch (see [finishManualSend]).
  Future<void> finishManualBatch(List<int> attemptIds, {required bool sent, String? errorCode}) async {
    int? cid;
    for (final id in attemptIds) {
      cid = await attempts.applyResult(id, sent ? RecipientStatus.sent : RecipientStatus.cancelled,
              errorCode: errorCode ?? (sent ? 'user_confirmed' : null)) ??
          cid;
    }
    if (cid != null) await attempts.finalizeCampaign(cid);
  }

  /// The user's answer: [sent] true -> `sent` (confirmed by the user, not the
  /// carrier); false -> `cancelled` (can be sent again later).
  Future<void> finishManualSend(int attemptId, {required bool sent, String? errorCode}) async {
    final cid = await attempts.applyResult(attemptId, sent ? RecipientStatus.sent : RecipientStatus.cancelled,
        errorCode: errorCode ?? (sent ? 'user_confirmed' : null));
    if (cid != null) await attempts.finalizeCampaign(cid);
  }
}

/// Whose turn it is: the SIM the next text goes from, or why it waits.
class _SimTurn {
  const _SimTurn({this.sim, this.trying = false, this.wait = Duration.zero, this.hit});
  final SimSubscription? sim;

  /// The SIM is paused, and this one text shows whether it works again.
  final bool trying;

  /// How long until this SIM's (or the phone's) delay is over.
  final Duration wait;
  final LimitHit? hit;
}

/// When each SIM, and the phone, may send its next text. Shared with priority
/// texts sent in the middle of a campaign, so they keep the same delays.
class SendPace {
  SendPace(this.now);

  /// Time as the delays see it: it moves on with each wait.
  DateTime now;
  final free = <int, DateTime>{};
  DateTime? phoneFree;
}

/// Shares a campaign's texts between the SIMs that may send them, each with
/// its own delay and limits, within the whole phone's. Read again before each
/// text: a SIM turned off or a limit changed counts from the next one.
class _SimTurns {
  _SimTurns(this._o, this._campaign, this._picked, {required this.priority, required this.pace});
  final SendOrchestrator _o;
  final Campaign _campaign;
  final int? _picked;

  /// Priority texts may use the part of the limits kept for them.
  final bool priority;
  final SendPace pace;
  final _gone = <int>{};
  List<SimSubscription?> _sims = const [];
  SendSettings? _cfg;

  SendSettings _mine(SendSettings s) => priority ? s : s.ordinary;

  static int _key(SimSubscription? s) => s?.slot ?? 0;

  Future<List<SimSubscription?>> _load() async {
    final cfg = _cfg = await _o.settings?.load();
    final subs = await _o.sms.getAvailableSubscriptions();
    if (cfg == null) {
      return _sims = [subs.where((s) => s.id == _picked).firstOrNull];
    }
    return _sims = [
      for (final s in simsFor(_campaign.simChoice, subs, cfg, picked: _picked))
        if (!_gone.contains(_key(s))) s
    ];
  }

  Future<_SimTurn> next() async {
    final sims = await _load();
    final cfg = _cfg;
    final real = _o._clock();
    if (sims.isEmpty) return _SimTurn(hit: LimitHit(LimitKind.noSim, real.add(const Duration(hours: 1))));
    if (cfg == null) return _SimTurn(sim: sims.first);
    final since = real.subtract(const Duration(hours: 24));
    if (checkLimits(sent: await _o.attempts.sendTimesSince(since), now: real, settings: _mine(cfg.phoneOnly)) case final h?) {
      return _SimTurn(hit: h);
    }
    final states = await _o._health!.load();
    LimitHit? soonest;
    _SimTurn? best;
    DateTime? bestAt;
    void waitFor(LimitHit h) {
      if (soonest == null || h.resumeAt.isBefore(soonest!.resumeAt)) soonest = h;
    }

    for (final (i, sim) in sims.indexed) {
      final state = states[_key(sim)] ?? const SimState();
      if (state.paused && state.retryAt!.isAfter(real)) {
        waitFor(LimitHit(LimitKind.simRefusing, state.retryAt!));
        continue;
      }
      final own = _mine(cfg.forSlot(sim?.slot));
      final hit =
          checkLimits(sent: await _o.attempts.sendTimesSince(since, slot: sim?.slot), now: real, settings: own);
      if (hit != null) {
        waitFor(hit);
        continue;
      }
      // Spread the first round, so the SIMs don't all send at the same moment.
      final free = pace.free.putIfAbsent(_key(sim), () => pace.now.add(own.delay * i ~/ sims.length));
      if (bestAt == null || free.isBefore(bestAt)) {
        bestAt = free;
        best = _SimTurn(sim: sim, trying: state.paused);
      }
    }
    if (best == null) return _SimTurn(hit: soonest);
    final at = pace.phoneFree != null && pace.phoneFree!.isAfter(bestAt!) ? pace.phoneFree! : bestAt!;
    final wait = at.difference(pace.now);
    return wait > Duration.zero ? _SimTurn(sim: best.sim, wait: wait) : best;
  }

  void waited(Duration d) => pace.now = pace.now.add(d);

  void sent(SimSubscription? sim) {
    final cfg = _cfg;
    if (cfg == null) return;
    pace.free[_key(sim)] = pace.now.add(cfg.forSlot(sim?.slot).delay);
    pace.phoneFree = pace.now.add(Duration(seconds: cfg.phoneDelaySeconds));
  }

  /// The pause after a text, until the next SIM's turn.
  Future<Duration> pauseAfterSend() async {
    if (_cfg == null) return _o.interval;
    final free = [
      for (final s in _sims)
        if (!_gone.contains(_key(s))) pace.free[_key(s)] ?? pace.now
    ]..sort();
    if (free.isEmpty) return Duration.zero;
    final at = pace.phoneFree!.isAfter(free.first) ? pace.phoneFree! : free.first;
    final d = at.difference(pace.now);
    return d.isNegative ? Duration.zero : d;
  }

  /// Whether another SIM can carry on without [sim].
  bool canDrop(SimSubscription? sim) => _sims.any((s) => _key(s) != _key(sim));
  void drop(SimSubscription? sim) => _gone.add(_key(sim));
}
