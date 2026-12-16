import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/sending_providers.dart';
import '../../app/theme.dart';
import '../../platform/contacts_plus/contacts_plus_api.dart';
import '../../platform/sms/sms_capability_service.dart';
import '../account/account_controller.dart';
import '../common/page_layout.dart';
import '../common/ui.dart';
import 'organization_links.dart';
import 'organizations_controller.dart';

/// The phone's SIMs, for choosing which one an organisation's texts go from.
final _simsProvider = FutureProvider<List<SimSubscription>>((ref) async {
  try {
    return await ref.watch(smsServiceProvider).getAvailableSubscriptions();
  } catch (_) {
    return const [];
  }
});

/// Settings › Organisations: organisations that send their texts from this
/// phone (PRODUCT_SPEC §14.3.13). Answer a request, pause, change the
/// limit, or unlink. Stored links show first, then refresh.
class OrganizationsScreen extends ConsumerStatefulWidget {
  const OrganizationsScreen({super.key});

  @override
  ConsumerState<OrganizationsScreen> createState() => _OrganizationsScreenState();
}

class _OrganizationsScreenState extends ConsumerState<OrganizationsScreen> {
  bool _refreshing = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _refresh());
  }

  Future<void> _refresh() async {
    if (ref.read(accountProvider).valueOrNull == null) return;
    setState(() => _refreshing = true);
    try {
      await ref.read(organizationLinksProvider).refresh();
      _error = null;
    } on ContactsPlusException catch (e) {
      _error = e.message;
    } finally {
      ref.read(orgVersionProvider.notifier).state++;
      if (mounted) setState(() => _refreshing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final signedIn = ref.watch(accountProvider).valueOrNull != null;
    final links = ref.watch(orgLinksProvider).valueOrNull;
    final c = AppColors.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Organisations'),
        leading: BackButton(onPressed: () => context.canPop() ? context.pop() : context.go('/settings')),
        bottom: _refreshing
            ? const PreferredSize(preferredSize: Size.fromHeight(2), child: LinearProgressIndicator(minHeight: 2))
            : null,
      ),
      body: !signedIn
          ? EmptyState(
              icon: Icons.groups_outlined,
              title: 'Send for your organisation',
              text: 'Sign in with Contacts++ to send your organisation\'s texts from this phone.',
              action: FilledButton.icon(
                onPressed: () => context.push('/settings/account'),
                icon: const Icon(Icons.login),
                label: const Text('Sign in'),
              ),
            )
          : links == null
              ? const Center(child: CircularProgressIndicator())
              : RefreshIndicator(
                  onRefresh: _refresh,
                  child: ListView(padding: pagePadding(context, extra: 24), children: [
                    if (_error != null)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: Text(_error!, style: TextStyle(color: c.dangerFg)),
                      ),
                    if (links.isEmpty)
                      const SizedBox(
                        height: 420,
                        child: EmptyState(
                          icon: Icons.groups_outlined,
                          title: 'No organisations',
                          text: 'When an owner or admin of your organisation picks this phone in Contacts++ '
                              '(Manage › Messaging), you can confirm here. Nothing is sent before you do.',
                        ),
                      ),
                    for (final l in links.where((l) => l.waiting)) _WaitingCard(link: l),
                    for (final l in links.where((l) => !l.waiting)) _LinkCard(link: l),
                  ]),
                ),
    );
  }
}

/// Shows a failure without its technical detail.
void _say(BuildContext context, Object e) => ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(content: Text(e is ContactsPlusException ? e.message : 'Something went wrong. Please try again.')));

String _simLabel(String? sim, List<SimSubscription> sims) {
  if (sim == null) return 'Your usual SIM';
  final slot = int.tryParse(sim);
  final sub = sims.where((s) => s.slotIndex == (slot ?? 0) - 1).firstOrNull;
  return sub == null ? 'SIM $sim' : simName(sub);
}

/// SIM choices: each SIM in the phone, or the phone's usual one when it can't say.
class _SimPicker extends ConsumerWidget {
  const _SimPicker({required this.value, required this.onChanged});
  final String? value;
  final ValueChanged<String?>? onChanged;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sims = ref.watch(_simsProvider).valueOrNull ?? const <SimSubscription>[];
    final slots = [
      for (final s in [...sims]..sort((a, b) => a.slotIndex.compareTo(b.slotIndex))) '${s.slotIndex + 1}'
    ];
    final items = <String?>[if (slots.isEmpty) null, ...slots, if (value != null && !slots.contains(value)) value];
    return DropdownButtonFormField<String?>(
      // Keyed by value: a refreshed link rebuilds it with the new choice.
      key: ValueKey('sim-$value-${items.length}'),
      initialValue: items.contains(value) ? value : items.first,
      decoration: const InputDecoration(labelText: 'Send from', prefixIcon: Icon(Icons.sim_card_outlined)),
      items: [for (final i in items) DropdownMenuItem(value: i, child: Text(_simLabel(i, sims)))],
      onChanged: onChanged,
    );
  }
}

class _WaitingCard extends ConsumerStatefulWidget {
  const _WaitingCard({required this.link});
  final OrgLink link;

  @override
  ConsumerState<_WaitingCard> createState() => _WaitingCardState();
}

class _WaitingCardState extends ConsumerState<_WaitingCard> {
  final _limit = TextEditingController(text: '200');
  String? _sim;
  bool _simChosen = false;
  bool _busy = false;

  @override
  void dispose() {
    _limit.dispose();
    super.dispose();
  }

  int? get _limitValue {
    final v = int.tryParse(_limit.text.trim());
    return v != null && v >= 1 && v <= 5000 ? v : null;
  }

  Future<void> _confirm() async {
    final limit = _limitValue;
    if (limit == null) return;
    final sims = ref.read(_simsProvider).valueOrNull ?? const [];
    final sim = _simChosen
        ? _sim
        : (sims.isEmpty ? null : '${(sims.map((s) => s.slotIndex).reduce((a, b) => a < b ? a : b)) + 1}');
    setState(() => _busy = true);
    try {
      await ref.read(organizationLinksProvider).confirm(widget.link, sim: sim, dailyLimit: limit);
      ref.read(orgVersionProvider.notifier).state++;
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('This phone now sends ${widget.link.organizationName}\'s texts.')));
      }
    } catch (e) {
      if (mounted) _say(context, e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = widget.link;
    final c = AppColors.of(context);
    final sims = ref.watch(_simsProvider).valueOrNull ?? const <SimSubscription>[];
    final shown = _simChosen
        ? _sim
        : (sims.isEmpty ? null : '${sims.map((s) => s.slotIndex).reduce((a, b) => a < b ? a : b) + 1}');
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Expanded(child: Text(l.organizationName, style: Theme.of(context).textTheme.titleMedium)),
            const StatusTag('Waiting for you', tone: Tone.warn),
          ]),
          const SizedBox(height: 8),
          Text(
            '${l.askedBy ?? 'An admin'} asked to send ${l.organizationName}\'s texts from this phone. '
            'They go without the Messages++ signature, within the daily limit you set. Nothing is sent before you confirm.',
            style: TextStyle(color: c.muted, height: 1.4),
          ),
          const SizedBox(height: 16),
          _SimPicker(
              value: shown,
              onChanged: _busy
                  ? null
                  : (v) => setState(() {
                        _sim = v;
                        _simChosen = true;
                      })),
          const SizedBox(height: 12),
          TextField(
            controller: _limit,
            enabled: !_busy,
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: InputDecoration(
              labelText: 'Texts a day, at most',
              prefixIcon: const Icon(Icons.speed_outlined),
              errorText: _limitValue == null ? 'From 1 to 5,000' : null,
            ),
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 16),
          Row(children: [
            TextButton(
              onPressed: _busy ? null : () => _unlink(context, ref, l, decline: true),
              child: const Text('Decline'),
            ),
            const Spacer(),
            FilledButton.icon(
              onPressed: _busy || _limitValue == null ? null : _confirm,
              icon: _busy
                  ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.check),
              label: const Text('Confirm'),
            ),
          ]),
        ]),
      ),
    );
  }
}

class _LinkCard extends ConsumerStatefulWidget {
  const _LinkCard({required this.link});
  final OrgLink link;

  @override
  ConsumerState<_LinkCard> createState() => _LinkCardState();
}

class _LinkCardState extends ConsumerState<_LinkCard> {
  bool _busy = false;
  OrgLink? _optimistic;

  OrgLink get _link => _optimistic ?? widget.link;

  @override
  void didUpdateWidget(covariant _LinkCard old) {
    super.didUpdateWidget(old);
    _optimistic = null;
  }

  /// Shows the change at once; undone if Contacts++ refuses it.
  Future<void> _change(OrgLink shown, Future<OrgLink> Function(OrganizationLinks links) save) async {
    setState(() {
      _busy = true;
      _optimistic = shown;
    });
    try {
      await save(ref.read(organizationLinksProvider));
    } catch (e) {
      if (mounted) {
        setState(() => _optimistic = null);
        _say(context, e);
      }
    } finally {
      ref.read(orgVersionProvider.notifier).state++;
      if (mounted) setState(() => _busy = false);
    }
  }

  OrgLink _with({bool? paused, bool? shareAll, int? dailyLimit, String? sim, bool simSet = false}) => OrgLink(
        id: _link.id,
        organizationId: _link.organizationId,
        organizationName: _link.organizationName,
        askedBy: _link.askedBy,
        sim: simSet ? sim : _link.sim,
        dailyLimit: dailyLimit ?? _link.dailyLimit,
        confirmed: true,
        paused: paused ?? _link.paused,
        shareAll: shareAll ?? _link.shareAll,
        sentToday: _link.sentToday,
      );

  Future<void> _editLimit() async {
    final controller = TextEditingController(text: '${_link.dailyLimit}');
    final value = await showDialog<int>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setState) {
        final v = int.tryParse(controller.text.trim());
        final ok = v != null && v >= 1 && v <= 5000;
        return AlertDialog(
          title: const Text('Daily limit'),
          content: TextField(
            controller: controller,
            autofocus: true,
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: InputDecoration(labelText: 'Texts a day, at most', errorText: ok ? null : 'From 1 to 5,000'),
            onChanged: (_) => setState(() {}),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
            FilledButton(onPressed: ok ? () => Navigator.pop(ctx, v) : null, child: const Text('Save')),
          ],
        );
      }),
    );
    controller.dispose();
    if (value == null || value == _link.dailyLimit) return;
    await _change(_with(dailyLimit: value), (links) => links.setDailyLimit(_link, value));
  }

  @override
  Widget build(BuildContext context) {
    final l = _link;
    final c = AppColors.of(context);
    final progress = l.dailyLimit <= 0 ? 0.0 : (l.sentToday / l.dailyLimit).clamp(0.0, 1.0);
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      clipBehavior: Clip.antiAlias,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Expanded(child: Text(l.organizationName, style: Theme.of(context).textTheme.titleMedium)),
              l.paused ? const StatusTag('Paused', tone: Tone.warn) : const StatusTag('Sending', tone: Tone.success),
            ]),
            const SizedBox(height: 12),
            Text('${l.sentToday} of ${l.dailyLimit} sent today', style: const TextStyle(fontWeight: FontWeight.w600)),
            const SizedBox(height: 6),
            ProgressLine(value: progress, tone: progress >= 1 ? Tone.warn : Tone.success),
            if (l.paused) ...[
              const SizedBox(height: 8),
              Text('Nothing goes from this phone for ${l.organizationName} while paused.',
                  style: TextStyle(color: c.muted)),
            ],
          ]),
        ),
        ListTile(
          leading: Icon(l.paused ? Icons.play_arrow : Icons.pause),
          title: Text(l.paused ? 'Resume' : 'Pause'),
          enabled: !_busy,
          onTap: () => _change(_with(paused: !l.paused), (links) => links.setPaused(l, !l.paused)),
        ),
        const Divider(height: 1),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: _SimPicker(
            value: l.sim,
            onChanged: _busy || l.sim == null && (ref.watch(_simsProvider).valueOrNull ?? const []).isEmpty
                ? null
                : (v) => v == l.sim ? null : _change(_with(sim: v, simSet: true), (links) => links.setSim(l, v)),
          ),
        ),
        ListTile(
          leading: const Icon(Icons.speed_outlined),
          title: const Text('Daily limit'),
          trailing: Row(mainAxisSize: MainAxisSize.min, children: [
            Text('${l.dailyLimit}', style: const TextStyle(fontWeight: FontWeight.w700)),
            const SizedBox(width: 4),
            Icon(Icons.chevron_right, color: c.muted),
          ]),
          enabled: !_busy,
          onTap: _editLimit,
        ),
        SwitchListTile(
          secondary: const Icon(Icons.forward_to_inbox_outlined),
          title: Text('This SIM is only for ${l.organizationName}'),
          subtitle: Text(l.shareAll
              ? 'Every text that arrives on it goes to ${l.organizationName}\'s shared inbox.'
              : 'Only replies from people ${l.organizationName} texted from this phone in the last 30 days are shared. '
                  'Everything else stays on your phone.'),
          value: l.shareAll,
          onChanged: _busy ? null : (v) => _change(_with(shareAll: v), (links) => links.setShareAll(l, v)),
        ),
        const Divider(height: 1),
        ListTile(
          leading: Icon(Icons.link_off, color: c.dangerFg),
          title: Text('Unlink', style: TextStyle(color: c.dangerFg)),
          enabled: !_busy,
          onTap: () => _unlink(context, ref, l),
        ),
      ]),
    );
  }
}

/// Asks first, then unlinks: the organisation's waiting texts never go from here.
Future<void> _unlink(BuildContext context, WidgetRef ref, OrgLink link, {bool decline = false}) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(decline ? 'Decline ${link.organizationName}?' : 'Unlink ${link.organizationName}?'),
      content: Text(decline
          ? 'This phone won\'t send ${link.organizationName}\'s texts. An admin can ask again.'
          : 'This phone stops sending ${link.organizationName}\'s texts, and texts still waiting here won\'t be sent. '
              'Its admins are told. An admin can ask again later.'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: Theme.of(ctx).colorScheme.error),
          onPressed: () => Navigator.pop(ctx, true),
          child: Text(decline ? 'Decline' : 'Unlink'),
        ),
      ],
    ),
  );
  if (ok != true) return;
  try {
    await ref.read(organizationLinksProvider).unlink(link);
    ref.read(orgVersionProvider.notifier).state++;
  } catch (e) {
    if (context.mounted) _say(context, e);
  }
}
