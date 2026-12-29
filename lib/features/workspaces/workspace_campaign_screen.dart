import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/theme.dart';
import '../../platform/contacts_plus/contacts_plus_api.dart';
import '../../platform/device_time_zone.dart';
import '../campaigns/message_counter.dart';
import '../common/page_layout.dart';
import '../common/ui.dart';
import '../organizations/organizations_controller.dart';
import 'workspace_api.dart';
import 'workspace_labels.dart';
import 'workspace_people.dart';
import 'workspace_store.dart';

/// A shared campaign: its message, who it's for, when it goes, and how it
/// went. [planKey] null: a new one.
class WorkspaceCampaignScreen extends ConsumerStatefulWidget {
  const WorkspaceCampaignScreen({super.key, required this.organizationId, this.planKey});
  final String organizationId;
  final String? planKey;

  @override
  ConsumerState<WorkspaceCampaignScreen> createState() => _WorkspaceCampaignScreenState();
}

class _WorkspaceCampaignScreenState extends ConsumerState<WorkspaceCampaignScreen> {
  final _name = TextEditingController();
  final _template = TextEditingController();
  String? _key;
  String _channel = 'sms';
  bool _everyone = false, _enabled = false, _loaded = false, _busy = false, _dirty = false;
  PickedPeople _picked = const PickedPeople();
  Map<String, String> _groups = {};
  Map<String, dynamic>? _schedule;
  Map<String, dynamic> _data = {};
  ({int members, int list})? _count;
  String? _countError;
  Timer? _countDebounce;

  String get _org => widget.organizationId;

  @override
  void initState() {
    super.initState();
    _key = widget.planKey;
    _load();
  }

  @override
  void dispose() {
    _countDebounce?.cancel();
    _name.dispose();
    _template.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final rec = _key == null ? null : await ref.read(workspaceStoreProvider).record(_org, 'campaign_plan', _key!);
    final d = rec?.data ?? const <String, dynamic>{};
    final a = (d['audience'] as Map?)?.cast<String, dynamic>() ?? const {};
    // `names` (people, units, types and groups) is the one key; older plans
    // from the website kept people's under `people_names`.
    final names = {
      ...((d['people_names'] as Map?) ?? const {}).map((k, v) => MapEntry('$k', '$v')),
      ...((d['names'] as Map?) ?? const {}).map((k, v) => MapEntry('$k', '$v')),
    };
    Map<String, String> ids(String field) =>
        {for (final id in (a[field] as List? ?? const [])) '$id': names['$id'] ?? 'Someone'};
    if (!mounted) return;
    setState(() {
      _data = d;
      _name.text = '${d['name'] ?? ''}';
      _template.text = '${d['template'] ?? ''}';
      _channel = '${d['channel'] ?? 'sms'}';
      _everyone = a['everyone'] == true;
      _picked = PickedPeople(people: ids('people'), units: ids('units'), types: ids('types'));
      _groups = ids('groups');
      _schedule = (d['schedule'] as Map?)?.cast<String, dynamic>();
      _enabled = d['enabled'] == true;
      _loaded = true;
    });
    _recount();
  }

  Map<String, dynamic> get _audience => {
        'everyone': _everyone,
        'units': _picked.units.keys.toList(),
        'types': _picked.types.keys.toList(),
        'groups': _groups.keys.toList(),
        'people': _picked.people.keys.toList(),
      };

  bool get _hasAudience =>
      _everyone ||
      _picked.units.isNotEmpty ||
      _picked.types.isNotEmpty ||
      _groups.isNotEmpty ||
      _picked.people.isNotEmpty;

  void _edited() => setState(() => _dirty = true);

  /// How many people it reaches, asked again shortly after each change.
  void _recount() {
    _countDebounce?.cancel();
    if (!_hasAudience) {
      setState(() {
        _count = (members: 0, list: 0);
        _countError = null;
      });
      return;
    }
    _countDebounce = Timer(const Duration(milliseconds: 400), () async {
      try {
        final n = await ref.read(workspaceTransportProvider).audienceCount(_org, _audience);
        if (mounted) {
          setState(() {
            _count = n;
            _countError = null;
          });
        }
      } on ContactsPlusException catch (e) {
        if (mounted) setState(() => _countError = e.offline ? 'Count shows when you\'re online.' : e.message);
      }
    });
  }

  Map<String, dynamic> _plan() => {
        ..._data,
        'name': _name.text.trim(),
        'template': _template.text.trim(),
        'channel': _channel,
        'audience': _audience,
        // Names to show the choices again (the server reads only the ids).
        'names': {..._picked.people, ..._picked.units, ..._picked.types, ..._groups},
        'schedule': _schedule,
        'enabled': _schedule != null && _enabled,
      }..remove('people_names'); // folded into `names`

  /// Saves here at once, then on the server. Returns false if it was refused.
  Future<bool> _save() async {
    final store = ref.read(workspaceStoreProvider);
    final sync = ref.read(workspaceSyncProvider);
    _key = await store.save(_org, 'campaign_plan', _plan(), key: _key);
    ref.read(orgVersionProvider.notifier).state++;
    try {
      final refusal = await sync.push(_org);
      if (refusal != null) throw ContactsPlusException(refusal);
      await sync.sync(_org);
      _dirty = false;
      await _load();
      return true;
    } finally {
      ref.read(orgVersionProvider.notifier).state++;
    }
  }

  Future<void> _run(Future<void> Function() action) async {
    setState(() => _busy = true);
    try {
      await action();
    } on ContactsPlusException catch (e) {
      if (mounted) {
        _say(e.offline ? 'Saved on this phone. It goes up when you\'re back online.' : e.message);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _say(String text) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

  Future<void> _sendNow() async {
    if (_template.text.trim().isEmpty || !_hasAudience) {
      _say('Write the message and choose who it\'s for first.');
      return;
    }
    final n = _count;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Send now?'),
        content: Text(n == null
            ? 'It goes to everyone you chose.'
            : 'It goes to ${n.members + n.list} ${n.members + n.list == 1 ? 'person' : 'people'}, by ${_channelLabel(_channel).toLowerCase()}.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Send')),
        ],
      ),
    );
    if (ok != true) return;
    await _run(() async {
      if (_dirty || _key == null) await _save();
      final result = await ref.read(workspaceTransportProvider).send(_org, _key!);
      await ref.read(workspaceSyncProvider).sync(_org);
      ref.read(orgVersionProvider.notifier).state++;
      await _load();
      if (!mounted) return;
      _say(result['awaiting_approval'] == true
          ? 'Waiting for an admin to approve it. It sends once they do.'
          : 'Sending to ${result['recipients'] ?? 'everyone you chose'}.');
    });
  }

  Future<void> _approve() => _run(() async {
        await ref.read(workspaceTransportProvider).approve(_org, _key!);
        await ref.read(workspaceSyncProvider).sync(_org);
        ref.read(orgVersionProvider.notifier).state++;
        await _load();
        if (mounted) _say('Approved.');
      });

  Future<void> _delete() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete this campaign?'),
        content: const Text('It is deleted for every manager. Texts already sent stay sent.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Delete')),
        ],
      ),
    );
    if (ok != true || _key == null) return;
    await ref.read(workspaceStoreProvider).delete(_org, 'campaign_plan', _key!);
    ref.read(orgVersionProvider.notifier).state++;
    unawaited(ref.read(workspaceSyncProvider).sync(_org).then((_) {}, onError: (_) {}));
    if (mounted) context.pop();
  }

  Future<void> _pickTemplate() async {
    final templates = await ref.read(workspaceStoreProvider).records(_org, 'template');
    if (!mounted) return;
    if (templates.isEmpty) {
      _say('No templates yet. Add them in Templates.');
      return;
    }
    final t = await showModalBottomSheet<WorkspaceRecord>(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView(shrinkWrap: true, children: [
          ListTile(
            title: Text('Use a template', style: Theme.of(ctx).textTheme.titleMedium),
            trailing: IconButton(tooltip: 'Close', icon: const Icon(Icons.close), onPressed: () => Navigator.pop(ctx)),
          ),
          for (final t in templates)
            ListTile(
              title: Text(t.name),
              subtitle: Text(templateBody(t.data), maxLines: 2, overflow: TextOverflow.ellipsis),
              onTap: () => Navigator.pop(ctx, t),
            ),
        ]),
      ),
    );
    if (t != null) {
      _template.text = templateBody(t.data);
      _edited();
    }
  }

  Future<void> _pickGroups(Workspace w) async {
    final groups = await ref.read(workspaceStoreProvider).records(_org, 'group');
    if (!mounted) return;
    final chosen = {..._groups};
    final ok = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setState) => SafeArea(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            ListTile(
              title: Text('Groups', style: Theme.of(ctx).textTheme.titleMedium),
              trailing: TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Done')),
            ),
            if (groups.isEmpty) const Padding(padding: EdgeInsets.all(24), child: Text('No groups yet.')),
            Flexible(
              child: ListView(shrinkWrap: true, children: [
                for (final g in groups)
                  CheckboxListTile(
                    value: chosen.containsKey(g.key),
                    title: Text(g.name),
                    onChanged: (on) => setState(() => on == true ? chosen[g.key] = g.name : chosen.remove(g.key)),
                  ),
              ]),
            ),
          ]),
        ),
      ),
    );
    if (ok == true) {
      setState(() => _groups = chosen);
      _edited();
      _recount();
    }
  }

  Future<void> _editSchedule() async {
    final s = await showModalBottomSheet<Map<String, dynamic>?>(
      context: context,
      isScrollControlled: true,
      builder: (_) => _ScheduleSheet(initial: _schedule),
    );
    if (s == null) return;
    setState(() {
      _schedule = s['kind'] == 'none' ? null : s;
      _enabled = _schedule != null;
    });
    _edited();
  }

  @override
  Widget build(BuildContext context) {
    final w = ref.watch(workspacesProvider).valueOrNull?.where((w) => w.id == _org).firstOrNull;
    final statusRec = _key == null
        ? null
        : ref
            .watch(workspaceRecordsProvider((org: _org, kind: 'campaign_status')))
            .valueOrNull
            ?.where((r) => r.key == _key)
            .firstOrNull;
    final status = statusRec?.data;
    final sending = status?['status'] == 'sending';
    final awaiting = _data['awaiting_approval'] == true;
    final c = AppColors.of(context);
    if (!_loaded || w == null) return const Scaffold(body: Center(child: CircularProgressIndicator()));
    final isLead = w.access == 'lead';
    final locked = sending || _busy;
    final n = _count;
    return PopScope(
      canPop: !_dirty,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        final leave = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Leave without saving?'),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Keep editing')),
              TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Leave')),
            ],
          ),
        );
        if (leave == true && context.mounted) {
          _dirty = false;
          context.pop();
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(_key == null ? 'New campaign' : (_name.text.isEmpty ? 'Campaign' : _name.text)),
          actions: [
            if (_key != null && !sending)
              PopupMenuButton<String>(
                tooltip: 'More',
                onSelected: (v) => v == 'delete' ? _delete() : null,
                itemBuilder: (_) => const [PopupMenuItem(value: 'delete', child: Text('Delete campaign'))],
              ),
          ],
        ),
        body: FormPage(
          action: Row(children: [
            Expanded(
              child: OutlinedButton(
                onPressed: locked || !_dirty
                    ? null
                    : () => _run(() async {
                          if (await _save()) _say('Saved.');
                        }),
                child: const Text('Save'),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: awaiting && w.isAdmin
                  ? FilledButton.icon(
                      onPressed: locked ? null : _approve,
                      icon: const Icon(Icons.verified_outlined),
                      label: const Text('Approve'))
                  : FilledButton.icon(
                      onPressed: locked || awaiting ? null : _sendNow,
                      icon: const Icon(Icons.send),
                      label: Text(awaiting ? 'Waiting for approval' : 'Send now'),
                    ),
            ),
          ]),
          children: [
            if (status != null || awaiting) ...[
              _StatusCard(org: _org, planKey: _key!, plan: _data, status: status),
              const SizedBox(height: 16),
            ],
            if (sending)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Text('This campaign is sending. It can be changed once it finishes.',
                    style: TextStyle(color: c.muted)),
              ),
            TextField(
              controller: _name,
              enabled: !locked,
              decoration: const InputDecoration(labelText: 'Campaign name'),
              onChanged: (_) => _edited(),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _template,
              enabled: !locked,
              minLines: 4,
              maxLines: 10,
              decoration: InputDecoration(
                labelText: 'Message',
                suffixIcon: IconButton(
                    tooltip: 'Use a template',
                    icon: const Icon(Icons.text_snippet_outlined),
                    onPressed: locked ? null : _pickTemplate),
              ),
              onChanged: (_) => _edited(),
            ),
            if (_channel != 'email')
              MessageCounter(
                template: _template.text,
                sample: sampleText(_template.text, w.name),
                onUsePlain: locked
                    ? null
                    : (plain) {
                        replaceKeepingCursor(_template, plain);
                        _edited();
                      },
              ),
            const SizedBox(height: 8),
            PlaceholderChips(controller: _template, onChanged: _edited),
            const SizedBox(height: 16),
            SegmentedButton<String>(
              segments: const [
                ButtonSegment(value: 'sms', label: Text('Text'), icon: Icon(Icons.sms_outlined)),
                ButtonSegment(value: 'email', label: Text('Email'), icon: Icon(Icons.mail_outline)),
                ButtonSegment(value: 'both', label: Text('Both')),
              ],
              selected: {_channel},
              onSelectionChanged: locked
                  ? null
                  : (v) => setState(() {
                        _channel = v.first;
                        _dirty = true;
                      }),
            ),
            const SectionLabel('Who it\'s for'),
            Card(
              margin: EdgeInsets.zero,
              child: Column(children: [
                if (!isLead)
                  SwitchListTile(
                    title: const Text('Everyone'),
                    subtitle: const Text('All members and everyone on the list'),
                    value: _everyone,
                    onChanged: locked
                        ? null
                        : (v) {
                            setState(() => _everyone = v);
                            _edited();
                            _recount();
                          },
                  ),
                ListTile(
                  leading: const Icon(Icons.person_add_alt),
                  title: Text(isLead ? 'Your units' : 'Units, membership types and people'),
                  subtitle: Text(_summary(), maxLines: 3, overflow: TextOverflow.ellipsis),
                  trailing: const Icon(Icons.chevron_right),
                  enabled: !locked && !_everyone,
                  onTap: () async {
                    final picked = await pickWorkspacePeople(context, w, initial: _picked, withGroups: true);
                    if (picked == null) return;
                    // Unit leads send to their units only (the server checks too).
                    setState(() => _picked = isLead ? PickedPeople(units: picked.units) : picked);
                    _edited();
                    _recount();
                  },
                ),
                if (!isLead)
                  ListTile(
                    leading: const Icon(Icons.group_outlined),
                    title: const Text('Groups'),
                    subtitle: Text(_groups.isEmpty ? 'None' : _groups.values.join(', ')),
                    trailing: const Icon(Icons.chevron_right),
                    enabled: !locked && !_everyone,
                    onTap: () => _pickGroups(w),
                  ),
                ListTile(
                  leading: const Icon(Icons.people_outline),
                  title: Text(n == null
                      ? 'Counting…'
                      : '${n.members + n.list} ${n.members + n.list == 1 ? 'person' : 'people'}'),
                  subtitle: Text(_countError ?? (n == null ? '' : '${n.members} members · ${n.list} on the list')),
                ),
              ]),
            ),
            const SectionLabel('When'),
            Card(
              margin: EdgeInsets.zero,
              child: Column(children: [
                ListTile(
                  leading: const Icon(Icons.schedule),
                  title: Text(_scheduleText(_schedule)),
                  subtitle: _schedule?['zone'] == null ? null : Text('${_schedule!['zone']} time'),
                  trailing: const Icon(Icons.chevron_right),
                  enabled: !locked,
                  onTap: _editSchedule,
                ),
                if (_schedule != null)
                  SwitchListTile(
                    title: const Text('Schedule on'),
                    subtitle: Text(w.approval && !w.isAdmin
                        ? 'An admin approves it before it runs.'
                        : 'Runs on the server; no phone needs to be on.'),
                    value: _enabled,
                    onChanged: locked
                        ? null
                        : (v) => setState(() {
                              _enabled = v;
                              _dirty = true;
                            }),
                  ),
              ]),
            ),
          ],
        ),
      ),
    );
  }

  String _summary() {
    final parts = [
      ..._picked.units.values,
      ..._picked.types.values,
      if (_picked.people.isNotEmpty)
        _picked.people.length == 1 ? _picked.people.values.first : '${_picked.people.length} people',
    ];
    return parts.isEmpty ? 'Choose' : parts.join(', ');
  }
}

String _channelLabel(String c) => switch (c) { 'email' => 'Email', 'both' => 'Text and email', _ => 'Text' };

const _days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];

String _hm(int minute) => '${(minute ~/ 60).toString().padLeft(2, '0')}:${(minute % 60).toString().padLeft(2, '0')}';

String _scheduleText(Map<String, dynamic>? s) {
  if (s == null) return 'Only when you send it';
  if (s['kind'] == 'once') {
    final at = serverTime(s['at']);
    return at == null ? 'Once' : 'Once, ${at.day}/${at.month}/${at.year} at ${_hm(at.hour * 60 + at.minute)}';
  }
  final days = [for (final d in (s['weekdays'] as List? ?? const [])) _days[((d as num).toInt() - 1).clamp(0, 6)]];
  final ends = s['ends_on'] == null ? '' : ', until ${s['ends_on']}';
  return 'Every ${days.join(', ')} at ${_hm((s['minute_of_day'] as num?)?.toInt() ?? 480)}$ends';
}

/// Once at a set time, or weekly on chosen days, or only when sent.
class _ScheduleSheet extends StatefulWidget {
  const _ScheduleSheet({this.initial});
  final Map<String, dynamic>? initial;

  @override
  State<_ScheduleSheet> createState() => _ScheduleSheetState();
}

class _ScheduleSheetState extends State<_ScheduleSheet> {
  late String _kind = '${widget.initial?['kind'] ?? 'none'}';
  late DateTime _at = serverTime(widget.initial?['at']) ?? DateTime.now().add(const Duration(hours: 1));
  late final Set<int> _weekdays = {
    for (final d in (widget.initial?['weekdays'] as List? ?? const [7])) (d as num).toInt()
  };
  late int _minute = (widget.initial?['minute_of_day'] as num?)?.toInt() ?? 480;
  late String? _endsOn = widget.initial?['ends_on'] as String?;

  /// Weekly times are in this phone's time zone, sent with the schedule (as
  /// the website does); one set elsewhere keeps its own until this phone's is known.
  late String? _zone = widget.initial?['zone'] as String?;

  @override
  void initState() {
    super.initState();
    deviceTimeZone().then((z) {
      if (z != null && mounted) setState(() => _zone = z);
    });
  }

  Future<void> _pickDateTime() async {
    final d = await showDatePicker(
        context: context,
        initialDate: _at,
        firstDate: DateTime.now(),
        lastDate: DateTime.now().add(const Duration(days: 365)));
    if (d == null || !mounted) return;
    final t = await showTimePicker(context: context, initialTime: TimeOfDay.fromDateTime(_at));
    if (t == null) return;
    setState(() => _at = DateTime(d.year, d.month, d.day, t.hour, t.minute));
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            Expanded(child: Text('When it goes', style: Theme.of(context).textTheme.titleLarge)),
            IconButton(tooltip: 'Close', onPressed: () => Navigator.pop(context), icon: const Icon(Icons.close)),
          ]),
          SegmentedButton<String>(
            segments: const [
              ButtonSegment(value: 'none', label: Text('When sent')),
              ButtonSegment(value: 'once', label: Text('Once')),
              ButtonSegment(value: 'weekly', label: Text('Weekly')),
            ],
            selected: {_kind},
            onSelectionChanged: (v) => setState(() => _kind = v.first),
          ),
          const SizedBox(height: 12),
          if (_kind == 'once')
            ListTile(
              leading: const Icon(Icons.event),
              title: Text('${_at.day}/${_at.month}/${_at.year} at ${_hm(_at.hour * 60 + _at.minute)}'),
              trailing: const Icon(Icons.edit_outlined),
              onTap: _pickDateTime,
            ),
          if (_kind == 'weekly') ...[
            Wrap(spacing: 6, children: [
              for (var i = 1; i <= 7; i++)
                FilterChip(
                  label: Text(_days[i - 1]),
                  selected: _weekdays.contains(i),
                  onSelected: (on) => setState(() => on ? _weekdays.add(i) : _weekdays.remove(i)),
                ),
            ]),
            ListTile(
              leading: const Icon(Icons.access_time),
              title: Text('At ${_hm(_minute)}'),
              subtitle: _zone == null ? null : Text('$_zone time'),
              trailing: const Icon(Icons.edit_outlined),
              onTap: () async {
                final t = await showTimePicker(
                    context: context, initialTime: TimeOfDay(hour: _minute ~/ 60, minute: _minute % 60));
                if (t != null) setState(() => _minute = t.hour * 60 + t.minute);
              },
            ),
            ListTile(
              leading: const Icon(Icons.event_busy_outlined),
              title: Text(_endsOn == null ? 'No end date' : 'Until $_endsOn'),
              trailing: _endsOn == null
                  ? const Icon(Icons.edit_outlined)
                  : IconButton(
                      tooltip: 'No end date',
                      icon: const Icon(Icons.close),
                      onPressed: () => setState(() => _endsOn = null)),
              onTap: () async {
                final d = await showDatePicker(
                    context: context,
                    firstDate: DateTime.now(),
                    lastDate: DateTime.now().add(const Duration(days: 730)));
                if (d != null) {
                  setState(() =>
                      _endsOn = '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}');
                }
              },
            ),
          ],
          const SizedBox(height: 12),
          FilledButton(
            onPressed: _kind == 'weekly' && _weekdays.isEmpty
                ? null
                : () => Navigator.pop(
                    context,
                    switch (_kind) {
                      'once' => {'kind': 'once', 'at': _at.toUtc().toIso8601String()},
                      'weekly' => {
                          'kind': 'weekly',
                          'weekdays': _weekdays.toList()..sort(),
                          'minute_of_day': _minute,
                          if (_endsOn != null) 'ends_on': _endsOn,
                          if (_zone != null) 'zone': _zone,
                        },
                      _ => {'kind': 'none'},
                    }),
            child: const Text('Done'),
          ),
        ]),
      ),
    );
  }
}

/// How the latest run went, the report, and Send again to those that failed.
class _StatusCard extends ConsumerStatefulWidget {
  const _StatusCard({required this.org, required this.planKey, required this.plan, this.status});
  final String org, planKey;
  final Map<String, dynamic> plan;
  final Map<String, dynamic>? status;

  @override
  ConsumerState<_StatusCard> createState() => _StatusCardState();
}

class _StatusCardState extends ConsumerState<_StatusCard> {
  Map<String, dynamic>? _report;
  bool _reportLoaded = false;
  bool _loading = false;
  String? _error;

  Future<void> _loadReport() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      _report = await ref.read(workspaceTransportProvider).report(widget.org, widget.planKey);
      _reportLoaded = true;
    } on ContactsPlusException catch (e) {
      _error = e.message;
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _retry() async {
    try {
      await ref.read(workspaceTransportProvider).retry(widget.org, widget.planKey);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Sending the failed ones again.')));
      }
      await _loadReport();
    } on ContactsPlusException catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.message)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.status;
    final (label, tone) = planStatus(widget.plan, s);
    final c = AppColors.of(context);
    int n(String k) => (s?[k] as num?)?.toInt() ?? 0;
    final failed = n('failed');
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Expanded(child: Text('Status', style: Theme.of(context).textTheme.titleMedium)),
            StatusTag(label, tone: tone),
          ]),
          if (widget.plan['awaiting_approval'] == true)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text('An admin needs to approve it before it goes.', style: TextStyle(color: c.muted)),
            ),
          if (s != null) ...[
            const SizedBox(height: 8),
            Text(
                [
                  if (s['by'] != null) 'Started by ${s['by']}',
                  if (n('recipients') > 0) '${n('recipients')} people',
                  if (s['status'] == 'done') '${n('sent')} sent',
                  if (failed > 0) '$failed failed',
                  if (n('held') > 0) '${n('held')} held',
                  if (n('opted_out') > 0) '${n('opted_out')} opted out',
                ].join(' · '),
                style: TextStyle(color: c.muted)),
            const SizedBox(height: 8),
            Row(children: [
              TextButton.icon(
                onPressed: _loading ? null : _loadReport,
                icon: _loading
                    ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.assessment_outlined),
                label: const Text('Report'),
              ),
              if (failed > 0)
                TextButton.icon(
                    onPressed: _retry, icon: const Icon(Icons.replay), label: const Text('Send failed again')),
            ]),
          ],
          if (_error != null) Text(_error!, style: TextStyle(color: c.dangerFg)),
          if (_reportLoaded)
            _report == null
                ? Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text('No report yet', style: TextStyle(color: c.muted)),
                  )
                : _ReportView(report: _report!),
        ]),
      ),
    );
  }
}

/// Texts and emails, one named row each.
class _ReportView extends StatelessWidget {
  const _ReportView({required this.report});
  final Map<String, dynamic> report;

  static const _texts = {
    'sent': 'Texts sent',
    'delivered': 'Texts delivered',
    'waiting': 'Texts waiting',
    'failed': 'Texts failed',
    'held': 'Texts held',
    'opted_out': 'Opted out',
    'cancelled': 'Texts cancelled',
  };
  static const _emails = {'sent': 'Emails sent', 'failed': 'Emails failed'};

  @override
  Widget build(BuildContext context) {
    int n(String section, String key) => ((report[section] as Map?)?[key] as num?)?.toInt() ?? 0;
    final rows = [
      for (final e in _texts.entries) (e.value, n('texts', e.key)),
      for (final e in _emails.entries) (e.value, n('emails', e.key)),
    ];
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(children: [
        for (final (label, count) in rows)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 3),
            child: Row(children: [
              Expanded(child: Text(label)),
              Text('$count', style: const TextStyle(fontWeight: FontWeight.w700)),
            ]),
          ),
      ]),
    );
  }
}
