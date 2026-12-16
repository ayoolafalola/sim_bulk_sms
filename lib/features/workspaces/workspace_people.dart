import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/theme.dart';
import '../../platform/contacts_plus/contacts_plus_api.dart';
import '../common/ui.dart';
import '../organizations/organizations_controller.dart';
import 'workspace_api.dart';
import 'workspace_labels.dart';
import 'workspace_store.dart';
import 'workspaces_screen.dart' show saveAndSync;

/// Who was picked: ids with their names (never numbers).
class PickedPeople {
  const PickedPeople({this.people = const {}, this.units = const {}, this.types = const {}});
  final Map<String, String> people, units, types;
}

/// A searchable, paged picker of the organisation's people (members and
/// people on its list), with its units and membership types when
/// [withGroups]. Shows names and how each is reached, never numbers.
/// Already picked people are ticked.
Future<PickedPeople?> pickWorkspacePeople(BuildContext context, Workspace workspace,
        {required PickedPeople initial, bool withGroups = false, String title = 'Who it\'s for'}) =>
    Navigator.of(context).push<PickedPeople>(MaterialPageRoute(
      fullscreenDialog: true,
      builder: (_) => _PeoplePicker(workspace: workspace, initial: initial, withGroups: withGroups, title: title),
    ));

class _PeoplePicker extends ConsumerStatefulWidget {
  const _PeoplePicker({required this.workspace, required this.initial, required this.withGroups, required this.title});
  final Workspace workspace;
  final PickedPeople initial;
  final bool withGroups;
  final String title;

  @override
  ConsumerState<_PeoplePicker> createState() => _PeoplePickerState();
}

class _PeoplePickerState extends ConsumerState<_PeoplePicker> {
  late final _people = {...widget.initial.people};
  late final _units = {...widget.initial.units};
  late final _types = {...widget.initial.types};
  final _search = TextEditingController();
  final _scroll = ScrollController();
  final _found = <WorkspacePerson>[];
  List<WorkspaceOption> _unitOptions = const [], _typeOptions = const [];
  int? _next = 1;
  bool _loading = false;
  String? _error;
  Timer? _debounce;
  int _query = 0;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(() {
      if (_scroll.position.extentAfter < 400) _load();
    });
    _load();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _restart() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 250), () {
      setState(() {
        _found.clear();
        _next = 1;
        _query++;
      });
      _load();
    });
  }

  Future<void> _load() async {
    final page = _next;
    if (_loading || page == null) return;
    final query = _query;
    setState(() => _loading = true);
    try {
      final result =
          await ref.read(workspaceTransportProvider).people(widget.workspace.id, search: _search.text, page: page);
      if (!mounted || query != _query) return;
      setState(() {
        _found.addAll(result.people);
        _next = result.nextPage;
        if (page == 1) {
          _unitOptions = result.units;
          _typeOptions = result.types;
        }
        _error = null;
      });
    } on ContactsPlusException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final picked = _people.length + _units.length + _types.length;
    return Scaffold(
      appBar: AppBar(
        leading: const CloseButton(),
        title: Text(widget.title),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, PickedPeople(people: _people, units: _units, types: _types)),
            child: Text(picked == 0 ? 'Done' : 'Done ($picked)'),
          ),
        ],
      ),
      body: Column(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: TextField(
            controller: _search,
            autofocus: false,
            decoration: const InputDecoration(prefixIcon: Icon(Icons.search), hintText: 'Search by name'),
            onChanged: (_) => _restart(),
          ),
        ),
        if (widget.withGroups && _search.text.isEmpty && (_unitOptions.isNotEmpty || _typeOptions.isNotEmpty))
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              if (_unitOptions.isNotEmpty) ...[
                const SectionLabel('Units'),
                Wrap(spacing: 8, runSpacing: 4, children: [
                  for (final u in _unitOptions)
                    FilterChip(
                      label: Text(u.name),
                      selected: _units.containsKey(u.id),
                      onSelected: (on) => setState(() => on ? _units[u.id] = u.name : _units.remove(u.id)),
                    ),
                ]),
              ],
              if (_typeOptions.isNotEmpty) ...[
                const SectionLabel('Membership types'),
                Wrap(spacing: 8, runSpacing: 4, children: [
                  for (final t in _typeOptions)
                    FilterChip(
                      label: Text(t.name),
                      selected: _types.containsKey(t.id),
                      onSelected: (on) => setState(() => on ? _types[t.id] = t.name : _types.remove(t.id)),
                    ),
                ]),
              ],
              const SectionLabel('People'),
            ]),
          ),
        Expanded(
          child: ListView.builder(
            controller: _scroll,
            padding: EdgeInsets.only(bottom: 16 + MediaQuery.viewPaddingOf(context).bottom),
            itemCount: _found.length + 1,
            itemBuilder: (context, i) {
              if (i == _found.length) {
                if (_error != null) {
                  return ListTile(
                      title: Text(_error!, style: TextStyle(color: c.dangerFg)),
                      trailing: const Icon(Icons.refresh),
                      onTap: _load);
                }
                if (_loading) {
                  return const Padding(padding: EdgeInsets.all(16), child: Center(child: CircularProgressIndicator()));
                }
                return _found.isEmpty
                    ? Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text('No one found.', textAlign: TextAlign.center, style: TextStyle(color: c.muted)))
                    : const SizedBox.shrink();
              }
              final p = _found[i];
              return CheckboxListTile(
                value: _people.containsKey(p.id),
                secondary: InitialsAvatar(p.name, size: 36),
                title: Text(p.name),
                subtitle: Text([
                  p.member ? 'Member' : 'On the list',
                  reachLabel(p.channel),
                ].whereType<String>().join(' · ')),
                onChanged: (on) => setState(() => on == true ? _people[p.id] = p.name : _people.remove(p.id)),
              );
            },
          ),
        ),
      ]),
    );
  }
}

/// A workspace group: its name and people, edited in a full screen.
Future<void> editGroup(BuildContext context, WidgetRef ref, Workspace workspace, WorkspaceRecord? group) async {
  final org = workspace.id;
  final names = <String, String>{
    for (final e in ((group?.data['names'] as Map?) ?? const {}).entries) '${e.key}': '${e.value}',
  };
  final members = <String, String>{
    for (final id in (group?.data['members'] as List? ?? const [])) '$id': names['$id'] ?? 'Someone',
  };
  final name = TextEditingController(text: group?.name ?? '');
  final result = await Navigator.of(context).push<String>(MaterialPageRoute(
    fullscreenDialog: true,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setState) => Scaffold(
        appBar: AppBar(
          leading: const CloseButton(),
          title: Text(group == null ? 'New group' : 'Edit group'),
          actions: [TextButton(onPressed: () => Navigator.pop(ctx, 'save'), child: const Text('Save'))],
        ),
        body: ListView(padding: EdgeInsets.fromLTRB(16, 16, 16, 24 + MediaQuery.viewPaddingOf(ctx).bottom), children: [
          TextField(controller: name, decoration: const InputDecoration(labelText: 'Group name')),
          SectionLabel(members.length == 1 ? '1 person' : '${members.length} people',
              trailing: TextButton.icon(
                onPressed: () async {
                  final picked = await pickWorkspacePeople(ctx, workspace,
                      initial: PickedPeople(people: members), title: 'People in the group');
                  if (picked != null) {
                    setState(() => members
                      ..clear()
                      ..addAll(picked.people));
                  }
                },
                icon: const Icon(Icons.person_add_alt),
                label: const Text('Choose'),
              )),
          for (final e in members.entries)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: InitialsAvatar(e.value, size: 36),
              title: Text(e.value),
              trailing: IconButton(
                tooltip: 'Remove',
                icon: const Icon(Icons.close),
                onPressed: () => setState(() => members.remove(e.key)),
              ),
            ),
          if (group != null) ...[
            const SizedBox(height: 24),
            OutlinedButton.icon(
              onPressed: () => Navigator.pop(ctx, 'delete'),
              icon: const Icon(Icons.delete_outline),
              label: const Text('Delete group'),
            ),
          ],
        ]),
      ),
    ),
  ));
  if (!context.mounted || result == null) return;
  if (result == 'delete') {
    await saveAndSync(ref, context, org, (s) => s.delete(org, 'group', group!.key));
    return;
  }
  final title = name.text.trim();
  if (title.isEmpty) return;
  await saveAndSync(
      ref,
      context,
      org,
      (s) => s.save(
          org, 'group', {...?group?.data, 'name': title, 'members': members.keys.toList()..sort(), 'names': members},
          key: group?.key));
}
