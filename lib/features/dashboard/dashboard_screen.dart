import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../app/capability_providers.dart';
import '../../app/providers.dart';
import '../../app/sending_providers.dart';
import '../../app/theme.dart';
import '../../data/repositories/schedule_repository.dart';
import '../../domain/models/campaign.dart';
import '../../domain/models/statuses.dart';
import '../../domain/services/schedule_calculator.dart';
import '../../platform/sms/sms_capability_service.dart';
import '../campaigns/campaign_labels.dart';
import '../common/page_layout.dart';
import '../common/paged_list.dart';
import '../common/ui.dart';
import '../birthdays/birthday_wishes_screen.dart';
import '../replies/campaign_replies.dart';
import '../replies/replies_view.dart';
import '../replies/reply_providers.dart';
import '../settings/send_usage.dart';
import '../account/signed_out_banner.dart';
import '../setup/setup_banner.dart';

/// The Campaigns tab (home): this week at a glance, what's scheduled, drafts
/// and recent sends with progress. One button to start a new campaign.
/// Long-press a campaign (or tap Select) to pick several, or all, and delete
/// them with Undo. Campaigns still sending can't be picked: stop them first.
class DashboardScreen extends ConsumerStatefulWidget {
  const DashboardScreen({super.key});

  @override
  ConsumerState<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends ConsumerState<DashboardScreen> {
  bool _replies = false; // the Replies tab
  Set<int>? _selected; // null = not selecting
  List<int> _selectable = const [];
  bool _more = false; // campaigns not loaded yet
  bool _selectAll = false; // Select all: also pick each page as it loads
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_maybeMore);
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  /// Near the end of the list, load the next page of campaigns (once at a time).
  void _maybeMore() {
    final s = ref.read(dashboardStatsProvider).valueOrNull;
    if (s == null || !_scroll.hasClients || s.recent.length >= s.totalCampaigns) return;
    final limit = ref.read(dashboardCampaignLimitProvider.notifier);
    if (s.recent.length < limit.state) return; // the last page is still loading
    if (_scroll.position.extentAfter < 600) limit.state += dashboardCampaignPage;
  }

  static const _live = {CampaignStatus.running, CampaignStatus.awaitingUserAction};
  static bool _canDelete(Campaign c) => !_live.contains(c.status);

  void _toggle(Campaign c) {
    if (!_canDelete(c)) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Text('This campaign is still sending. Stop it first to delete it.')));
      return;
    }
    setState(() {
      final s = _selected ??= {};
      if (!s.remove(c.id)) {
        s.add(c.id);
      } else {
        _selectAll = false; // a choice made by hand stands
      }
    });
  }

  /// Hidden at once; really deleted when the Undo snackbar closes.
  void _deleteSelected(Set<int> picked) {
    // A row for several days of API texts deletes them all.
    final together = ref.read(dashboardStatsProvider).valueOrNull?.together ?? const {};
    final ids = {for (final id in picked) ...together[id] ?? [id]};
    final pending = ref.read(pendingCampaignDeletesProvider.notifier);
    final repo = ref.read(campaignRepositoryProvider);
    final version = ref.read(dataVersionProvider.notifier);
    pending.state = {...pending.state, ...ids};
    setState(() => _selected = null);
    final n = picked.length;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text(n == 1 ? 'Campaign deleted' : '$n campaigns deleted'),
        action: SnackBarAction(label: 'Undo', onPressed: () {}),
      )).closed.then((reason) async {
        if (reason != SnackBarClosedReason.action) await repo.deleteAll(ids);
        pending.state = {...pending.state}..removeAll(ids);
        version.state++;
      });
  }

  /// Everything, including campaigns further down that haven't loaded yet.
  void _pickAll(Set<int> selected) {
    final s = ref.read(dashboardStatsProvider).valueOrNull;
    if (s != null && _more) {
      _selectAll = true;
      ref.read(dashboardCampaignLimitProvider.notifier).state = s.totalCampaigns;
    }
    setState(() => _selected = {...selected, ..._selectable});
  }

  Widget _selectionBar(Set<int> selected) {
    final allSelected = _selectable.isNotEmpty && !_more && selected.containsAll(_selectable);
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
        child: Row(children: [
          Expanded(
            child: OutlinedButton(
              onPressed: () => allSelected
                  ? setState(() {
                      _selectAll = false;
                      _selected = {};
                    })
                  : _pickAll(selected),
              child: Text(allSelected ? 'Clear' : 'Select all', maxLines: 1),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: FilledButton.icon(
              style: FilledButton.styleFrom(
                  backgroundColor: Theme.of(context).colorScheme.error,
                  foregroundColor: Theme.of(context).colorScheme.onError),
              // While Select all is still loading the rest, wait for it.
              onPressed: selected.isEmpty || _selectAll ? null : () => _deleteSelected({...selected}),
              icon: const Icon(Icons.delete_outline),
              label: Text(selected.isEmpty ? 'Delete' : 'Delete (${selected.length})', maxLines: 1),
            ),
          ),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final stats = ref.watch(dashboardStatsProvider);
    final caps = ref.watch(capabilitiesProvider).valueOrNull;
    final setup = ref.watch(setupStatusProvider).valueOrNull;
    final schedules = ref.watch(schedulesProvider).valueOrNull ?? const <ScheduleListItem>[];
    final settings = ref.watch(sendSettingsProvider).valueOrNull;
    final loaded = stats.valueOrNull;
    if (_selectAll && _selected != null && loaded != null) {
      final hidden = ref.read(pendingCampaignDeletesProvider);
      _selected!.addAll([
        for (final c in loaded.recent)
          if (_canDelete(c) && !hidden.contains(c.id)) c.id
      ]);
      if (loaded.recent.length >= loaded.totalCampaigns) _selectAll = false;
    }
    if (_selected == null) _selectAll = false;
    // Worked out before the selection bar is built, which reads them.
    if (loaded != null) {
      final hidden = ref.watch(pendingCampaignDeletesProvider);
      _selectable = [
        for (final c in loaded.recent)
          if (_canDelete(c) && !hidden.contains(c.id)) c.id
      ];
      _more = loaded.recent.length < loaded.totalCampaigns;
    }
    final selected = _selected;
    // Texts can be read here only on Android.
    final hasReplies = ref.watch(messagesServiceProvider) != null;
    final replies = hasReplies ? ref.watch(campaignRepliesProvider).valueOrNull ?? const [] : const <RepliedCampaign>[];
    final showReplies = hasReplies && _replies && selected == null;
    final unreadReplies = replies.fold<int>(0, (n, c) => n + c.unread);
    final repliedBy = {for (final c in replies) c.campaignId: c.people.length};

    return PopScope(
      canPop: selected == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) setState(() => _selected = null);
      },
      child: Scaffold(
        floatingActionButton: selected != null
            ? null
            : FloatingActionButton.extended(
                // Tabs stay alive side by side under the shell: each FAB needs its own hero tag.
                heroTag: 'fab-campaigns',
                onPressed: () => context.push('/campaigns/new'),
                icon: const Icon(Icons.add),
                label: const Text('New campaign'),
              ),
        bottomNavigationBar: selected == null ? null : _selectionBar(selected),
        body: SafeArea(
          bottom: false,
          // While picking, the count and ✕ stay in view above the list.
          child: Column(children: [
            if (selected != null)
              TabTitle('${selected.length} selected',
                  trailing: IconButton(
                      tooltip: 'Done',
                      icon: const Icon(Icons.close),
                      onPressed: () => setState(() => _selected = null)))
            else
              TabTitle('Campaigns',
                  trailing: showReplies || (loaded?.recent.isEmpty ?? true)
                      ? null
                      : IconButton(
                          tooltip: 'Select',
                          icon: const Icon(Icons.checklist),
                          onPressed: () => setState(() => _selected = {}))),
            if (hasReplies && selected == null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                child: SizedBox(
                  width: double.infinity,
                  child: SegmentedButton<bool>(
                    showSelectedIcon: false,
                    segments: [
                      const ButtonSegment(
                          value: false, icon: Icon(Icons.campaign_outlined), label: Text('Campaigns')),
                      ButtonSegment(
                          value: true,
                          icon: const Icon(Icons.quickreply_outlined),
                          label: Text(unreadReplies > 0 ? 'Replies · $unreadReplies' : 'Replies')),
                    ],
                    selected: {_replies},
                    onSelectionChanged: (v) => setState(() => _replies = v.first),
                  ),
                ),
              ),
            Expanded(
              child: showReplies ? const RepliesView() : stats.when(
                // "Show more" and deletes re-read: keep the list on screen meanwhile.
                skipLoadingOnReload: true,
                loading: () => const Center(child: CircularProgressIndicator()),
                error: (e, _) => Center(
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    const Text('Could not load your campaigns.'),
                    const SizedBox(height: 12),
                    FilledButton.tonalIcon(
                      onPressed: () => ref.invalidate(dashboardStatsProvider),
                      icon: const Icon(Icons.refresh),
                      label: const Text('Try again'),
                    ),
                  ]),
                ),
                data: (s) {
                  final hidden = ref.watch(pendingCampaignDeletesProvider);
                  final shown = s.recent.where((c) => !hidden.contains(c.id)).toList();
                  final drafts = shown.where((c) => c.status == CampaignStatus.draft).toList();
                  final sent = shown.where((c) => c.status != CampaignStatus.draft).toList();
                  final nothingYet = shown.isEmpty && schedules.isEmpty;
                  final more = _more;
                  Widget pick(Campaign c, Widget card) => _Selectable(
                        selecting: selected != null,
                        picked: selected?.contains(c.id) ?? false,
                        enabled: _canDelete(c),
                        onToggle: () => _toggle(c),
                        child: card,
                      );
                  // A short list on a tall screen can't scroll: fill it first.
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (mounted) _maybeMore();
                  });
                  return ListView(
                      controller: _scroll,
                      padding: pagePadding(context, extra: fabClearance).copyWith(top: 0),
                      children: [
                        if (selected == null) ...[
                          if (setup != null && !setup.complete) SetupBanner(missing: setup.missingRequired),
                          if (ref.watch(signInEndedProvider).valueOrNull ?? false) const SignedOutBanner(),
                          if (caps != null && !caps.canSendDirectly) _CapabilityNote(caps),
                          const _BirthdayCard(),
                        ],
                        if (nothingYet)
                          _Welcome(contacts: s.contacts)
                        else ...[
                          if (selected == null) ...[
                            _WeekCard(stats: s, dailyLimit: settings?.overall.dailyLimit ?? 0),
                            if (settings != null && settings.numberId == null && (caps?.canSendDirectly ?? false))
                              UsageSummary(settings: settings, onTap: () => context.push('/settings/send')),
                            if (schedules.isNotEmpty) ...[
                              const SectionLabel('Scheduled'),
                              for (final i in schedules) _ScheduleCard(i),
                            ],
                          ],
                          if (drafts.isNotEmpty) ...[
                            const SectionLabel('Drafts'),
                            for (final c in drafts) pick(c, _DraftCard(c)),
                          ],
                          if (sent.isNotEmpty) ...[
                            const SectionLabel('Recent'),
                            for (final c in sent) pick(
                                  c,
                                  _CampaignCard(c, s.progress[c.id] ?? const {},
                                      days: s.together[c.id]?.length ?? 1,
                                      replied: [
                                        for (final id in s.together[c.id] ?? [c.id]) repliedBy[id] ?? 0
                                      ].fold(0, (a, b) => a + b))),
                          ],
                          if (more) PagedListFooter(shown: s.recent.length, total: s.totalCampaigns),
                        ],
                      ]);
                },
              ),
            ),
          ]),
        ),
      ),
    );
  }
}

/// A campaign card that can be picked: long-press starts picking; while
/// picking, a tap toggles it and a tick box shows. Still-sending ones are
/// greyed out with an empty, disabled box.
class _Selectable extends StatelessWidget {
  const _Selectable(
      {required this.selecting,
      required this.picked,
      required this.enabled,
      required this.onToggle,
      required this.child});
  final bool selecting, picked, enabled;
  final VoidCallback onToggle;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!selecting) return GestureDetector(onLongPress: onToggle, child: child);
    return Opacity(
      opacity: enabled ? 1 : 0.5,
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: onToggle,
        child: Row(children: [
          SizedBox.square(
            dimension: 48,
            child: Checkbox(value: picked, onChanged: enabled ? (_) => onToggle() : null),
          ),
          // The card's own tap would open it: picking takes over.
          Expanded(child: IgnorePointer(child: child)),
        ]),
      ),
    );
  }
}

class _WeekCard extends StatelessWidget {
  const _WeekCard({required this.stats, required this.dailyLimit});
  final DashboardStats stats;
  final int dailyLimit;

  @override
  Widget build(BuildContext context) {
    final onGreen = Theme.of(context).colorScheme.onPrimary;
    Widget figure(String value, String label) => Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(value, style: TextStyle(fontSize: 26, fontWeight: FontWeight.w800, color: onGreen)),
            Text(label, style: TextStyle(fontSize: 13, color: onGreen.withValues(alpha: 0.85))),
          ]),
        );
    final delivered = stats.sentThisWeek == 0 || stats.deliveredThisWeek == 0
        ? '—'
        : '${(100 * stats.deliveredThisWeek / stats.sentThisWeek).round()}%';
    return Container(
      margin: const EdgeInsets.only(top: 4),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(color: Theme.of(context).colorScheme.primary, borderRadius: BorderRadius.circular(22)),
      child: Row(children: [
        figure('${stats.sentThisWeek}', 'sent this week'),
        figure(delivered, 'delivered'),
        figure('${stats.contacts}', 'contacts'),
      ]),
    );
  }
}

class _Welcome extends StatelessWidget {
  const _Welcome({required this.contacts});
  final int contacts;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 24),
        child: EmptyState(
          icon: Icons.campaign_outlined,
          title: 'No campaigns yet',
          text: contacts == 0
              ? 'Start by adding the people you want to message. Then write one message and send it to everyone.'
              : 'You have $contacts contacts. Write a message once and send it to a group.',
          action: contacts == 0
              ? FilledButton.icon(
                  onPressed: () => context.go('/contacts'),
                  icon: const Icon(Icons.person_add_alt),
                  label: const Text('Add contacts'))
              : FilledButton.icon(
                  onPressed: () => context.push('/campaigns/new'),
                  icon: const Icon(Icons.add),
                  label: const Text('New campaign')),
        ),
      );
}

class _ScheduleCard extends StatelessWidget {
  const _ScheduleCard(this.i);
  final ScheduleListItem i;

  @override
  Widget build(BuildContext context) {
    final s = i.schedule;
    final c = AppColors.of(context);
    final next = s.enabled ? s.nextRunAt : null;
    return Card(
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: () => context.push('/campaigns/${s.campaignId}'),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Row(children: [
            Container(
              width: 56,
              height: 58,
              decoration:
                  BoxDecoration(color: s.enabled ? c.warnBg : c.neutralBg, borderRadius: BorderRadius.circular(14)),
              child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                Text(next == null ? (s.enabled ? 'DONE' : 'PAUSED') : formatWhen(next).split(' ').first.toUpperCase(),
                    style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: c.warnFg)),
                if (next != null)
                  Text('${next.hour.toString().padLeft(2, '0')}:${next.minute.toString().padLeft(2, '0')}',
                      style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
              ]),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(i.campaignName, style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 2),
                Text(describeSchedule(specOf(s)), style: TextStyle(color: c.muted, fontSize: 13)),
                if (s.lastOutcome != null) ...[
                  const SizedBox(height: 6),
                  StatusTag('Last: ${scheduleOutcomeLabel(s.lastOutcome!)}',
                      tone: s.lastOutcome!.name == 'started' ? Tone.success : Tone.warn),
                ],
              ]),
            ),
          ]),
        ),
      ),
    );
  }
}

class _DraftCard extends StatelessWidget {
  const _DraftCard(this.c);
  final Campaign c;

  @override
  Widget build(BuildContext context) => Card(
        child: InkWell(
          borderRadius: BorderRadius.circular(20),
          // A draft opens straight back into the editor.
          onTap: () => context.push('/campaigns/${c.id}/edit'),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Expanded(child: Text(c.name, style: Theme.of(context).textTheme.titleMedium)),
                const StatusTag('Draft'),
              ]),
              if (c.messageTemplate.trim().isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(c.messageTemplate,
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: AppColors.of(context).muted)),
              ],
            ]),
          ),
        ),
      );
}

class _CampaignCard extends StatelessWidget {
  const _CampaignCard(this.c, this.counts, {this.days = 1, this.replied = 0});

  /// More than one: this row stands for several days of one kind of API text.
  final int days;
  final int replied;
  final Campaign c;
  final Map<RecipientStatus, int> counts;

  @override
  Widget build(BuildContext context) {
    final total = c.recipientCount;
    final done = total - (counts[RecipientStatus.pending] ?? 0);
    final detail = [
      days > 1 ? countsText(total, counts, one: 'text', many: 'texts') : countsText(total, counts),
      if (replied > 0) '$replied replied',
      if (days > 1) 'last sent ${campaignDay(c.createdAt.toLocal()).replaceFirst('T', 't').replaceFirst('Y', 'y')}',
      if (pausedReasonText(c) case final why?) why,
    ].join(' · ');
    return Card(
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: () => context.push(days > 1 ? '/campaign-runs/${c.id}' : '/campaigns/${c.id}'),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Expanded(child: Text(c.name, style: Theme.of(context).textTheme.titleMedium)),
              StatusTag(campaignStatusLabel(c.status), tone: campaignTone(c.status)),
            ]),
            if (total > 0) ...[
              const SizedBox(height: 12),
              ProgressLine(
                  value: done / total, tone: campaignTone(c.status) == Tone.danger ? Tone.danger : Tone.success),
            ],
            const SizedBox(height: 8),
            Text(detail, style: TextStyle(fontSize: 13, color: AppColors.of(context).muted)),
          ]),
        ),
      ),
    );
  }
}

/// Only when the phone can't send by itself (e.g. Messages-app mode); kept short.
class _CapabilityNote extends StatelessWidget {
  const _CapabilityNote(this.c);
  final SmsCapabilities c;

  @override
  Widget build(BuildContext context) {
    final colors = AppColors.of(context);
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: colors.infoBg, borderRadius: BorderRadius.circular(16)),
      child: Row(children: [
        Icon(Icons.info_outline, color: colors.infoFg),
        const SizedBox(width: 10),
        Expanded(
          child: Text(c.messageForUser ?? 'Direct sending is not available on this device.',
              style: TextStyle(color: colors.infoFg)),
        ),
      ]),
    );
  }
}

/// Birthday wishes at a glance: on or off, and who's next.
class _BirthdayCard extends ConsumerWidget {
  const _BirthdayCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(birthdaySettingsProvider).valueOrNull;
    final pro = ref.watch(proStatusProvider).valueOrNull?.isPro() ?? false;
    final next = (ref.watch(upcomingBirthdaysProvider).valueOrNull ?? const []).firstOrNull;
    final on = (s?.enabled ?? false) && pro;
    final c = AppColors.of(context);
    final now = DateTime.now();
    String? nextText;
    if (next != null) {
      final today = next.on.year == now.year && next.on.month == now.month && next.on.day == now.day;
      nextText = '${next.contact.name}, ${today ? 'today' : '${next.on.day}/${next.on.month}'}';
    }
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: ListTile(
        leading: Icon(Icons.cake_outlined, color: Theme.of(context).colorScheme.primary),
        title: const Text('Birthday wishes'),
        subtitle: Text(on
            ? 'On${nextText == null ? '' : ' · next: $nextText'}'
            : 'An automatic message on each person\'s birthday'),
        trailing: on
            ? const StatusTag('On', tone: Tone.success)
            : pro
                ? Icon(Icons.chevron_right, color: c.muted)
                : const StatusTag('Pro', tone: Tone.info),
        onTap: () => context.push('/birthdays'),
      ),
    );
  }
}
