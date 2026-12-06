import 'package:flutter/material.dart';
import '../../app/theme.dart';
import '../../data/repositories/group_repository.dart';
import '../../domain/models/contact.dart';
import '../common/paged_list.dart';
import '../common/ui.dart';
import '../groups/groups_screen.dart';

/// True when [c] matches [query] on anything shown about them: name parts,
/// numbers (also typed without spaces or dashes), email, organisation, note.
bool contactMatches(Contact c, String query) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return true;
  final text = [
    c.name,
    c.givenName,
    c.familyName,
    c.email,
    c.organization,
    c.jobTitle,
    c.note,
    c.phoneRaw,
    c.phoneNormalized
  ].whereType<String>().join(' ').toLowerCase();
  if (text.contains(q)) return true;
  final digits = q.replaceAll(RegExp(r'\D'), '');
  if (digits.length < 3 || digits.length < q.replaceAll(RegExp(r'[\s()+.-]'), '').length) return false;
  return [c.phoneRaw, c.phoneNormalized ?? ''].any((p) => p.replaceAll(RegExp(r'\D'), '').contains(digits));
}

/// Pick several people: searchable, with Select all for what the search
/// shows. People already in ([alreadyIn]) are shown ticked and greyed out.
/// [search] (the contact list's own search) also matches their other
/// numbers and emails. Returns the chosen ids, or null if cancelled.
Future<Set<int>?> pickContacts(BuildContext context, List<Contact> all,
    {Set<int> alreadyIn = const {},
    Set<int> initial = const {},
    required String title,
    String doneLabel = 'Add',
    Future<List<Contact>> Function(String query)? search}) {
  return Navigator.of(context, rootNavigator: true).push<Set<int>>(MaterialPageRoute(
    fullscreenDialog: true,
    builder: (_) => _ContactPicker(
        all: all, alreadyIn: alreadyIn, initial: initial, title: title, doneLabel: doneLabel, search: search),
  ));
}

class _ContactPicker extends StatefulWidget {
  const _ContactPicker(
      {required this.all,
      required this.alreadyIn,
      required this.initial,
      required this.title,
      required this.doneLabel,
      this.search});
  final List<Contact> all;
  final Set<int> alreadyIn, initial;
  final String title, doneLabel;
  final Future<List<Contact>> Function(String query)? search;

  @override
  State<_ContactPicker> createState() => _ContactPickerState();
}

class _ContactPickerState extends State<_ContactPicker> {
  late final Set<int> _chosen = {...widget.initial}..removeAll(widget.alreadyIn);
  String _query = '';
  Set<int>? _deepMatches; // ids the full search found (other numbers and emails)

  Future<void> _onQuery(String v) async {
    setState(() => _query = v);
    final search = widget.search;
    if (search == null || v.trim().isEmpty) {
      setState(() => _deepMatches = null);
      return;
    }
    final found = await search(v);
    if (mounted && _query == v) setState(() => _deepMatches = {for (final c in found) c.id!});
  }

  @override
  Widget build(BuildContext context) {
    final shown =
        widget.all.where((c) => contactMatches(c, _query) || (_deepMatches?.contains(c.id) ?? false)).toList();
    final selectable = [
      for (final c in shown)
        if (!widget.alreadyIn.contains(c.id)) c.id!
    ];
    final allChosen = selectable.isNotEmpty && _chosen.containsAll(selectable);
    final muted = AppColors.of(context).muted;
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(tooltip: 'Cancel', icon: const Icon(Icons.close), onPressed: () => Navigator.pop(context)),
        title: Text(widget.title),
      ),
      body: Column(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
          child: TextField(
            autofocus: false,
            decoration: const InputDecoration(prefixIcon: Icon(Icons.search), hintText: 'Search name, number or email'),
            onChanged: _onQuery,
          ),
        ),
        Expanded(
          child: widget.all.isEmpty
              ? const EmptyState(
                  icon: Icons.people_outline, title: 'No contacts yet', text: 'Add people in Contacts first.')
              : shown.isEmpty
                  ? const EmptyState(
                      icon: Icons.search_off, title: 'No matches', text: 'Try a different name, number or email.')
                  : PagedListView(
                      itemCount: shown.length,
                      padding: EdgeInsets.only(bottom: 16 + MediaQuery.viewPaddingOf(context).bottom),
                      header: selectable.isEmpty
                          ? null
                          : CheckboxListTile(
                              value: allChosen,
                              title: Text(
                                  allChosen
                                      ? 'Clear selection'
                                      : _query.trim().isEmpty
                                          ? 'Select all (${selectable.length})'
                                          : 'Select all matches (${selectable.length})',
                                  style: const TextStyle(fontWeight: FontWeight.w700)),
                              onChanged: (_) => setState(
                                  () => allChosen ? _chosen.removeAll(selectable) : _chosen.addAll(selectable)),
                            ),
                      itemBuilder: (context, i) {
                        final c = shown[i];
                        final inAlready = widget.alreadyIn.contains(c.id);
                        final sub = [
                          if ((c.phoneNormalized ?? c.phoneRaw).isNotEmpty) c.phoneNormalized ?? c.phoneRaw,
                          if (c.email?.isNotEmpty ?? false) c.email!,
                          if (inAlready) 'Already in',
                        ].join(' · ');
                        return CheckboxListTile(
                          value: inAlready || _chosen.contains(c.id),
                          enabled: !inAlready,
                          secondary: Opacity(opacity: inAlready ? 0.5 : 1, child: InitialsAvatar(c.name, size: 40)),
                          title: Text(c.name, style: inAlready ? TextStyle(color: muted) : null),
                          subtitle: Text(sub, maxLines: 1, overflow: TextOverflow.ellipsis),
                          onChanged: (v) => setState(() => v == true ? _chosen.add(c.id!) : _chosen.remove(c.id)),
                        );
                      },
                    ),
        ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
            child: Row(children: [
              Expanded(
                child: OutlinedButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
              ),
              const SizedBox(width: 12),
              Expanded(
                flex: 2,
                child: FilledButton.icon(
                  onPressed: () => Navigator.pop(context, {..._chosen}),
                  icon: const Icon(Icons.check),
                  label: Text(_chosen.isEmpty ? widget.doneLabel : '${widget.doneLabel} (${_chosen.length})'),
                ),
              ),
            ]),
          ),
        ),
      ]),
    );
  }
}

/// Choose a group, searchable, with "New group" at the top. [create] makes a
/// new group from its name. Returns the group's id, or null if cancelled.
Future<int?> pickGroup(BuildContext context, List<GroupSummary> groups,
    {required Future<int> Function(String name) create, String title = 'Add to group'}) async {
  final picked = await Navigator.of(context, rootNavigator: true).push<int>(MaterialPageRoute(
    fullscreenDialog: true,
    builder: (_) => _GroupPicker(groups: groups, title: title),
  ));
  if (picked != -1 || !context.mounted) return picked;
  final name = await askGroupName(context, title: 'New group');
  return name == null ? null : create(name);
}

class _GroupPicker extends StatefulWidget {
  const _GroupPicker({required this.groups, required this.title});
  final List<GroupSummary> groups;
  final String title;

  @override
  State<_GroupPicker> createState() => _GroupPickerState();
}

class _GroupPickerState extends State<_GroupPicker> {
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final q = _query.trim().toLowerCase();
    final shown = widget.groups.where((g) => g.name.toLowerCase().contains(q)).toList();
    final muted = AppColors.of(context).muted;
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(tooltip: 'Cancel', icon: const Icon(Icons.close), onPressed: () => Navigator.pop(context)),
        title: Text(widget.title),
      ),
      body: Column(children: [
        if (widget.groups.length > 5)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: TextField(
              decoration: const InputDecoration(prefixIcon: Icon(Icons.search), hintText: 'Search groups'),
              onChanged: (v) => setState(() => _query = v),
            ),
          ),
        ListTile(
          leading: Icon(Icons.group_add_outlined, color: Theme.of(context).colorScheme.primary),
          title: const Text('New group', style: TextStyle(fontWeight: FontWeight.w700)),
          onTap: () => Navigator.pop(context, -1),
        ),
        const Divider(height: 1),
        Expanded(
          child: shown.isEmpty
              ? Center(
                  child: Text(widget.groups.isEmpty ? 'No groups yet.' : 'No groups match.',
                      style: TextStyle(color: muted)))
              : PagedListView(
                  itemCount: shown.length,
                  padding: EdgeInsets.only(bottom: 16 + MediaQuery.viewPaddingOf(context).bottom),
                  itemBuilder: (context, i) => ListTile(
                    leading: const Icon(Icons.groups_outlined),
                    title: Text(shown[i].name),
                    subtitle: Text('${shown[i].memberCount} ${shown[i].memberCount == 1 ? 'person' : 'people'}'),
                    onTap: () => Navigator.pop(context, shown[i].id),
                  ),
                ),
        ),
      ]),
    );
  }
}
