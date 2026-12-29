import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../app/capability_providers.dart';
import '../../app/providers.dart';
import '../../app/sending_providers.dart';
import '../../data/repositories/attempt_repository.dart';
import '../../domain/models/campaign.dart';
import '../../domain/models/pro.dart';
import '../../core/templates/template_renderer.dart';
import '../../platform/contacts_plus/contacts_number_service.dart';
import '../../platform/contacts_plus/contacts_plus_api.dart';
import '../../platform/email/email_sender.dart';
import '../numbers/number_ui.dart';
import '../../domain/models/statuses.dart';
import '../../domain/services/campaign_planner.dart';
import '../../platform/sms/ios_sms_service.dart';
import '../../platform/sms/sms_capability_service.dart';
import '../../domain/services/schedule_calculator.dart';
import '../../data/repositories/schedule_repository.dart';
import '../../domain/services/send_limits.dart';
import 'campaign_composer.dart';
import '../../app/app_info.dart';
import '../../app/theme.dart';
import '../common/ui.dart';
import 'campaign_labels.dart';
import 'message_counter.dart';
import '../common/page_layout.dart';
import '../pro/pro_screen.dart';
import '../relay/relay_controller.dart';
import '../sms_sending/send_orchestrator.dart';
import '../sms_sending/sim_health.dart';

/// Review, send and follow one campaign. Every figure comes from persisted
/// recipient rows; nothing is shown as sent unless the platform reported it.
class CampaignDetailScreen extends ConsumerStatefulWidget {
  const CampaignDetailScreen({super.key, required this.campaignId});
  final int campaignId;

  @override
  ConsumerState<CampaignDetailScreen> createState() => _CampaignDetailScreenState();
}

class _CampaignDetailScreenState extends ConsumerState<CampaignDetailScreen> {
  static const _live = {CampaignStatus.running, CampaignStatus.awaitingUserAction};
  Timer? _poll;
  DateTime? _watchUntil;
  bool _wasLive = false;
  bool _busy = false;

  int get _id => widget.campaignId;

  @override
  void initState() {
    super.initState();
    // Android results arrive asynchronously via callbacks: refresh while sending.
    // Only this campaign's data is re-read, and the screen keeps showing the current
    // numbers while it does (no reload of the whole app, no spinner flashing).
    _poll = Timer.periodic(const Duration(seconds: 2), (_) {
      final s = ref.read(campaignProvider(_id)).valueOrNull?.status;
      final starting = _watchUntil != null && DateTime.now().isBefore(_watchUntil!);
      final live = (s != null && _live.contains(s)) || starting;
      if (live) {
        ref.invalidate(campaignProvider(_id));
        ref.invalidate(campaignRecipientsProvider(_id));
      } else if (_wasLive) {
        _refresh(); // just finished: update the dashboard and the rest once
      }
      _wasLive = live;
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  void _refresh() => ref.read(dataVersionProvider.notifier).state++;
  void _snack(String m) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
  }

  Future<bool> _confirm(String title, String body, String action) async =>
      await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(title),
          content: Text(body),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(action)),
          ],
        ),
      ) ==
      true;

  /// Sends the pending emails by themselves (texts stay for you). Returns false if it couldn't start.
  Future<bool> _sendEmailsHere(int count) async {
    setState(() => _busy = true);
    _snack('Sending $count ${count == 1 ? 'email' : 'emails'}…');
    try {
      final hit = await ref.read(sendOrchestratorProvider).runEmails(_id);
      if (hit != null) {
        _snack('${limitLabel(hit.kind, email: true)} reached. Emails resume at ${formatWhen(hit.resumeAt)}.');
      }
      return true;
    } on EmailNotReadyException catch (e) {
      _snack(e.message);
      return false;
    } catch (e) {
      _snack('$e');
      return false;
    } finally {
      if (mounted) setState(() => _busy = false);
      _refresh();
    }
  }

  Future<String?> _askNumberSend(NumberEstimate estimate, int emails) =>
      confirmNumberSend(context, estimate, emails: emails);

  /// Prices the texts, asks (cost, texts abroad, today's limit), then sends
  /// them from the member's Contacts++ number, with any emails.
  Future<void> _sendFromNumber(String numberId, List<CampaignRecipient> pending, int emails) async {
    final signature = await ref.read(campaignRepositoryProvider).signatureOff(_id)
        ? null
        : await ref.read(settingsRepositoryProvider).signature();
    if (!mounted) return;
    setState(() => _busy = true);
    NumberEstimate? estimate;
    String? problem;
    var notAllowed = false;
    try {
      estimate = await ref.read(contactsNumberServiceProvider).estimate(numberId, [
        for (final r in pending) (to: r.phone, body: withSignature(r.renderedMessage, signature)),
      ]);
    } on ContactsPlusException catch (e) {
      notAllowed = e.code == 'insufficient_scope';
      problem = e.statusCode == 404
          ? 'That Contacts++ number is no longer yours. Choose what texts go from in Settings › Send.'
          : e.message;
    }
    if (!mounted) return;
    setState(() => _busy = false);
    if (notAllowed) {
      // Sessions from before texting from the number had its own permission.
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: const Text('Allow Messages++ to text from your Contacts++ number, then send again.'),
        action: SnackBarAction(label: 'Allow', onPressed: () => allowNumberTexts(context, ref)),
      ));
      return;
    }
    if (problem != null) _snack(problem);
    if (estimate == null) return;
    switch (await _askNumberSend(estimate, emails)) {
      case 'credit':
        await openContactsNumbers(ref, ContactsNumberService.addCreditUrl);
        return;
      case 'send':
        break;
      default:
        return;
    }
    final bg = ref.read(backgroundSendServiceProvider);
    if (bg != null) {
      if (!await bg.startSend(_id)) {
        _snack('Could not start sending. Please try again.');
        return;
      }
      _snack('Sending from your Contacts++ number. You can leave the app; progress shows in a notification.');
    } else {
      _snack('Sending from your Contacts++ number. Keep Messages++ open until it finishes.');
      unawaited(ref.read(sendOrchestratorProvider).runAndroid(_id).then((_) => _refresh(), onError: (Object e) {
        _snack('$e');
        _refresh();
      }));
    }
    ref.read(numberTextingVersionProvider.notifier).state++;
    _watchUntil = DateTime.now().add(const Duration(seconds: 15));
    _refresh();
  }

  Future<void> _send(Campaign c, SmsCapabilities caps, List<CampaignRecipient> recipients) async {
    final allPending = recipients.where((r) => r.status == RecipientStatus.pending).toList();
    final pending = allPending.where((r) => !r.isEmail).toList();
    final emails = allPending.where((r) => r.isEmail).length;
    final orch = ref.read(sendOrchestratorProvider);
    final cfg = await ref.read(settingsRepositoryProvider).loadEmail();
    if (emails > 0) {
      if (!cfg.ready) {
        _snack('Set up email first: Settings › Email.');
        if (mounted) context.push('/settings/email');
        return;
      }
    }
    // From the Contacts++ number (chosen on the web or in Send settings): the
    // server sends, on any phone, after you agree to the cost.
    final numberId = c.subscriptionId == null
        ? numberIdOf(c.simChoice ?? (await ref.read(settingsRepositoryProvider).load()).simChoice)
        : null;
    if (numberId != null && pending.isNotEmpty) {
      await _sendFromNumber(numberId, pending, emails);
      return;
    }
    final directSms = caps.platform == SmsPlatform.android && caps.canSendDirectly;
    if (emails > 0 && (pending.isEmpty || !directSms)) {
      // Emails go by themselves; texts (if any) then follow the usual flow below.
      if (pending.isEmpty &&
          !await _confirm('Send $emails ${emails == 1 ? 'email' : 'emails'}?',
              'They go out through ${cfg.providerLabel} from ${cfg.senderAddress}.', 'Send')) {
        return;
      }
      final bg = ref.read(backgroundSendServiceProvider);
      if (pending.isEmpty && bg != null) {
        if (!await bg.startSend(_id)) {
          _snack('Could not start sending. Please try again.');
          return;
        }
        _snack('Sending. You can leave the app; progress shows in a notification.');
        _watchUntil = DateTime.now().add(const Duration(seconds: 15));
        _refresh();
        return;
      }
      if (!await _sendEmailsHere(emails) || pending.isEmpty) return;
    }
    if (caps.platform == SmsPlatform.ios && caps.usesComposerHandoff) {
      if (pending.length > 1) {
        final mode = await _chooseBatch(c, await orch.textMatch(_id), pending);
        if (mode == 'all') {
          await _composerBatchNext();
          return;
        }
        if (mode == null) return;
      } else if (c.status == CampaignStatus.ready &&
          !await _confirm(
              'Start sending?',
              'Messages will open one at a time. You tap Send in Messages for each of the ${pending.length} recipients.',
              'Start')) {
        return;
      }
      setState(() => _busy = true);
      try {
        final r = await orch.sendNextViaComposer(_id);
        _snack(switch (r) {
          null => 'Nothing left to send.',
          RecipientStatus.sent => 'Handed to Messages. Delivery isn\'t reported on this phone.',
          RecipientStatus.cancelled => 'Not sent: the message was cancelled.',
          _ => 'Not sent.',
        });
      } catch (e) {
        _snack('$e');
      } finally {
        if (mounted) setState(() => _busy = false);
        _refresh();
      }
      return;
    }
    if (caps.platform == SmsPlatform.android && caps.canSendDirectly) {
      final signature = await ref.read(campaignRepositoryProvider).signatureOff(_id)
          ? null
          : await ref.read(settingsRepositoryProvider).signature();
      final est = estimateCampaign([for (final r in pending) withSignature(r.renderedMessage, signature)]);
      int? subscriptionId;
      String? simLabel;
      final settings = await ref.read(settingsRepositoryProvider).load();
      final subs = await ref.read(smsServiceProvider).getAvailableSubscriptions();
      final on = subs.where((x) => settings.isOn(x.slot)).toList();
      // Chosen on the web, or in Send settings: one SIM, or every SIM that is on, in turn.
      var sims = simsFor(c.simChoice, subs, settings);
      if (sims.isEmpty) {
        _snack('No SIM that may send is in the phone. Turn one on in Settings › Send settings.');
        return;
      }
      final chosenOnWeb = c.simChoice == 'all' || on.any((x) => '${x.slot}' == c.simChoice);
      if (on.length > 1 && !settings.useAllSims && !chosenOnWeb) {
        if (!mounted) return;
        subscriptionId = await _pickSim(on);
        if (subscriptionId == null) return;
        sims = [on.firstWhere((x) => x.id == subscriptionId)];
      }
      if (subs.length > 1 && sims.length == 1 && sims.single != null) simLabel = simName(sims.single!);
      // A SIM paused for refusing texts is tried again now, since you asked.
      if (c.pausedReason == 'sim_refusing') {
        await SimHealth(settings: ref.read(settingsRepositoryProvider), attempts: ref.read(attemptRepositoryProvider))
            .tryNow();
      }
      final timing = await _timingText(pending.length, slots: [for (final x in sims) x?.slot]);
      if (!mounted) return;
      if (!await _confirm(
          c.status == CampaignStatus.paused ? 'Resume sending?' : 'Send now?',
          'Send ${pending.length} messages (about ${est.totalSegments} SMS segments) through ${sims.length > 1 ? 'your ${sims.length} SIMs in turn' : simLabel ?? 'your SIM'}'
              '${emails > 0 ? ' and $emails ${emails == 1 ? 'email' : 'emails'}' : ''}. '
              '$timing\n\nYour carrier charges apply. You can pause at any time.',
          'Send')) {
        return;
      }
      final bg = ref.read(backgroundSendServiceProvider);
      if (bg != null) {
        // The foreground service sends, so it keeps going if you leave the app.
        if (!await bg.startSend(_id, subscriptionId: subscriptionId)) {
          _snack('Could not start sending. Please try again.');
          return;
        }
        _snack('Sending. You can leave the app; progress shows in a notification.');
      } else {
        unawaited(orch.runAndroid(_id, subscriptionId: subscriptionId).then((_) => _refresh(), onError: (Object e) {
          _snack('$e');
          _refresh();
        }));
      }
      // Keep refreshing until the sender marks the campaign running.
      _watchUntil = DateTime.now().add(const Duration(seconds: 15));
      _refresh();
      return;
    }
    if (caps.platform == SmsPlatform.android && caps.usesComposerHandoff) {
      // Everyone gets the same text: offer to put up to 20 numbers in one message.
      if (pending.length > 1) {
        final mode = await _chooseBatch(c, await orch.textMatch(_id), pending);
        if (mode == 'all') await _manualBatchNext();
        if (mode == 'one') await _manualNext();
        return;
      }
      if (c.status == CampaignStatus.ready &&
          !await _confirm(
              'Send through your Messages app?',
              'Automatic sending is off, so each of the ${pending.length} messages opens in your Messages app with '
                  'everything filled in. Tap Send there, then come back and confirm.',
              'Start')) {
        return;
      }
      await _manualNext();
      return;
    }
    _snack(caps.messageForUser ?? 'Sending is not available on this device.');
  }

  /// How many numbers go in one Messages-app message when sending to all at once.
  static const batchSize = 20;

  static const _groupWarning =
      'At once: Messages may send it as a group message. Everyone can then see each other\'s numbers and '
      'replies, and it may cost more (MMS). That depends on your Messages settings.';

  /// "all" (up to [batchSize] at once), "one" (one at a time) or null (cancel).
  /// Where each person's text is different, says so, and offers to send
  /// everyone the same text instead.
  Future<String?> _chooseBatch(Campaign c, TextMatch match, List<CampaignRecipient> pending) async {
    // Going on one at a time was chosen when this campaign started.
    if (match != TextMatch.all && _oneAtATime) return 'one';
    final mode = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Send through Messages'),
        content: SingleChildScrollView(
          child: Text(switch (match) {
            TextMatch.all => 'Everyone gets the same text, so you can send it to up to $batchSize people at once, '
                'or one person at a time.\n\n$_groupWarning',
            TextMatch.some => 'Some people get the same text and others a different one. Those with the same text can '
                'go together, up to $batchSize at once.\n\n$_groupWarning',
            TextMatch.none => 'Each person\'s text is different (a name, for example), so they go one at a time: you tap '
                'Send for each of the ${pending.length}.\n\nTo send to up to $batchSize people at once, give everyone '
                'the same text, without names.\n\n$_groupWarning',
          }),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(ctx, 'one'), child: const Text('One at a time')),
          if (match == TextMatch.some)
            TextButton(onPressed: () => Navigator.pop(ctx, 'same'), child: const Text('Without names, $batchSize at once')),
          switch (match) {
            TextMatch.all =>
              FilledButton(onPressed: () => Navigator.pop(ctx, 'all'), child: const Text('$batchSize at once')),
            TextMatch.some =>
              FilledButton(onPressed: () => Navigator.pop(ctx, 'all'), child: const Text('Same texts together')),
            TextMatch.none => FilledButton(
                onPressed: () => Navigator.pop(ctx, 'same'), child: const Text('Without names, $batchSize at once')),
          },
        ],
      ),
    );
    if (mode == 'one') _oneAtATime = true;
    if (mode != 'same' || !mounted) return mode;
    final text = await _textForEveryone(c, pending);
    if (text == null) return null;
    await ref.read(campaignRepositoryProvider).setTextForWaiting(_id, text);
    return 'all';
  }

  bool _oneAtATime = false;

  /// The one text everyone gets, to check and change before it goes.
  Future<String?> _textForEveryone(Campaign c, List<CampaignRecipient> pending) async {
    // Shared placeholders ({invite_link}…) are filled in, as for the texts themselves.
    final shared = {...?await ref.read(composerProvider).sharedValues?.call()};
    final draft = TemplateRenderer.withoutPersonal(c.messageTemplate, keep: shared.keys.toSet())
        .replaceAllMapped(RegExp(r'\{([a-z_][a-z0-9_]*)\}'), (m) => shared[m.group(1)] ?? '');
    final signature = await ref.read(campaignRepositoryProvider).signatureOff(_id)
        ? null
        : await ref.read(settingsRepositoryProvider).signature();
    if (!mounted) return null;
    return showDialog<String>(
      context: context,
      builder: (ctx) => _SameTextDialog(draft: draft.trim(), people: pending.length, signature: signature),
    );
  }

  /// iPhone / iPad, all at once: one composer with up to [batchSize] recipients. The composer itself
  /// reports whether Send was tapped, so there's nothing to ask afterwards.
  Future<void> _composerBatchNext() async {
    final orch = ref.read(sendOrchestratorProvider);
    final composer = ref.read(smsServiceProvider);
    if (composer is! IosSmsService) return;
    setState(() => _busy = true);
    try {
      final b = await orch.startManualBatch(_id, size: batchSize, platform: 'ios');
      if (b == null) {
        _snack('Everyone has been handled.');
        return;
      }
      final res = await composer.composeMany(b.phones, b.body);
      await orch.finishManualBatch(b.attemptIds, sent: res == 'sent', errorCode: res == 'sent' ? 'composer_sent' : res);
      _snack(res == 'sent'
          ? 'Sent to people ${b.from}–${b.to} of ${b.total}.'
          : 'Not sent to people ${b.from}–${b.to}. You can try again.');
    } catch (e) {
      _snack('$e');
    } finally {
      if (mounted) setState(() => _busy = false);
      _refresh();
    }
  }

  /// Messages-app fallback, all at once: open the next batch, then ask whether it was sent.
  Future<void> _manualBatchNext() async {
    final orch = ref.read(sendOrchestratorProvider);
    final app = ref.read(messagesAppProvider);
    if (app == null) return;
    setState(() => _busy = true);
    try {
      final b = await orch.startManualBatch(_id, size: batchSize);
      if (b == null) {
        _snack('Everyone has been handled.');
        return;
      }
      if (!await app.openMany(b.phones, b.body)) {
        await orch.finishManualBatch(b.attemptIds, sent: false, errorCode: 'no_messages_app');
        _snack('No Messages app was found to send with.');
        return;
      }
      if (!mounted) return;
      final sent = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          title: Text('Did you send it to these ${b.phones.length} people?'),
          content: Text('People ${b.from}–${b.to} of ${b.total}: ${b.names.take(3).join(', ')}'
              '${b.names.length > 3 ? ' and ${b.names.length - 3} more' : ''}. '
              'The phone can\'t tell the app whether you tapped Send.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Not sent')),
            FilledButton.icon(
                onPressed: () => Navigator.pop(ctx, true), icon: const Icon(Icons.done_all), label: const Text('Sent')),
          ],
        ),
      );
      await orch.finishManualBatch(b.attemptIds, sent: sent == true);
    } catch (e) {
      _snack('$e');
    } finally {
      if (mounted) setState(() => _busy = false);
      _refresh();
    }
  }

  /// Messages-app fallback: open the next message, then ask whether it was sent.
  Future<void> _manualNext() async {
    final orch = ref.read(sendOrchestratorProvider);
    final app = ref.read(messagesAppProvider);
    if (app == null) return;
    setState(() => _busy = true);
    try {
      final m = await orch.startManualSend(_id);
      if (m == null) {
        _snack('Everyone has been handled.');
        return;
      }
      if (!await app.open(m.phone, m.body)) {
        await orch.finishManualSend(m.attemptId, sent: false, errorCode: 'no_messages_app');
        _snack('No Messages app was found to send with.');
        return;
      }
      if (!mounted) return;
      // Shown when you come back from the Messages app.
      final sent = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          title: Text('Did you send it to ${m.name}?'),
          content: Text('Message ${m.position} of ${m.total}. The phone can\'t tell the app whether you tapped Send.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Not sent')),
            FilledButton.icon(
                onPressed: () => Navigator.pop(ctx, true), icon: const Icon(Icons.done_all), label: const Text('Sent')),
          ],
        ),
      );
      await orch.finishManualSend(m.attemptId, sent: sent == true);
    } catch (e) {
      _snack('$e');
    } finally {
      if (mounted) setState(() => _busy = false);
      _refresh();
    }
  }

  /// Automatic sending: become the default messaging app (Play only allows SMS
  /// permissions for it), then make sure the SMS permissions are granted.
  Future<void> _enableAutomatic() async {
    // The screen can be closed while Android asks.
    final app = ProviderScope.containerOf(context, listen: false);
    final messages = app.read(messagesServiceProvider);
    if (messages == null) return;
    var ok = await messages.requestDefault();
    if (!ok) {
      await messages.openDefaultAppsSettings();
      _snack('Choose $appName under SMS app, then come back.');
      return;
    }
    ok = await app.read(smsServiceProvider).requestRequiredPermissions();
    app.invalidate(capabilitiesProvider);
    app.read(backgroundStatusVersionProvider.notifier).state++;
    app.read(messagesVersionProvider.notifier).state++;
    _snack(ok ? 'Automatic sending is on.' : 'SMS permission was not granted.');
  }

  /// "Takes about 23 min. With your hourly limit it finishes around 16:40."
  Future<String> _timingText(int messages, {List<int?> slots = const [null]}) async {
    final cfg = (await ref.read(settingsRepositoryProvider).load()).together(slots).ordinary;
    final now = DateTime.now();
    final sent = await ref
        .read(attemptRepositoryProvider)
        .sendTimesSince(now.subtract(const Duration(hours: 24)), slot: slots.length == 1 ? slots.single : null);
    final hit = checkLimits(sent: sent, now: now, settings: cfg);
    final finish = estimateFinish(messages: messages, settings: cfg, sent: sent, now: now);
    final plain = cfg.delay * (messages > 0 ? messages - 1 : 0);
    final parts = <String>[slots.length > 1
          ? 'Takes about ${formatDuration(plain)} with the SIMs taking turns.'
          : 'Takes about ${formatDuration(plain)} at ${cfg.delay.inSeconds} s between messages.'];
    if (hit != null) {
      parts.add('The ${limitLabel(hit.kind).toLowerCase()} is reached right now, so sending starts '
          'automatically at ${formatWhen(hit.resumeAt, now: now)}.');
    }
    if (finish.difference(now) > plain + const Duration(minutes: 1)) {
      parts.add('With your send limits it finishes around ${formatWhen(finish, now: now)}.');
    }
    return parts.join(' ');
  }

  Future<int?> _pickSim(List<SimSubscription> subs) => showDialog<int>(
        context: context,
        builder: (ctx) => SimpleDialog(title: const Text('Send from which SIM?'), children: [
          for (final s in subs)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(ctx, s.id),
              child: Text(simName(s)),
            ),
        ]),
      );

  Future<void> _cancel() async {
    if (!await _confirm('Cancel campaign?',
        'Messages not yet sent will be cancelled. Messages already sent cannot be recalled.', 'Cancel campaign')) {
      return;
    }
    await ref.read(sendOrchestratorProvider).cancel(_id);
    _refresh();
  }

  Future<void> _delete() async {
    final c = ref.read(campaignProvider(_id)).valueOrNull;
    if (c?.status == CampaignStatus.draft) {
      // A draft has no history to lose: delete with Undo instead of asking.
      final pending = ref.read(pendingCampaignDeletesProvider.notifier);
      final repo = ref.read(campaignRepositoryProvider);
      final version = ref.read(dataVersionProvider.notifier);
      final messenger = ScaffoldMessenger.of(context);
      pending.state = {...pending.state, _id};
      context.go('/');
      final closed = messenger.showSnackBar(SnackBar(
        content: Text('Deleted draft “${c!.name}”'),
        action: SnackBarAction(label: 'Undo', onPressed: () {}),
      ));
      final id = _id;
      closed.closed.then((reason) async {
        if (reason != SnackBarClosedReason.action) await repo.delete(id);
        pending.state = {...pending.state}..remove(id);
        version.state++;
      });
      return;
    }
    if (!await _confirm('Delete campaign?', 'Its recipient list and send history will be removed.', 'Delete')) return;
    await ref.read(campaignRepositoryProvider).delete(_id);
    _refresh();
    if (mounted) context.go('/');
  }

  Future<void> _sendAgain(Campaign c) async {
    final campaigns = ref.read(campaignRepositoryProvider);
    final audience = await campaigns.audience(c.id);
    final unsent = [
      for (final r in await campaigns.recipients(c.id))
        if (r.status == RecipientStatus.failed || r.status == RecipientStatus.cancelled) r,
    ];
    // A copy of texts from Contacts++ would go on top of its own retries, so
    // those that didn't go are sent again first.
    final fromContacts = unsent.isNotEmpty && (await ref.read(relayRunnerProvider).fromContacts(c.id)).isNotEmpty;
    if (!mounted) return;
    if (fromContacts) return _sendUnsentAgain(unsent);
    var onlyUnsent = false;
    final mode = await showDialog<ResendMode>(
      context: context,
      builder: (ctx) => SimpleDialog(title: const Text('Send again to…'), children: [
        if (unsent.isNotEmpty && unsent.length < c.recipientCount)
          SimpleDialogOption(
            onPressed: () {
              onlyUnsent = true;
              Navigator.pop(ctx);
            },
            child: ListTile(
              title: Text(unsent.length == 1 ? 'Only the one it didn\'t reach' : 'Only the ${unsent.length} it didn\'t reach'),
              subtitle: const Text('Same message. The others don\'t get it again.'),
            ),
          ),
        SimpleDialogOption(
          onPressed: () => Navigator.pop(ctx, ResendMode.sameRecipients),
          child: const ListTile(
            title: Text('The same people as before'),
            subtitle: Text('Same messages. Anyone who has since opted out or been suppressed is left out.'),
          ),
        ),
        if (!audience.isEmpty)
          SimpleDialogOption(
            onPressed: () => Navigator.pop(ctx, ResendMode.currentAudience),
            child: const ListTile(
              title: Text('Everyone in the groups now'),
              subtitle: Text('Includes people added since; messages are written again.'),
            ),
          ),
      ]),
    );
    if (onlyUnsent) return _sendUnsentAgain(unsent);
    if (mode == null) return;
    setState(() => _busy = true);
    try {
      final caps = ref.read(capabilitiesProvider).valueOrNull;
      final platform = caps?.platform == SmsPlatform.ios ? 'ios' : c.platform;
      final id = await ref.read(composerProvider).resend(c.id, mode, platform: platform);
      _refresh();
      if (mounted) context.go('/campaigns/$id');
    } on ResendRefusedException catch (e) {
      _snack(e.message);
    } on ProRequiredException catch (e) {
      if (mounted) await showProRequired(context, e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Sends texts that didn't go again. Those that came from Contacts++ are
  /// asked for first: it may be sending them again itself, or by another way.
  Future<void> _sendUnsentAgain(List<CampaignRecipient> unsent) async {
    if (_busy || unsent.isEmpty) return;
    setState(() => _busy = true);
    try {
      final runner = ref.read(relayRunnerProvider);
      var go = unsent;
      final refused = <String>[];
      final unchecked = <CampaignRecipient>[];
      Map<int, String?> answers;
      try {
        answers = await runner.takeBack([for (final r in unsent) r.id]);
      } catch (_) {
        final linked = await runner.fromContacts(_id);
        answers = {for (final r in unsent) if (linked.contains(r.id)) r.id: 'unknown'};
      }
      go = [];
      for (final r in unsent) {
        final reason = answers[r.id];
        if (reason == null) {
          go.add(r);
        } else if (reason == 'unknown') {
          unchecked.add(r);
        } else {
          refused.add(reason);
        }
      }
      if (unchecked.isNotEmpty) {
        final n = unchecked.length;
        if (!mounted) return;
        if (await _confirm(
            'Send without checking?',
            '${n == 1 ? 'This text' : '$n of these texts'} came through Contacts++, which couldn\'t say whether '
                '${n == 1 ? 'it has' : 'they have'} been sent another way. Sending now could deliver '
                '${n == 1 ? 'it' : 'them'} twice.',
            'Send anyway')) {
          go.addAll(unchecked);
        }
      }
      final attempts = ref.read(attemptRepositoryProvider);
      for (final r in go) {
        await attempts.requeue(r.id);
      }
      await attempts.finalizeCampaign(_id);
      if (refused.isNotEmpty) {
        _snack(notSentAgainText(refused, going: go.length));
      } else if (go.isNotEmpty) {
        _snack(go.length == 1 ? 'Ready to go again.' : '${go.length} texts are ready to go again.');
      }
    } on AttemptRefusedException catch (e) {
      _snack(e.message);
    } finally {
      _refresh();
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _recipientAction(CampaignRecipient r, String action) async {
    final attempts = ref.read(attemptRepositoryProvider);
    try {
      switch (action) {
        case 'retry':
          await _sendUnsentAgain([r]);
          return;
        case 'retry_unknown':
          if (!await _confirm('Send again?',
              'This message may already have reached ${r.name}. Sending again could deliver it twice.', 'Send again')) {
            return;
          }
          await attempts.requeue(r.id, acknowledgeDuplicateRisk: true);
        case 'mark_sent':
          await attempts.resolveUnknown(r.id, RecipientStatus.sent);
        case 'mark_failed':
          await attempts.resolveUnknown(r.id, RecipientStatus.failed);
      }
      await attempts.finalizeCampaign(_id);
    } on AttemptRefusedException catch (e) {
      _snack(e.message);
    }
    _refresh();
  }

  @override
  Widget build(BuildContext context) {
    final campaign = ref.watch(campaignProvider(_id));
    final recipients = ref.watch(campaignRecipientsProvider(_id));
    final caps = ref.watch(capabilitiesProvider);
    return campaign.when(
      // Re-reads while sending keep the page as it is until the new numbers arrive.
      skipLoadingOnReload: true,
      loading: () => Scaffold(appBar: AppBar(), body: const Center(child: CircularProgressIndicator())),
      error: (e, _) => Scaffold(appBar: AppBar(), body: const Center(child: Text('Could not load this campaign.'))),
      data: (c) {
        if (c == null) {
          return Scaffold(appBar: AppBar(), body: const Center(child: Text('This campaign no longer exists.')));
        }
        final list = recipients.valueOrNull ?? const <CampaignRecipient>[];
        final editable = c.status == CampaignStatus.draft || c.status == CampaignStatus.ready;
        return Scaffold(
          appBar: AppBar(title: Text(c.name), actions: [
            if (editable)
              IconButton(
                  tooltip: 'Edit', icon: const Icon(Icons.edit), onPressed: () => context.go('/campaigns/$_id/edit')),
            if (!_live.contains(c.status))
              IconButton(tooltip: 'Delete', icon: const Icon(Icons.delete_outline), onPressed: _delete),
          ]),
          bottomNavigationBar: SafeArea(child: _actions(c, caps, list)),
          body: ListView(padding: pagePadding(context, extra: 24), children: [
            // Wrap, not Row: long status labels or large text sizes must not overflow.
            Wrap(spacing: 10, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
              StatusTag(campaignStatusLabel(c.status), tone: campaignTone(c.status)),
              Text('${c.recipientCount} recipients', style: TextStyle(color: AppColors.of(context).muted)),
            ]),
            if (c.recipientCount > 0) ...[
              const SizedBox(height: 12),
              ProgressLine(
                value: list.where((r) => r.status != RecipientStatus.pending).length / c.recipientCount,
                tone: campaignTone(c.status) == Tone.danger ? Tone.danger : Tone.success,
              ),
            ],
            if (pausedReasonText(c) case final why?)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Row(children: [
                  const Icon(Icons.hourglass_bottom, size: 18),
                  const SizedBox(width: 6),
                  Expanded(child: Text(why)),
                ]),
              ),
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                  color: AppColors.of(context).surface,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: AppColors.of(context).line)),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                if (c.channel.usesEmail && (c.subject ?? '').isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Text('Subject: ${c.subject}', style: const TextStyle(fontWeight: FontWeight.w700)),
                  ),
                Text(c.messageTemplate, style: const TextStyle(height: 1.45)),
              ]),
            ),
            if (c.sourceCampaignId != null)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: () => context.go('/campaigns/${c.sourceCampaignId}'),
                  icon: const Icon(Icons.history),
                  label:
                      Text(c.scheduleId != null ? 'Scheduled run · open the original' : 'Resent · open the original'),
                ),
              ),
            if (c.scheduleId == null) _ScheduleSection(campaign: c),
            const SizedBox(height: 16),
            StatusCounts(list),
            SimBreakdown(list),
            const SizedBox(height: 8),
            if (c.status == CampaignStatus.draft)
              const Text('This campaign has no recipients yet. Edit it to choose who receives it.'),
            for (final r in list) _RecipientTile(r, onAction: (a) => _recipientAction(r, a)),
          ]),
        );
      },
    );
  }

  Widget _actions(Campaign c, AsyncValue<SmsCapabilities> caps, List<CampaignRecipient> list) {
    final buttons = <Widget>[];
    final cap = caps.valueOrNull;
    final hasPending = list.any((r) => r.status == RecipientStatus.pending);
    String? note;
    switch (c.status) {
      case CampaignStatus.ready || CampaignStatus.paused || CampaignStatus.awaitingUserAction:
        if (cap == null) {
          note = caps.isLoading ? null : 'Messaging is unavailable on this device.';
        } else if (hasPending) {
          final textsPending = list.any((r) => r.status == RecipientStatus.pending && !r.isEmail);
          // From the Contacts++ number the server sends: no SIM or Messages app needed.
          final viaNumber = c.subscriptionId == null &&
              numberIdOf(c.simChoice ?? ref.watch(sendSettingsProvider).valueOrNull?.simChoice) != null;
          final handoff =
              textsPending && !viaNumber && !cap.canSendDirectly && cap.usesComposerHandoff; // iOS, or Android fallback
          final canTry = viaNumber || cap.canSendDirectly || cap.usesComposerHandoff || !textsPending;
          if (!canTry || (handoff && cap.platform == SmsPlatform.android)) {
            note = cap.messageForUser ?? 'Sending is not available on this device.';
          }
          final texts = list.where((r) => !r.isEmail).toList();
          final done = texts.where((r) => r.status != RecipientStatus.pending).length;
          // Paused with its organisation's link: it carries on when the link is
          // resumed (the line under the progress bar says so), never on its own.
          final heldByOrganization = c.status == CampaignStatus.paused && c.pausedReason == 'organization';
          buttons.add(FilledButton.icon(
            onPressed: (!canTry || _busy || heldByOrganization) ? null : () => _send(c, cap, list),
            icon: const Icon(Icons.send),
            label: Text(handoff
                ? 'Open next message (${done + 1} of ${texts.length})'
                : c.status == CampaignStatus.paused
                    ? 'Resume'
                    : 'Send'),
          ));
          if (cap.platform == SmsPlatform.android &&
              (cap.blocker == DirectSendBlocker.notDefaultApp || cap.blocker == DirectSendBlocker.permissionDenied)) {
            buttons.add(TextButton(onPressed: _enableAutomatic, child: const Text('Turn on automatic sending')));
          }
        }
        if (c.status != CampaignStatus.ready) {
          buttons.add(OutlinedButton.icon(
              onPressed: _cancel, icon: const Icon(Icons.cancel_outlined), label: const Text('Cancel campaign')));
        }
      case CampaignStatus.draft:
        buttons.add(FilledButton.icon(
          onPressed: () => context.go('/campaigns/$_id/edit'),
          icon: const Icon(Icons.edit),
          label: const Text('Continue editing'),
        ));
      case CampaignStatus.running:
        buttons.add(FilledButton.tonalIcon(
          onPressed: () async {
            // The sender checks the status before each message (works for the background service too).
            await ref.read(campaignRepositoryProvider).requestPause(_id);
            _refresh();
            _snack('Pausing after the current message.');
          },
          icon: const Icon(Icons.pause),
          label: const Text('Pause'),
        ));
        buttons.add(OutlinedButton.icon(
            onPressed: _cancel, icon: const Icon(Icons.cancel_outlined), label: const Text('Cancel campaign')));
      case CampaignStatus.completed ||
            CampaignStatus.partiallyCompleted ||
            CampaignStatus.failed ||
            CampaignStatus.cancelled:
        buttons.add(FilledButton.tonalIcon(
          onPressed: _busy ? null : () => _sendAgain(c),
          icon: const Icon(Icons.replay),
          label: const Text('Send again'),
        ));
    }
    if (buttons.isEmpty && note == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.all(12),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        if (note != null)
          Padding(padding: const EdgeInsets.only(bottom: 8), child: Text(note, textAlign: TextAlign.center)),
        Wrap(spacing: 12, runSpacing: 8, alignment: WrapAlignment.center, children: buttons),
      ]),
    );
  }
}

/// The text everyone gets when a campaign with names goes to many at once.
class _SameTextDialog extends StatefulWidget {
  const _SameTextDialog({required this.draft, required this.people, this.signature});
  final String draft;
  final String? signature;
  final int people;

  @override
  State<_SameTextDialog> createState() => _SameTextDialogState();
}

class _SameTextDialogState extends State<_SameTextDialog> {
  late final _text = TextEditingController(text: widget.draft);

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('The same text for everyone'),
        content: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('All ${widget.people} people still waiting get this. Change it if it reads oddly without the name.'),
            const SizedBox(height: 12),
            TextField(
              controller: _text,
              minLines: 3,
              maxLines: 8,
              decoration: const InputDecoration(labelText: 'Message', border: OutlineInputBorder()),
              onChanged: (_) => setState(() {}),
            ),
            MessageCounter(
              template: _text.text,
              signature: widget.signature,
              onUsePlain: (plain) => setState(() => replaceKeepingCursor(_text, plain)),
            ),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          FilledButton(
              onPressed: _text.text.trim().isEmpty ? null : () => Navigator.pop(context, _text.text.trim()),
              child: const Text('Use this text')),
        ],
      );
}

/// Texts per SIM, to track how each SIM is sending: how many went from it,
/// were delivered and failed. Shown once texts have gone from a known SIM.
class SimBreakdown extends StatelessWidget {
  const SimBreakdown(this.recipients, {super.key});
  final List<CampaignRecipient> recipients;

  @override
  Widget build(BuildContext context) {
    final bySim = <String, List<CampaignRecipient>>{};
    for (final r in recipients) {
      if (r.sim != null && !r.isEmail) (bySim[r.sim!] ??= []).add(r);
    }
    if (bySim.isEmpty) return const SizedBox.shrink();
    int n(List<CampaignRecipient> rs, RecipientStatus s) => rs.where((r) => r.status == s).length;
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('By SIM', style: TextStyle(fontWeight: FontWeight.w700)),
        for (final e in bySim.entries)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Row(children: [
              const Icon(Icons.sim_card_outlined, size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Text([
                  e.key,
                  '${e.value.length} ${e.value.length == 1 ? 'text' : 'texts'}',
                  if (n(e.value, RecipientStatus.delivered) > 0) '${n(e.value, RecipientStatus.delivered)} delivered',
                  if (n(e.value, RecipientStatus.failed) > 0) '${n(e.value, RecipientStatus.failed)} failed',
                ].join(' · ')),
              ),
            ]),
          ),
      ]),
    );
  }
}

class StatusCounts extends StatelessWidget {
  const StatusCounts(this.recipients, {super.key});
  final List<CampaignRecipient> recipients;

  @override
  Widget build(BuildContext context) {
    final mixed = recipients.any((r) => r.isEmail) && recipients.any((r) => !r.isEmail);
    Widget chips(Iterable<CampaignRecipient> rs, {String? prefix}) {
      final counts = <RecipientStatus, int>{};
      for (final r in rs) {
        counts[r.status] = (counts[r.status] ?? 0) + 1;
      }
      return Wrap(spacing: 8, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
        if (prefix != null) Text(prefix, style: const TextStyle(fontWeight: FontWeight.w700)),
        for (final s in RecipientStatus.values)
          if ((counts[s] ?? 0) > 0) Chip(label: Text('${recipientStatusLabel(s)}: ${counts[s]}')),
      ]);
    }

    if (!mixed) return chips(recipients);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      chips(recipients.where((r) => !r.isEmail), prefix: 'SMS'),
      const SizedBox(height: 6),
      chips(recipients.where((r) => r.isEmail), prefix: 'Email'),
    ]);
  }
}

class _RecipientTile extends StatelessWidget {
  const _RecipientTile(this.r, {required this.onAction});
  final CampaignRecipient r;
  final void Function(String) onAction;

  @override
  Widget build(BuildContext context) {
    // Why it failed, as the phone or carrier said (only on failed texts).
    final why = r.status == RecipientStatus.failed && (r.errorMessage?.trim().isNotEmpty ?? false)
        ? r.errorMessage!.trim()
        : null;
    final items = <PopupMenuEntry<String>>[
      if (r.status == RecipientStatus.failed || r.status == RecipientStatus.cancelled)
        const PopupMenuItem(value: 'retry', child: Text('Send again')),
      if (r.status == RecipientStatus.unknown) ...const [
        PopupMenuItem(value: 'mark_sent', child: Text('I checked: it was sent')),
        PopupMenuItem(value: 'mark_failed', child: Text('I checked: it was not sent')),
        PopupMenuItem(value: 'retry_unknown', child: Text('Send again (may duplicate)')),
      ],
    ];
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Icon(r.isEmail ? Icons.email_outlined : Icons.sms_outlined, size: 20),
      minLeadingWidth: 20,
      title: Text(r.name),
      subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text([r.address, if (r.sim != null) 'from ${r.sim}'].join(' · ')),
        if (why != null)
          Text(why,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: Theme.of(context).colorScheme.error)),
      ]),
      isThreeLine: why != null,
      onTap: () => showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(r.name),
          content: SelectableText('${r.isEmail ? 'Subject: ${r.subject ?? ''}\n\n' : ''}${r.renderedMessage}'
              '\n\nStatus: ${recipientStatusLabel(r.status)}'
              '${r.attemptCount > 0 ? ' · attempts: ${r.attemptCount}' : ''}'
              '${r.sim != null ? '\nSent from: ${r.sim}' : ''}'
              '${why != null ? '\nWhy: $why' : ''}'),
          actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close'))],
        ),
      ),
      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
        Text(recipientStatusLabel(r.status)),
        if (items.isNotEmpty) PopupMenuButton<String>(onSelected: onAction, itemBuilder: (_) => items),
      ]),
    );
  }
}

/// The campaign's schedule, or a button to add one.
class _ScheduleSection extends ConsumerWidget {
  const _ScheduleSection({required this.campaign});
  final Campaign campaign;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(campaignScheduleProvider(campaign.id)).valueOrNull;
    ScheduleRepository repo() => ref.read(scheduleRepositoryProvider);
    void refresh() => ref.read(dataVersionProvider.notifier).state++;
    if (s == null) {
      return Align(
        alignment: Alignment.centerLeft,
        child: TextButton.icon(
          onPressed: () => context.push('/campaigns/${campaign.id}/schedule'),
          icon: const Icon(Icons.event_repeat),
          label: const Text('Schedule…'),
        ),
      );
    }
    final lines = <String>[
      describeSchedule(specOf(s)),
      if (!s.enabled) s.nextRunAt == null ? 'Finished' : 'Paused',
      if (s.enabled && s.nextRunAt != null) 'Next run: ${formatDateTime(s.nextRunAt!)}',
      if (s.lastOutcome != null && s.lastRunAt != null)
        'Last: ${scheduleOutcomeLabel(s.lastOutcome!)} (${formatDateTime(s.lastRunAt!)})',
    ];
    return Card(
      margin: const EdgeInsets.only(top: 12),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            const Icon(Icons.event_repeat),
            const SizedBox(width: 8),
            Expanded(child: Text(lines.first, style: Theme.of(context).textTheme.titleSmall)),
          ]),
          for (final l in lines.skip(1)) Padding(padding: const EdgeInsets.only(top: 4), child: Text(l)),
          Wrap(spacing: 4, children: [
            TextButton(onPressed: () => context.push('/campaigns/${campaign.id}/schedule'), child: const Text('Edit')),
            if (s.enabled)
              TextButton(
                  onPressed: () async {
                    await repo().setEnabled(s.id, false, now: DateTime.now());
                    refresh();
                  },
                  child: const Text('Pause'))
            else
              TextButton(
                  onPressed: () async {
                    await repo().setEnabled(s.id, true, now: DateTime.now());
                    refresh();
                  },
                  child: const Text('Resume')),
            TextButton(
              onPressed: () async {
                final ok = await showDialog<bool>(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    title: const Text('Remove schedule?'),
                    content: const Text('No more runs will be sent. Past runs and their reports are kept.'),
                    actions: [
                      TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
                      FilledButton.icon(
                          onPressed: () => Navigator.pop(ctx, true),
                          icon: const Icon(Icons.remove_circle_outline),
                          label: const Text('Remove')),
                    ],
                  ),
                );
                if (ok == true) {
                  await repo().delete(s.id);
                  refresh();
                }
              },
              child: const Text('Remove'),
            ),
          ]),
        ]),
      ),
    );
  }
}
