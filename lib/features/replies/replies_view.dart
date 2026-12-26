import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/app_info.dart';
import '../../app/capability_providers.dart';
import '../../app/sending_providers.dart';
import '../../app/theme.dart';
import '../campaigns/campaign_labels.dart';
import '../common/page_layout.dart';
import '../common/paged_list.dart';
import '../common/ui.dart';
import 'campaign_replies.dart';
import 'reply_providers.dart';

/// "14:05", "Mon 14:05" this week, "3 Dec" before that.
String replyWhen(DateTime t, {DateTime? now}) {
  final n = now ?? DateTime.now();
  return n.difference(t) < const Duration(days: 6) ? formatWhen(t, now: n) : campaignDay(t, now: n);
}

/// The Replies tab of Campaigns: the campaigns people answered, latest reply
/// first. Each opens the people who replied.
class RepliesView extends ConsumerWidget {
  const RepliesView({super.key});

  Future<void> _makeDefault(BuildContext context, WidgetRef ref) async {
    final svc = ref.read(messagesServiceProvider);
    if (svc == null) return;
    // This view can be gone by the time Android's prompt closes.
    final app = ProviderScope.containerOf(context, listen: false);
    if (!await svc.requestDefault()) await svc.openDefaultAppsSettings();
    app.invalidate(capabilitiesProvider);
    app.read(messagesVersionProvider.notifier).state++;
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (ref.watch(isDefaultSmsProvider).valueOrNull == false) {
      return SingleChildScrollView(
        child: EmptyState(
          icon: Icons.sms_outlined,
          title: 'See replies here',
          text: 'Make $appName your default messaging app and the replies to your campaigns appear here.',
          action: FilledButton(onPressed: () => _makeDefault(context, ref), child: const Text('Make default')),
        ),
      );
    }
    return ref.watch(campaignRepliesProvider).when(
          skipLoadingOnReload: true,
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (e, _) => RepliesError(onRetry: () => ref.invalidate(campaignRepliesProvider)),
          data: (all) => all.isEmpty
              ? const SingleChildScrollView(
                  child: EmptyState(
                    icon: Icons.quickreply_outlined,
                    title: 'No replies yet',
                    text: 'When people reply to a campaign, it appears here with what they wrote.',
                  ),
                )
              : PagedListView(
                  padding: pagePadding(context, extra: fabClearance).copyWith(top: 0),
                  itemCount: all.length,
                  itemBuilder: (context, i) => _RepliedCard(all[i]),
                ),
        );
  }
}

class RepliesError extends StatelessWidget {
  const RepliesError({super.key, required this.onRetry});
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text('Could not read the replies.'),
          const SizedBox(height: 12),
          FilledButton.tonalIcon(onPressed: onRetry, icon: const Icon(Icons.refresh), label: const Text('Try again')),
        ]),
      );
}

class _RepliedCard extends StatelessWidget {
  const _RepliedCard(this.c);
  final RepliedCampaign c;

  @override
  Widget build(BuildContext context) {
    final muted = AppColors.of(context).muted;
    final last = c.people.first;
    final n = c.people.length;
    return Card(
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: () => context.push('/campaign-replies/${c.campaignId}'),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Expanded(child: Text(c.name, style: Theme.of(context).textTheme.titleMedium)),
              const SizedBox(width: 8),
              Text(replyWhen(c.latestAt), style: TextStyle(fontSize: 12, color: muted)),
            ]),
            const SizedBox(height: 6),
            Text('${last.name}: ${last.latest.body}', maxLines: 2, overflow: TextOverflow.ellipsis),
            const SizedBox(height: 8),
            Row(children: [
              Expanded(
                child: Text(n == 1 ? '1 person replied' : '$n people replied',
                    style: TextStyle(fontSize: 13, color: muted)),
              ),
              if (c.unread > 0) StatusTag('${c.unread} new', tone: Tone.success),
            ]),
          ]),
        ),
      ),
    );
  }
}
