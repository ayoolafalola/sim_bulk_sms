import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../app/theme.dart';
import '../common/page_layout.dart';
import '../common/paged_list.dart';
import '../common/ui.dart';
import 'campaign_replies.dart';
import 'replies_view.dart';
import 'reply_providers.dart';

/// Everyone who replied to one campaign (or one kind of API text): what they
/// were sent and their latest reply. Tapping opens the whole conversation.
class CampaignRepliesScreen extends ConsumerStatefulWidget {
  const CampaignRepliesScreen({super.key, required this.campaignId});
  final int campaignId;

  @override
  ConsumerState<CampaignRepliesScreen> createState() => _CampaignRepliesScreenState();
}

class _CampaignRepliesScreenState extends ConsumerState<CampaignRepliesScreen> {
  String _query = '';

  bool _matches(CampaignReply p) {
    if (_query.isEmpty) return true;
    final digits = _query.replaceAll(RegExp(r'\D'), '');
    return p.name.toLowerCase().contains(_query) ||
        p.replies.any((m) => m.body.toLowerCase().contains(_query)) ||
        // "0803…" and "+234803…" are the same number.
        (digits.length > 2 && p.phone.contains(digits.replaceFirst(RegExp('^0+'), '')));
  }

  @override
  Widget build(BuildContext context) {
    final group = ref.watch(campaignGroupProvider(widget.campaignId)).valueOrNull;
    final ids = {widget.campaignId, for (final c in group ?? const []) c.id};
    final replies = ref.watch(campaignRepliesProvider);
    final campaign = replies.valueOrNull?.where((c) => ids.contains(c.campaignId)).firstOrNull;
    final people = (campaign?.people ?? const <CampaignReply>[]).where(_matches).toList();
    return Scaffold(
      appBar: AppBar(title: Text(campaign?.name ?? group?.firstOrNull?.name ?? 'Replies')),
      body: replies.when(
        skipLoadingOnReload: true,
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => RepliesError(onRetry: () => ref.invalidate(campaignRepliesProvider)),
        data: (_) => campaign == null
            ? const SingleChildScrollView(
                child: EmptyState(
                  icon: Icons.quickreply_outlined,
                  title: 'No replies',
                  text: 'Replies to this campaign appear here while they are on this phone.',
                ),
              )
            : Column(children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                  child: TextField(
                    decoration:
                        const InputDecoration(prefixIcon: Icon(Icons.search), hintText: 'Search people and replies'),
                    onChanged: (v) => setState(() => _query = v.trim().toLowerCase()),
                  ),
                ),
                Expanded(
                  child: people.isEmpty
                      ? const SingleChildScrollView(
                          child: EmptyState(
                              icon: Icons.search_off, title: 'Nothing here', text: 'Try another search.'))
                      : PagedListView(
                          padding: pagePadding(context).copyWith(left: 0, right: 0, top: 0),
                          itemCount: people.length,
                          separator: const Divider(height: 1, indent: 76),
                          itemBuilder: (context, i) => _PersonTile(people[i]),
                        ),
                ),
              ]),
      ),
    );
  }
}

class _PersonTile extends StatelessWidget {
  const _PersonTile(this.p);
  final CampaignReply p;

  @override
  Widget build(BuildContext context) {
    final muted = AppColors.of(context).muted;
    final fresh = p.unread > 0;
    return InkWell(
      onTap: () => context.push('/messages/thread/${p.threadId}'),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          InitialsAvatar(p.name, size: 48),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Expanded(
                  child: Text(p.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 16, fontWeight: fresh ? FontWeight.w800 : FontWeight.w600)),
                ),
                if (p.stopped) ...[const StatusTag('STOP', tone: Tone.danger), const SizedBox(width: 8)],
                Text(replyWhen(p.latest.date), style: TextStyle(fontSize: 12, color: muted)),
              ]),
              const SizedBox(height: 4),
              Text('You: ${p.sent}',
                  maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, color: muted)),
              const SizedBox(height: 4),
              Text(p.latest.body,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 15, fontWeight: fresh ? FontWeight.w700 : FontWeight.w400)),
              if (p.replies.length > 1)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text('${p.replies.length} replies', style: TextStyle(fontSize: 12, color: muted)),
                ),
            ]),
          ),
        ]),
      ),
    );
  }
}
