import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../app/theme.dart';
import '../../domain/models/campaign.dart';
import '../common/page_layout.dart';
import '../common/paged_list.dart';
import '../common/ui.dart';
import 'campaign_labels.dart';

/// One kind of API text ("API · Outreach"), day by day, newest first.
class CampaignRunsScreen extends ConsumerWidget {
  const CampaignRunsScreen({super.key, required this.campaignId});
  final int campaignId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final runs = ref.watch(campaignGroupProvider(campaignId));
    final hidden = ref.watch(pendingCampaignDeletesProvider);
    return Scaffold(
      appBar: AppBar(title: Text(runs.valueOrNull?.firstOrNull?.name ?? 'Campaign')),
      body: runs.when(
        skipLoadingOnReload: true,
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => Center(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Text('Could not load these texts.'),
            const SizedBox(height: 12),
            FilledButton.tonalIcon(
              onPressed: () => ref.invalidate(campaignGroupProvider(campaignId)),
              icon: const Icon(Icons.refresh),
              label: const Text('Try again'),
            ),
          ]),
        ),
        data: (all) {
          final shown = [
            for (final c in all)
              if (!hidden.contains(c.id)) c
          ];
          if (shown.isEmpty) {
            return const SingleChildScrollView(
              child: EmptyState(
                  icon: Icons.campaign_outlined, title: 'Nothing here', text: 'These texts were deleted.'),
            );
          }
          return PagedListView(
            padding: pagePadding(context),
            itemCount: shown.length,
            itemBuilder: (context, i) => _DayCard(shown[i]),
          );
        },
      ),
    );
  }
}

class _DayCard extends ConsumerWidget {
  const _DayCard(this.c);
  final Campaign c;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final counts = ref.watch(campaignCountsProvider(c.id)).valueOrNull ?? const {};
    final sim = switch (c.simChoice) { null => null, 'all' => 'all SIMs', final slot => 'SIM $slot' };
    return Card(
      child: ListTile(
        contentPadding: const EdgeInsets.fromLTRB(16, 6, 12, 6),
        title: Text(campaignDay(c.createdAt.toLocal()), style: Theme.of(context).textTheme.titleMedium),
        subtitle: Text([countsText(c.recipientCount, counts, one: 'text', many: 'texts'), if (sim != null) sim].join(' · '),
            style: TextStyle(fontSize: 13, color: AppColors.of(context).muted)),
        trailing: StatusTag(campaignStatusLabel(c.status), tone: campaignTone(c.status)),
        onTap: () => context.push('/campaigns/${c.id}'),
      ),
    );
  }
}
