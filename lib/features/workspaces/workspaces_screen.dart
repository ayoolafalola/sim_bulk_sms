import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/theme.dart';
import '../../platform/contacts_plus/contacts_plus_api.dart';
import '../campaigns/campaign_labels.dart';
import '../campaigns/message_counter.dart';
import '../common/page_layout.dart';
import '../common/ui.dart';
import '../organizations/organizations_controller.dart';
import 'workspace_api.dart';
import 'workspace_labels.dart';
import 'workspace_people.dart';
import 'workspace_store.dart';

/// The shared Messages++ workspaces (PRODUCT_SPEC §14.3.14): one
/// organisation at a time, switched at the top, never mixed with the
/// member's own Messages++ ("My Messages++" goes back to it).
class WorkspacesScreen extends ConsumerStatefulWidget {
  const WorkspacesScreen({super.key, this.organizationId});
  final String? organizationId;

  @override
  ConsumerState<WorkspacesScreen> createState() => _WorkspacesScreenState();
}

class _WorkspacesScreenState extends ConsumerState<WorkspacesScreen> {
  bool _syncing = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
  }

  @override
  void didUpdateWidget(covariant WorkspacesScreen old) {
    super.didUpdateWidget(old);
    if (old.organizationId != widget.organizationId) _sync();
  }

  Future<void> _sync() async {
    setState(() => _syncing = true);
    await ref.read(organizationsControllerProvider).syncWorkspaces(org: widget.organizationId);
    if (mounted) setState(() => _syncing = false);
  }

  /// Back to where the person came from. Opened straight from a link or a
  /// notification there is nothing behind it: Settings, where the area lives.
  void _close() => context.canPop() ? context.pop() : context.pushReplacement('/settings');

  @override
  Widget build(BuildContext context) {
    final list = ref.watch(workspacesProvider).valueOrNull;
    if (list == null) return const Scaffold(body: Center(child: CircularProgressIndicator()));
    final current = list.where((w) => w.id == widget.organizationId).firstOrNull ?? list.firstOrNull;
    if (current == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('Workspaces'), leading: CloseButton(onPressed: _close)),
        body: EmptyState(
          icon: Icons.workspaces_outline,
          title: _syncing ? 'Looking for workspaces…' : 'No shared workspaces',
          text: 'When your organisation turns on its shared Messages++ workspace, and your role lets you manage '
              'its messages, it shows here.',
        ),
      );
    }
    final tabs = <(String, IconData, Widget)>[
      if (current.canCampaign) ('Campaigns', Icons.campaign_outlined, _CampaignsTab(workspace: current)),
      if (current.canGroups) ('Groups', Icons.group_outlined, _GroupsTab(workspace: current)),
      if (current.canTemplates) ('Templates', Icons.text_snippet_outlined, _TemplatesTab(workspace: current)),
      if (current.canInbox) ('Inbox', Icons.inbox_outlined, _InboxTab(workspace: current)),
      ('Activity', Icons.history, _ActivityTab(workspace: current)),
      if (current.isAdmin) ('Settings', Icons.tune, _SettingsTab(workspace: current)),
    ];
    return DefaultTabController(
      key: ValueKey(current.id),
      length: tabs.length,
      child: Scaffold(
        appBar: AppBar(
          leading: CloseButton(onPressed: _close),
          titleSpacing: 0,
          title: _Switcher(current: current, all: list),
          bottom: current.enabled
              ? TabBar(isScrollable: true, tabAlignment: TabAlignment.start, tabs: [
                  for (final t in tabs)
                    Tab(
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        Icon(t.$2, size: 18),
                        const SizedBox(width: 6),
                        Text(t.$1),
                        if (t.$1 == 'Inbox' && current.unread > 0) ...[
                          const SizedBox(width: 6),
                          StatusTag('${current.unread}', tone: Tone.info),
                        ],
                      ]),
                    ),
                ])
              : null,
        ),
        body: Column(children: [
          if (_syncing) const LinearProgressIndicator(minHeight: 2),
          Expanded(
            child: current.enabled ? TabBarView(children: [for (final t in tabs) t.$3]) : _TurnOn(workspace: current),
          ),
        ]),
      ),
    );
  }
}

/// "My Messages++" or one organisation: a menu at the top, so the two never mix.
class _Switcher extends StatelessWidget {
  const _Switcher({required this.current, required this.all});
  final Workspace current;
  final List<Workspace> all;

  @override
  Widget build(BuildContext context) => PopupMenuButton<String>(
        tooltip: 'Switch workspace',
        // Switching replaces this workspace (back never walks through each one);
        // "My Messages++" leaves the area for where the person came from.
        onSelected: (id) {
          if (id == current.id) return;
          if (id != '') {
            context.pushReplacement('/messages/workspaces/$id');
          } else if (context.canPop()) {
            context.pop();
          } else {
            context.pushReplacement('/');
          }
        },
        itemBuilder: (_) => [
          const PopupMenuItem(
              value: '', child: ListTile(leading: Icon(Icons.person_outline), title: Text('My Messages++'))),
          const PopupMenuDivider(),
          for (final w in all)
            PopupMenuItem(
              value: w.id,
              child: ListTile(
                leading: Icon(w.id == current.id ? Icons.check : Icons.groups_outlined),
                title: Text(w.name),
                subtitle: Text(accessLabel(w.access)),
                trailing: w.unread > 0 ? StatusTag('${w.unread}', tone: Tone.info) : null,
              ),
            ),
        ],
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Flexible(child: Text(current.name, overflow: TextOverflow.ellipsis)),
          const Icon(Icons.arrow_drop_down),
        ]),
      );
}

/// An admin turns the workspace on (it needs Premium for the organisation).
class _TurnOn extends ConsumerStatefulWidget {
  const _TurnOn({required this.workspace});
  final Workspace workspace;

  @override
  ConsumerState<_TurnOn> createState() => _TurnOnState();
}

class _TurnOnState extends ConsumerState<_TurnOn> {
  bool _busy = false;
  String? _error;

  Future<void> _turnOn() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final w = await ref.read(workspaceTransportProvider).configure(widget.workspace.id, enabled: true);
      if (w != null) await ref.read(workspaceStoreProvider).upsertWorkspace(w);
      await ref.read(organizationsControllerProvider).syncWorkspaces(org: widget.workspace.id);
    } on ContactsPlusException catch (e) {
      _error = workspaceError(widget.workspace, e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final w = widget.workspace;
    return EmptyState(
      icon: Icons.workspaces_outline,
      title: 'Run ${w.name}\'s messages together',
      text: w.isAdmin
          ? 'Turn on the shared workspace so ${w.name}\'s managers share campaigns, groups, templates and replies.'
              '${_error == null ? '' : '\n\n$_error'}'
          : 'An admin of ${w.name} can turn on the shared workspace.',
      action: w.isAdmin
          ? FilledButton.icon(
              onPressed: _busy ? null : _turnOn,
              icon: _busy
                  ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.power_settings_new),
              label: const Text('Turn on'),
            )
          : null,
    );
  }
}

void _say(BuildContext context, Object e) => ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(content: Text(e is ContactsPlusException ? e.message : 'Something went wrong. Please try again.')));

/// Saves a change here at once, then sends it; a refusal is undone and said.
Future<void> saveAndSync(
    WidgetRef ref, BuildContext context, String org, Future<void> Function(WorkspaceStore) change) async {
  await change(ref.read(workspaceStoreProvider));
  ref.read(orgVersionProvider.notifier).state++;
  try {
    final refusal = await ref.read(workspaceSyncProvider).push(org);
    await ref.read(workspaceSyncProvider).sync(org);
    if (refusal != null && context.mounted) _say(context, ContactsPlusException(refusal));
  } on ContactsPlusException catch (e) {
    if (context.mounted) {
      _say(context,
          e.offline ? const ContactsPlusException('Saved on this phone. It goes up when you\'re back online.') : e);
    }
  } finally {
    ref.read(orgVersionProvider.notifier).state++;
  }
}

class _CampaignsTab extends ConsumerWidget {
  const _CampaignsTab({required this.workspace});
  final Workspace workspace;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final org = workspace.id;
    final plans = ref.watch(workspaceRecordsProvider((org: org, kind: 'campaign_plan'))).valueOrNull;
    final statuses = {
      for (final s in ref.watch(workspaceRecordsProvider((org: org, kind: 'campaign_status'))).valueOrNull ?? const [])
        s.key: s.data,
    };
    return Scaffold(
      floatingActionButton: FloatingActionButton.extended(
        heroTag: 'ws-campaign',
        onPressed: () => context.push('/messages/workspaces/$org/campaign/new'),
        icon: const Icon(Icons.add),
        label: const Text('New campaign'),
      ),
      body: RefreshIndicator(
        onRefresh: () => ref.read(organizationsControllerProvider).syncWorkspaces(org: org),
        child: plans == null
            ? const Center(child: CircularProgressIndicator())
            : plans.isEmpty
                ? const _PullableEmpty(EmptyState(
                    icon: Icons.campaign_outlined,
                    title: 'No campaigns yet',
                    text: 'Write a message once and send it to everyone, a unit, a membership type or chosen people.'))
                : ListView.separated(
                    physics: const AlwaysScrollableScrollPhysics(),
                    padding: pagePadding(context, extra: fabClearance),
                    itemCount: plans.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 8),
                    itemBuilder: (context, i) {
                      final p = plans[i];
                      final status = planStatus(p.data, statuses[p.key]);
                      return Card(
                        margin: EdgeInsets.zero,
                        child: ListTile(
                          title: Text(p.name.isEmpty ? 'Untitled campaign' : p.name),
                          subtitle: Text(
                              [
                                if ('${p.data['template'] ?? ''}'.isNotEmpty) '${p.data['template']}',
                                if (p.updatedBy != null) 'by ${p.updatedBy}',
                                if (p.error != null) p.error!,
                              ].join(' · '),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis),
                          trailing: StatusTag(p.pending ? 'Saving' : status.$1, tone: status.$2),
                          onTap: () => context.push('/messages/workspaces/$org/campaign/${p.key}'),
                        ),
                      );
                    },
                  ),
      ),
    );
  }
}

/// What [e] means for turning the workspace on, in plain words.
String workspaceError(Workspace w, ContactsPlusException e) => e.statusCode == 402
    ? '${w.name} needs Contacts++ Premium for the shared workspace. An owner can get it in Contacts++, then turn it on here.'
    : e.message;

/// Admins only: the workspace on or off, approval, and birthday wishes.
class _SettingsTab extends ConsumerStatefulWidget {
  const _SettingsTab({required this.workspace});
  final Workspace workspace;

  @override
  ConsumerState<_SettingsTab> createState() => _SettingsTabState();
}

class _SettingsTabState extends ConsumerState<_SettingsTab> {
  final _template = TextEditingController();
  bool _birthdaysOn = false, _loaded = false, _dirty = false, _busy = false;
  int _hour = 9;

  Workspace get _w => widget.workspace;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _template.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final b = await ref.read(workspaceStoreProvider).record(_w.id, 'setting', 'birthdays');
    if (!mounted) return;
    setState(() {
      _birthdaysOn = b?.data['enabled'] == true;
      _template.text = '${b?.data['template'] ?? ''}';
      _hour = ((b?.data['hour'] as num?)?.toInt() ?? 9).clamp(0, 23);
      _loaded = true;
    });
  }

  /// Shows the change at once; undone if Contacts++ refuses it.
  Future<void> _configure({bool? enabled, bool? approval}) async {
    final store = ref.read(workspaceStoreProvider);
    final before = _w;
    await store.upsertWorkspace(before.copyWith(enabled: enabled, approval: approval));
    ref.read(orgVersionProvider.notifier).state++;
    try {
      final saved = await ref.read(workspaceTransportProvider).configure(_w.id, enabled: enabled, approval: approval);
      if (saved != null) await store.upsertWorkspace(saved);
    } on ContactsPlusException catch (e) {
      await store.upsertWorkspace(before);
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(workspaceError(before, e))));
    } finally {
      ref.read(orgVersionProvider.notifier).state++;
    }
  }

  Future<void> _turnOff() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Turn off ${_w.name}\'s workspace?'),
        content: const Text('Managers can no longer run campaigns or answer replies here, and scheduled campaigns '
            'stop until it is on again. Nothing is deleted.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Theme.of(ctx).colorScheme.error),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Turn off'),
          ),
        ],
      ),
    );
    if (ok == true) await _configure(enabled: false);
  }

  Future<void> _saveBirthdays() async {
    if (_birthdaysOn && _template.text.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Write the birthday wish first.')));
      return;
    }
    setState(() => _busy = true);
    final data = {'enabled': _birthdaysOn, 'template': _template.text.trim(), 'hour': _hour};
    await saveAndSync(ref, context, _w.id, (s) => s.save(_w.id, 'setting', data, key: 'birthdays'));
    if (mounted) {
      setState(() {
        _busy = false;
        _dirty = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    if (!_loaded) return const Center(child: CircularProgressIndicator());
    return ListView(padding: pagePadding(context, extra: 24), children: [
      Card(
        margin: EdgeInsets.zero,
        child: Column(children: [
          SwitchListTile(
            secondary: const Icon(Icons.power_settings_new),
            title: const Text('Shared workspace'),
            subtitle: Text('${_w.name}\'s managers share campaigns, groups, templates and replies.'),
            value: _w.enabled,
            onChanged: (on) => on ? _configure(enabled: true) : _turnOff(),
          ),
          const Divider(height: 1),
          SwitchListTile(
            secondary: const Icon(Icons.verified_outlined),
            title: const Text('Approval'),
            subtitle: const Text('Campaigns started by someone who isn\'t an admin wait for an admin to approve them.'),
            value: _w.approval,
            onChanged: (on) => _configure(approval: on),
          ),
        ]),
      ),
      const SectionLabel('Birthday wishes'),
      Card(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(0, 4, 0, 12),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            SwitchListTile(
              secondary: const Icon(Icons.cake_outlined),
              title: const Text('Send birthday wishes'),
              subtitle: const Text('Members who share their birthday with the organisation get a text on the day.'),
              value: _birthdaysOn,
              onChanged: _busy
                  ? null
                  : (v) => setState(() {
                        _birthdaysOn = v;
                        _dirty = true;
                      }),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                TextField(
                  controller: _template,
                  enabled: !_busy,
                  minLines: 2,
                  maxLines: 6,
                  decoration: const InputDecoration(labelText: 'Message'),
                  onChanged: (_) => setState(() => _dirty = true),
                ),
                MessageCounter(
                  template: _template.text,
                  sample: sampleText(_template.text, _w.name),
                  onUsePlain: _busy
                      ? null
                      : (plain) => setState(() {
                            replaceKeepingCursor(_template, plain);
                            _dirty = true;
                          }),
                ),
                const SizedBox(height: 8),
                PlaceholderChips(controller: _template, onChanged: () => setState(() => _dirty = true)),
                const SizedBox(height: 12),
                DropdownButtonFormField<int>(
                  key: ValueKey('hour-$_hour'),
                  initialValue: _hour,
                  decoration: const InputDecoration(labelText: 'Sent at', prefixIcon: Icon(Icons.schedule)),
                  items: [
                    for (var h = 0; h < 24; h++)
                      DropdownMenuItem(value: h, child: Text('${h.toString().padLeft(2, '0')}:00')),
                  ],
                  onChanged: _busy
                      ? null
                      : (v) => setState(() {
                            _hour = v ?? 9;
                            _dirty = true;
                          }),
                ),
                const SizedBox(height: 4),
                Text('Sent at this hour, Lagos time (WAT).', style: TextStyle(color: c.muted, fontSize: 12)),
                const SizedBox(height: 12),
                Align(
                  alignment: Alignment.centerRight,
                  child: FilledButton(onPressed: _busy || !_dirty ? null : _saveBirthdays, child: const Text('Save')),
                ),
              ]),
            ),
          ]),
        ),
      ),
    ]);
  }
}

/// An empty tab that can still be pulled down to refresh.
class _PullableEmpty extends StatelessWidget {
  const _PullableEmpty(this.child);
  final Widget child;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, box) => ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          children: [SizedBox(height: box.maxHeight.isFinite ? box.maxHeight : 420, child: child)],
        ),
      );
}

/// Groups: named lists of people (by name, never number), for campaigns.
class _GroupsTab extends ConsumerWidget {
  const _GroupsTab({required this.workspace});
  final Workspace workspace;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final org = workspace.id;
    final groups = ref.watch(workspaceRecordsProvider((org: org, kind: 'group'))).valueOrNull;
    return Scaffold(
      floatingActionButton: FloatingActionButton.extended(
        heroTag: 'ws-group',
        onPressed: () => editGroup(context, ref, workspace, null),
        icon: const Icon(Icons.group_add_outlined),
        label: const Text('New group'),
      ),
      body: RefreshIndicator(
        onRefresh: () => ref.read(organizationsControllerProvider).syncWorkspaces(org: org),
        child: groups == null
            ? const Center(child: CircularProgressIndicator())
            : groups.isEmpty
                ? const _PullableEmpty(EmptyState(
                    icon: Icons.group_outlined,
                    title: 'No groups yet',
                    text: 'Put people together once (a committee, a class) and send them campaigns.'))
                : ListView.separated(
                    physics: const AlwaysScrollableScrollPhysics(),
                    padding: pagePadding(context, extra: fabClearance),
                    itemCount: groups.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (context, i) {
                      final g = groups[i];
                      final n = (g.data['members'] as List?)?.length ?? 0;
                      return ListTile(
                        leading: const Icon(Icons.group_outlined),
                        title: Text(g.name),
                        subtitle: Text([n == 1 ? '1 person' : '$n people', if (g.error != null) g.error!].join(' · ')),
                        trailing: g.pending ? const StatusTag('Saving') : const Icon(Icons.chevron_right),
                        onTap: () => editGroup(context, ref, workspace, g),
                      );
                    },
                  ),
      ),
    );
  }
}

class _TemplatesTab extends ConsumerWidget {
  const _TemplatesTab({required this.workspace});
  final Workspace workspace;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final org = workspace.id;
    final templates = ref.watch(workspaceRecordsProvider((org: org, kind: 'template'))).valueOrNull;
    return Scaffold(
      floatingActionButton: FloatingActionButton.extended(
        heroTag: 'ws-template',
        onPressed: () => editTemplate(context, ref, workspace, null),
        icon: const Icon(Icons.add),
        label: const Text('New template'),
      ),
      body: RefreshIndicator(
        onRefresh: () => ref.read(organizationsControllerProvider).syncWorkspaces(org: org),
        child: templates == null
            ? const Center(child: CircularProgressIndicator())
            : templates.isEmpty
                ? const _PullableEmpty(EmptyState(
                    icon: Icons.text_snippet_outlined,
                    title: 'No templates yet',
                    text: 'Save messages you send often, for every manager to use.'))
                : ListView.separated(
                    physics: const AlwaysScrollableScrollPhysics(),
                    padding: pagePadding(context, extra: fabClearance),
                    itemCount: templates.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (context, i) {
                      final t = templates[i];
                      return ListTile(
                        title: Text(t.name),
                        subtitle: Text([templateBody(t.data), if (t.error != null) t.error!].join(' · '),
                            maxLines: 2, overflow: TextOverflow.ellipsis),
                        trailing: t.pending ? const StatusTag('Saving') : const Icon(Icons.chevron_right),
                        onTap: () => editTemplate(context, ref, workspace, t),
                      );
                    },
                  ),
      ),
    );
  }
}

/// A template's name and message, edited in a sheet.
Future<void> editTemplate(BuildContext context, WidgetRef ref, Workspace workspace, WorkspaceRecord? t) async {
  final org = workspace.id;
  final name = TextEditingController(text: t?.name ?? '');
  final body = TextEditingController(text: t == null ? '' : templateBody(t.data));
  final result = await showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    builder: (ctx) => Padding(
      padding: EdgeInsets.fromLTRB(
          16, 8, 16, 16 + MediaQuery.viewInsetsOf(ctx).bottom + MediaQuery.viewPaddingOf(ctx).bottom),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Expanded(
              child: Text(t == null ? 'New template' : 'Edit template', style: Theme.of(ctx).textTheme.titleLarge)),
          IconButton(tooltip: 'Close', onPressed: () => Navigator.pop(ctx), icon: const Icon(Icons.close)),
        ]),
        TextField(controller: name, decoration: const InputDecoration(labelText: 'Name')),
        const SizedBox(height: 12),
        TextField(controller: body, minLines: 3, maxLines: 8, decoration: const InputDecoration(labelText: 'Message')),
        ValueListenableBuilder<TextEditingValue>(
          valueListenable: body,
          builder: (_, value, __) => MessageCounter(
            template: value.text,
            sample: sampleText(value.text, workspace.name),
            onUsePlain: (plain) => replaceKeepingCursor(body, plain),
          ),
        ),
        const SizedBox(height: 8),
        PlaceholderChips(controller: body),
        const SizedBox(height: 16),
        Row(children: [
          if (t != null)
            TextButton.icon(
              onPressed: () => Navigator.pop(ctx, 'delete'),
              icon: const Icon(Icons.delete_outline),
              label: const Text('Delete'),
            ),
          const Spacer(),
          FilledButton(onPressed: () => Navigator.pop(ctx, 'save'), child: const Text('Save')),
        ]),
      ]),
    ),
  );
  if (!context.mounted || result == null) return;
  if (result == 'delete') {
    await saveAndSync(ref, context, org, (s) => s.delete(org, 'template', t!.key));
  } else if (body.text.trim().isNotEmpty) {
    final title = name.text.trim().isEmpty ? body.text.trim().split('\n').first : name.text.trim();
    await saveAndSync(ref, context, org,
        (s) => s.save(org, 'template', {...?t?.data, 'name': title, 'body': body.text.trim()}, key: t?.key));
  }
}

class _InboxTab extends ConsumerStatefulWidget {
  const _InboxTab({required this.workspace});
  final Workspace workspace;

  @override
  ConsumerState<_InboxTab> createState() => _InboxTabState();
}

class _InboxTabState extends ConsumerState<_InboxTab> {
  List<Map<String, dynamic>>? _threads;
  String? _nextBefore, _error;
  bool _loading = false;

  String get _org => widget.workspace.id;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load({bool more = false}) async {
    if (!more) {
      // The stored first page first, then the server's.
      final cached = await ref.read(workspaceStoreProvider).cached(_org, 'inbox');
      if (cached != null && mounted && _threads == null) {
        setState(() => _threads = [for (final t in (cached['threads'] as List? ?? const []).cast<Map>()) t.cast()]);
      }
    }
    if (_loading) return;
    setState(() => _loading = true);
    try {
      final page = await ref.read(workspaceTransportProvider).inbox(_org, before: more ? _nextBefore : null);
      final rows = [for (final t in (page['threads'] as List? ?? const []).cast<Map>()) t.cast<String, dynamic>()];
      if (!more) await ref.read(workspaceStoreProvider).cache(_org, 'inbox', page);
      if (mounted) {
        setState(() {
          _threads = more ? [...?_threads, ...rows] : rows;
          _nextBefore = page['next_before'] as String?;
          _error = null;
        });
      }
    } on ContactsPlusException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final threads = _threads;
    final c = AppColors.of(context);
    if (threads == null) {
      return _error != null
          ? Center(child: Padding(padding: const EdgeInsets.all(24), child: Text(_error!)))
          : const Center(child: CircularProgressIndicator());
    }
    if (threads.isEmpty) {
      return RefreshIndicator(
        onRefresh: _load,
        child: ListView(children: const [
          SizedBox(
            height: 420,
            child: EmptyState(
                icon: Icons.inbox_outlined,
                title: 'No replies yet',
                text: 'Replies to your organisation\'s texts show here, from the phones linked to it.'),
          ),
        ]),
      );
    }
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView.separated(
        padding: pagePadding(context),
        itemCount: threads.length + (_nextBefore != null || _error != null ? 1 : 0),
        separatorBuilder: (_, __) => const Divider(height: 1),
        itemBuilder: (context, i) {
          if (i == threads.length) {
            return _error != null
                ? ListTile(
                    title: Text(_error!, style: TextStyle(color: c.dangerFg)),
                    trailing: const Icon(Icons.refresh),
                    onTap: _load)
                : Center(
                    child: TextButton(
                        onPressed: _loading ? null : () => _load(more: true), child: const Text('Show older')));
          }
          final t = threads[i];
          final unread = (t['unread'] as num?)?.toInt() ?? 0;
          final at = serverTime(t['last_at']);
          final title = threadTitle(t);
          return ListTile(
            leading: InitialsAvatar(title),
            title: Text(title, style: TextStyle(fontWeight: unread > 0 ? FontWeight.w800 : FontWeight.w600)),
            subtitle: Text('${t['last_direction'] == 'out' ? 'You: ' : ''}${t['last'] ?? ''}',
                maxLines: 1, overflow: TextOverflow.ellipsis),
            trailing: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  if (at != null) Text(formatWhen(at), style: TextStyle(fontSize: 12, color: c.muted)),
                  if (unread > 0) ...[const SizedBox(height: 4), StatusTag('$unread', tone: Tone.info)],
                ]),
            onTap: () async {
              await context.push('/messages/workspaces/$_org/inbox/${t['id']}');
              _load();
            },
          );
        },
      ),
    );
  }
}

class _ActivityTab extends ConsumerStatefulWidget {
  const _ActivityTab({required this.workspace});
  final Workspace workspace;

  @override
  ConsumerState<_ActivityTab> createState() => _ActivityTabState();
}

class _ActivityTabState extends ConsumerState<_ActivityTab> {
  List<Map<String, dynamic>>? _rows;
  String? _nextBefore, _error;
  bool _loading = false;

  String get _org => widget.workspace.id;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load({bool more = false}) async {
    if (!more) {
      final cached = await ref.read(workspaceStoreProvider).cached(_org, 'activity');
      if (cached != null && mounted && _rows == null) {
        setState(() => _rows = [for (final r in (cached['activity'] as List? ?? const []).cast<Map>()) r.cast()]);
      }
    }
    if (_loading) return;
    setState(() => _loading = true);
    try {
      final page = await ref.read(workspaceTransportProvider).activity(_org, before: more ? _nextBefore : null);
      final rows = [for (final r in (page['activity'] as List? ?? const []).cast<Map>()) r.cast<String, dynamic>()];
      if (!more) await ref.read(workspaceStoreProvider).cache(_org, 'activity', page);
      if (mounted) {
        setState(() {
          _rows = more ? [...?_rows, ...rows] : rows;
          _nextBefore = page['next_before'] as String?;
          _error = null;
        });
      }
    } on ContactsPlusException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final rows = _rows;
    final c = AppColors.of(context);
    if (rows == null) {
      return _error != null
          ? Center(child: Padding(padding: const EdgeInsets.all(24), child: Text(_error!)))
          : const Center(child: CircularProgressIndicator());
    }
    return RefreshIndicator(
      onRefresh: _load,
      child: rows.isEmpty
          ? ListView(children: const [
              SizedBox(
                  height: 420,
                  child: EmptyState(
                      icon: Icons.history, title: 'Nothing yet', text: 'Who wrote or changed what shows here.')),
            ])
          : ListView.separated(
              padding: pagePadding(context),
              itemCount: rows.length + (_nextBefore != null ? 1 : 0),
              separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (context, i) {
                if (i == rows.length) {
                  return Center(
                      child: TextButton(
                          onPressed: _loading ? null : () => _load(more: true), child: const Text('Show older')));
                }
                final r = rows[i];
                final at = serverTime(r['at']);
                return ListTile(
                  leading: Icon(activityIcon('${r['kind']}')),
                  title: Text(activityText(r)),
                  subtitle: at == null ? null : Text(formatWhen(at), style: TextStyle(color: c.muted)),
                );
              },
            ),
    );
  }
}
