import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../app/providers.dart';
import '../../app/sending_providers.dart';
import '../../domain/models/send_settings.dart';
import '../../domain/services/send_limits.dart';
import '../../platform/sms/sms_capability_service.dart';
import '../campaigns/campaign_labels.dart';

/// The phone's SIMs and when texts went in the last 24 hours, by SIM slot
/// (null: the whole phone). Re-read every few seconds while it is on screen,
/// since the background service sends without telling this screen.
final sendTimesProvider =
    FutureProvider.autoDispose<({List<SimSubscription> sims, Map<int?, List<DateTime>> sent})>((ref) async {
  ref.watch(dataVersionProvider);
  final timer = Timer.periodic(const Duration(seconds: 10), (_) {
    final state = WidgetsBinding.instance.lifecycleState;
    if (state == null || state == AppLifecycleState.resumed) ref.invalidateSelf();
  });
  ref.onDispose(timer.cancel);
  final attempts = ref.watch(attemptRepositoryProvider);
  var sims = const <SimSubscription>[];
  try {
    final sms = ref.watch(smsServiceProvider);
    if ((await sms.getCapabilities()).platform == SmsPlatform.android) {
      sims = [...await sms.getAvailableSubscriptions()]..sort((a, b) => a.slotIndex.compareTo(b.slotIndex));
    }
  } catch (_) {/* no SIM list: the whole phone's count still shows */}
  final since = DateTime.now().subtract(const Duration(hours: 24));
  return (
    sims: sims,
    sent: {
      for (final slot in <int?>[null, for (final s in sims) s.slot]) slot: await attempts.sendTimesSince(since, slot: slot),
    },
  );
});

/// "Last hour 42 of 100 · last 24 hours 180 of 300", with a bar for the
/// fuller limit and, once one is reached, when sending starts again.
class UsageLine extends ConsumerWidget {
  const UsageLine({super.key, required this.slot, required this.settings});
  final int? slot;
  final SendSettings settings;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sent = ref.watch(sendTimesProvider).valueOrNull?.sent[slot];
    if (sent == null) return const SizedBox.shrink();
    final u = SendUsage.of(sent: sent, settings: settings, now: DateTime.now());
    final scheme = Theme.of(context).colorScheme;
    final small = Theme.of(context).textTheme.bodySmall;
    final share = u.share, hit = u.hit;
    // Room is left, but only the part kept for sign-in codes.
    final campaigns = hit != null ? null : checkLimits(sent: sent, now: DateTime.now(), settings: settings.ordinary);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(u.text, style: small),
      if (share != null)
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: ExcludeSemantics(
            child: LinearProgressIndicator(
              value: share,
              minHeight: 6,
              borderRadius: BorderRadius.circular(3),
              backgroundColor: scheme.surfaceContainerHighest,
              color: hit != null
                  ? scheme.error
                  : share >= 0.8
                      ? Colors.orange.shade800
                      : scheme.primary,
            ),
          ),
        ),
      if (hit != null)
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text('${limitLabel(hit.kind)} reached. Sending starts again at ${formatWhen(hit.resumeAt)}.',
              style: small?.copyWith(color: scheme.error)),
        ),
      if (campaigns != null)
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text(
              'Campaigns wait until ${formatWhen(campaigns.resumeAt)}. What is left is kept for sign-in codes.',
              style: small),
        ),
    ]);
  }
}

/// One line on the Campaigns screen: what each SIM that is on has used of its
/// limits. Opens Send settings.
class UsageSummary extends ConsumerWidget {
  const UsageSummary({super.key, required this.settings, required this.onTap});
  final SendSettings settings;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final times = ref.watch(sendTimesProvider).valueOrNull;
    if (times == null) return const SizedBox.shrink();
    final now = DateTime.now();
    final lines = <(String, LimitHit?)>[];
    void add(String name, int? slot, SendSettings s) {
      final u = SendUsage.of(sent: times.sent[slot] ?? const [], settings: s, now: now);
      final campaigns = u.hit != null
          ? null
          : checkLimits(sent: times.sent[slot] ?? const [], now: now, settings: s.ordinary);
      lines.add((
        campaigns != null
            ? '$name: ${u.shortText}, campaigns wait until ${formatWhen(campaigns.resumeAt, now: now)}'
            : u.hit == null ? '$name: ${u.shortText}' : '$name: ${limitLabel(u.hit!.kind).toLowerCase()} reached, '
            'sends again at ${formatWhen(u.hit!.resumeAt, now: now)}',
        u.hit,
      ));
    }

    final on = [for (final s in times.sims) if (settings.isOn(s.slot)) s];
    for (final sim in on) {
      add((sim.carrier?.isNotEmpty ?? false) ? sim.carrier! : 'SIM ${sim.slot}', sim.slot, settings.forSlot(sim.slot));
    }
    if (times.sims.isEmpty) add('Texts sent', null, settings);
    final phone = settings.phoneOnly;
    if (times.sims.isNotEmpty && (phone.hourlyLimit > 0 || phone.dailyLimit > 0)) add('Whole phone', null, phone);
    if (lines.isEmpty) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    final small = Theme.of(context).textTheme.bodySmall;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 48),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
          child: Row(children: [
            Icon(Icons.speed, size: 18, color: scheme.onSurfaceVariant),
            const SizedBox(width: 8),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                for (final (text, hit) in lines) Text(text, style: hit == null ? small : small?.copyWith(color: scheme.error)),
              ]),
            ),
            Icon(Icons.chevron_right, size: 18, color: scheme.onSurfaceVariant),
          ]),
        ),
      ),
    );
  }
}
