import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../app/providers.dart';
import '../../domain/models/contact.dart';
import '../contacts/contact_picker.dart';
import '../contacts/contact_sync_runner.dart';
import 'groups_screen.dart';
import '../common/page_layout.dart';
import '../common/paged_list.dart';
import '../common/ui.dart';

/// One group: its members, searchable. Add members from a searchable picker
/// (Select all, people already in shown ticked); long-press or Select to
/// pick several members and message them or remove them (with Undo).
class GroupDetailScreen extends ConsumerStatefulWidget {
  const GroupDetailScreen({super.key, required this.groupId});
  final int groupId;

  @override
  ConsumerState<GroupDetailScreen> createState() => _GroupDetailScreenState();
}

class _GroupDetailScreenState extends ConsumerState<GroupDetailScreen> {
  Set<int>? _selected; // null = not selecting
  final _hidden = <int>{}; // removed, Undo still possible
  String _query = '';

  int get groupId => widget.groupId;
  void _refresh() => ref.read(dataVersionProvider.notifier).state++;
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason> _snack(SnackBar s) =>
      ScaffoldMessenger.of(context).showSnackBar(s);

  Future<void> _addMembers(List<Contact> current) async {
    final all = await ref.read(allContactsProvider.future);
    if (!mounted) return;
    final picked = await pickContacts(context, all,
        alreadyIn: {for (final c in current) c.id!},
        title: 'Add to group',
        search: ref.read(contactRepositoryProvider).search);
    if (picked == null || picked.isEmpty) return;
    await ref.read(groupRepositoryProvider).addContacts(groupId, picked);
    _refresh();
    if (mounted) {
      _snack(
          SnackBar(content: Text('Added ${picked.length} ${picked.length == 1 ? 'person' : 'people'} to the group.')));
    }
  }

  /// Hidden at once; really removed when the Undo snackbar closes.
  void _remove(Set<int> ids) {
    final repo = ref.read(groupRepositoryProvider);
    final version = ref.read(dataVersionProvider.notifier);
    setState(() {
      _hidden.addAll(ids);
      _selected = null;
    });
    final n = ids.length;
    _snack(SnackBar(
      content: Text('Removed $n ${n == 1 ? 'person' : 'people'} from the group'),
      action: SnackBarAction(label: 'Undo', onPressed: () {}),
    )).closed.then((reason) async {
      if (reason != SnackBarClosedReason.action) {
        for (final id in ids) {
          await repo.removeContact(groupId, id);
        }
        version.state++;
      }
      if (mounted) setState(() => _hidden.removeAll(ids));
    });
  }

  void _message(Set<int> ids) =>
      context.push(Uri(path: '/campaigns/new', queryParameters: {'contacts': ids.join(',')}).toString());

  void _toggle(int id) => setState(() {
        final s = _selected!;
        if (!s.remove(id)) s.add(id);
      });

  @override
  Widget build(BuildContext context) {
    final groups = ref.watch(groupsProvider).valueOrNull;
    final group = groups?.where((g) => g.id == groupId).firstOrNull;
    final members = ref.watch(groupMembersProvider(groupId));
    final repo = ref.read(groupRepositoryProvider);
    // With phone contacts synced, everyone is already here: "Add members" covers it.
    final syncOn = ref.watch(contactsSyncModeProvider).valueOrNull == true;
    final all = [
      for (final c in members.valueOrNull ?? const <Contact>[])
        if (!_hidden.contains(c.id)) c
    ];
    final shown = all.where((c) => contactMatches(c, _query)).toList();
    final selected = _selected;
    final shownIds = {for (final c in shown) c.id!};
    final allSelected = selected != null && shownIds.isNotEmpty && selected.containsAll(shownIds);

    return PopScope(
      canPop: selected == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) setState(() => _selected = null);
      },
      child: Scaffold(
        appBar: selected != null
            ? AppBar(
                leading: IconButton(
                    tooltip: 'Done', icon: const Icon(Icons.close), onPressed: () => setState(() => _selected = null)),
                title: Text('${selected.length} selected'),
              )
            : AppBar(title: Text(group?.name ?? 'Group'), actions: [
                if (all.isNotEmpty)
                  IconButton(
                      tooltip: 'Select',
                      icon: const Icon(Icons.checklist),
                      onPressed: () => setState(() => _selected = {})),
                if (!syncOn)
                  IconButton(
                    tooltip: 'Add from phone',
                    icon: const Icon(Icons.contact_phone_outlined),
                    onPressed: () => context.push('/contacts/import?group=$groupId'),
                  ),
                PopupMenuButton<String>(
                  tooltip: 'More',
                  onSelected: (v) async {
                    if (v == 'message') {
                      _message({for (final c in all) c.id!});
                    } else if (v == 'rename') {
                      final name = await askGroupName(context, initial: group?.name ?? '', title: 'Rename group');
                      if (name == null) return;
                      await repo.rename(groupId, name);
                      _refresh();
                    } else if (v == 'delete') {
                      final ok = await showDialog<bool>(
                        context: context,
                        builder: (ctx) => AlertDialog(
                          title: const Text('Delete group?'),
                          content: const Text(
                              'The contacts stay in your contact list. Existing campaigns are not affected.'),
                          actions: [
                            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
                            FilledButton.icon(
                                onPressed: () => Navigator.pop(ctx, true),
                                icon: const Icon(Icons.delete_outline),
                                label: const Text('Delete')),
                          ],
                        ),
                      );
                      if (ok != true) return;
                      await repo.delete(groupId);
                      _refresh();
                      if (context.mounted) context.go('/groups');
                    }
                  },
                  itemBuilder: (_) => [
                    if (all.isNotEmpty) const PopupMenuItem(value: 'message', child: Text('Message everyone')),
                    const PopupMenuItem(value: 'rename', child: Text('Rename')),
                    const PopupMenuItem(value: 'delete', child: Text('Delete group')),
                  ],
                ),
              ]),
        bottomNavigationBar: selected == null
            ? null
            : SafeArea(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                  child: Row(children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () => setState(() => _selected = allSelected ? {} : {...selected, ...shownIds}),
                        child: Text(allSelected ? 'Clear' : 'Select all'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: FilledButton.tonalIcon(
                        onPressed: selected.isEmpty ? null : () => _message(selected),
                        icon: const Icon(Icons.send_outlined),
                        label: const Text('Message'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    IconButton.filledTonal(
                      tooltip: 'Remove from group',
                      onPressed: selected.isEmpty ? null : () => _remove({...selected}),
                      icon: const Icon(Icons.group_remove_outlined),
                    ),
                  ]),
                ),
              ),
        floatingActionButton: selected != null
            ? null
            : FloatingActionButton.extended(
                onPressed: () => _addMembers(members.valueOrNull ?? const []),
                icon: const Icon(Icons.person_add),
                label: const Text('Add members'),
              ),
        body: members.when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (e, _) => const Center(child: Text('Could not load members.')),
          data: (_) => all.isEmpty
              ? EmptyState(
                  icon: Icons.groups_outlined,
                  title: 'No members yet',
                  text: 'Add people from your contacts to message them together.',
                  action: !syncOn
                      ? TextButton.icon(
                          onPressed: () => context.push('/contacts/import?group=$groupId'),
                          icon: const Icon(Icons.contact_phone_outlined),
                          label: const Text('Add from phone contacts'))
                      : null,
                )
              : Column(children: [
                  if (all.length > 6)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                      child: TextField(
                        decoration: InputDecoration(
                            prefixIcon: const Icon(Icons.search), hintText: 'Search ${all.length} members'),
                        onChanged: (v) => setState(() => _query = v),
                      ),
                    ),
                  Expanded(
                    child: shown.isEmpty
                        ? const EmptyState(
                            icon: Icons.search_off, title: 'No matches', text: 'Try a different name, number or email.')
                        : PagedListView(
                            itemCount: shown.length,
                            padding: pagePadding(context, extra: fabClearance).copyWith(left: 0, right: 0, top: 0),
                            itemBuilder: (context, i) {
                              final c = shown[i];
                              final on = selected?.contains(c.id);
                              return ListTile(
                                contentPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 2),
                                leading: on == null
                                    ? InitialsAvatar(c.name)
                                    : SizedBox(width: 44, child: Checkbox(value: on, onChanged: (_) => _toggle(c.id!))),
                                selected: on ?? false,
                                title: Text(c.name),
                                subtitle: Text(c.phoneNormalized ?? (c.phoneRaw.isEmpty ? c.email ?? '' : c.phoneRaw)),
                                onTap: on != null ? () => _toggle(c.id!) : null,
                                onLongPress: on != null ? null : () => setState(() => _selected = {c.id!}),
                                trailing: on != null
                                    ? null
                                    : IconButton(
                                        tooltip: 'Remove from group',
                                        icon: const Icon(Icons.remove_circle_outline),
                                        onPressed: () => _remove({c.id!}),
                                      ),
                              );
                            },
                          ),
                  ),
                ]),
        ),
      ),
    );
  }
}
