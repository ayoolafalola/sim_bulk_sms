import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../app/app_info.dart';
import '../../app/capability_providers.dart';
import '../../app/providers.dart';
import '../../app/sending_providers.dart';
import '../../app/settings_providers.dart';
import '../../app/theme.dart';
import '../../platform/contacts_plus/contacts_plus_api.dart';
import '../../platform/messages/messages_service.dart';
import '../../platform/sms/sms_capability_service.dart';
import '../account/account_controller.dart';
import '../account/profile_button.dart';
import '../campaigns/campaign_labels.dart';
import '../chats/chats_list.dart';
import '../chats/chats_providers.dart';
import '../chats/merged_inbox.dart';
import '../relay/relay_controller.dart';
import '../common/page_layout.dart';
import '../common/paged_list.dart';
import '../common/ui.dart';
import '../setup/setup_banner.dart';

/// Numbers our campaigns texted in the last 30 days (for the "Campaign replies" filter).
final _campaignNumbersProvider = FutureProvider<Set<String>>((ref) {
  ref.watch(dataVersionProvider);
  return ref.watch(campaignRepositoryProvider).recentlyTextedNumbers(DateTime.now().subtract(const Duration(days: 30)));
});

enum _Filter { all, unread, failed, campaign }

/// Which list the Messages tab shows.
enum _View { all, texts, chats }

/// The Messages tab (home).
///
/// Android, as the default messaging app: All (texts and Contacts++ chats
/// merged, one row per person), Texts, and Chats. Anywhere texts can't be
/// shown here (iPhone, or Android while another app handles texts) it is
/// Contacts++ chats only, never blank: signed out, it asks to sign in.
class MessagesScreen extends ConsumerStatefulWidget {
  const MessagesScreen({super.key});

  @override
  ConsumerState<MessagesScreen> createState() => _MessagesScreenState();
}

class _MessagesScreenState extends ConsumerState<MessagesScreen> {
  String _query = '';
  _Filter _filter = _Filter.all;
  _View _view = _View.all;
  Set<int>? _selected; // text thread ids; null = not selecting
  final _hiddenThreads = <int>{}; // deleted, Undo still possible
  List<int> _selectable = const []; // what Select all picks: the threads the list shows

  void _toggle(int threadId) => setState(() {
        final s = _selected ??= {};
        if (!s.remove(threadId)) s.add(threadId);
      });

  Future<void> _markSelectedRead(MessagesService svc, Set<int> ids) async {
    setState(() => _selected = null);
    for (final id in ids) {
      await svc.markRead(id);
    }
    ref.read(messagesVersionProvider.notifier).state++;
  }

  /// Hidden at once; deleted from the phone when the Undo snackbar closes.
  void _deleteSelected(MessagesService svc, Set<int> ids, {required bool hasChats}) {
    final version = ref.read(messagesVersionProvider.notifier);
    setState(() {
      _hiddenThreads.addAll(ids);
      _selected = null;
    });
    final n = ids.length;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(
          content: Text([
            n == 1 ? 'Conversation deleted' : '$n conversations deleted',
            if (hasChats) 'Chats stay in Contacts++.',
          ].join('. ')),
          action: SnackBarAction(label: 'Undo', onPressed: () {}),
        ))
        .closed
        .then((reason) async {
      if (reason != SnackBarClosedReason.action) {
        for (final id in ids) {
          await svc.deleteThread(id);
        }
        version.state++;
      }
      if (mounted) setState(() => _hiddenThreads.removeAll(ids));
    });
  }

  Widget _selectionBar(MessagesService svc, Set<int> selected, List<MergedEntry> merged) {
    final allSelected = _selectable.isNotEmpty && selected.containsAll(_selectable);
    final hasChats = merged.any((e) => e.chat != null && selected.contains(e.text?.threadId));
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
        child: Row(children: [
          Expanded(
            child: OutlinedButton(
              onPressed: () => setState(() => _selected = allSelected ? {} : {...selected, ..._selectable}),
              child: Text(allSelected ? 'Clear' : 'Select all', maxLines: 1),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: FilledButton.tonalIcon(
              onPressed: selected.isEmpty ? null : () => _markSelectedRead(svc, {...selected}),
              icon: const Icon(Icons.mark_chat_read_outlined),
              label: const Text('Read', maxLines: 1),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: FilledButton.icon(
              style: FilledButton.styleFrom(
                  backgroundColor: Theme.of(context).colorScheme.error,
                  foregroundColor: Theme.of(context).colorScheme.onError),
              onPressed: selected.isEmpty ? null : () => _deleteSelected(svc, {...selected}, hasChats: hasChats),
              icon: const Icon(Icons.delete_outline),
              label: const Text('Delete', maxLines: 1),
            ),
          ),
        ]),
      ),
    );
  }

  /// On phones that can't send texts themselves: a text from your
  /// Contacts++ number, or a Contacts++ chat.
  Future<void> _newSheet() async {
    final picked = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: const Icon(Icons.dialpad_outlined),
            title: const Text('Text from your Contacts++ number'),
            subtitle: const Text('To any phone, paid from your call credit'),
            onTap: () => Navigator.pop(ctx, '/messages/new'),
          ),
          ListTile(
            leading: const Icon(Icons.forum_outlined),
            title: const Text('Contacts++ chat'),
            subtitle: const Text('Free, with people on Contacts++'),
            onTap: () => Navigator.pop(ctx, '/messages/new-chat'),
          ),
        ]),
      ),
    );
    if (picked != null && mounted) context.push(picked);
  }

  @override
  Widget build(BuildContext context) {
    final svc = ref.watch(messagesServiceProvider);
    final isDefault = ref.watch(isDefaultSmsProvider).valueOrNull;
    final conversations = ref.watch(conversationsProvider);
    final setup = ref.watch(setupStatusProvider).valueOrNull;
    final accountState = ref.watch(accountProvider);
    final signedIn = accountState.valueOrNull != null;
    final unreadChats = ref.watch(unreadChatsProvider);
    // Texts live here only on Android while this is the default messaging app.
    final hasTexts = svc != null && isDefault == true;
    // Phones that can't read texts can still text from your Contacts++ number.
    final numberChats = (ref.watch(numberThreadsProvider).valueOrNull ?? const []).isNotEmpty;
    final canTextFromNumber = (ref.watch(numberTextingProvider).valueOrNull?.numbers ?? const []).any((n) => n.ready);
    final view = !hasTexts ? _View.chats : (signedIn ? _view : _View.texts);
    final searchable = hasTexts && view != _View.chats;
    final selected = searchable ? _selected : null;

    Widget body;
    if (svc != null && isDefault == null) {
      body = const Center(child: CircularProgressIndicator());
    } else if (view == _View.chats && !hasTexts && signedIn && numberChats) {
      // No texts to read here, but your Contacts++ number has conversations:
      // they share the list with your chats (one row per person).
      body = ref.watch(mergedInboxProvider).when(
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (e, _) => const ChatsList(),
            data: _mergedList,
          );
    } else if (view == _View.chats) {
      body = accountState.isLoading && !accountState.hasValue
          ? const Center(child: CircularProgressIndicator())
          : signedIn
              ? const ChatsList()
              : const _ChatsSignIn();
    } else if (view == _View.all) {
      body = ref.watch(mergedInboxProvider).when(
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (e, _) => const Center(child: Text('Could not read your messages.')),
            data: _mergedList,
          );
    } else {
      body = conversations.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => const Center(child: Text('Could not read your messages.')),
        data: (all) => _list(all),
      );
    }

    final unread = (conversations.valueOrNull ?? const <ConversationSummary>[]).fold<int>(0, (n, c) => n + c.unread);
    final failed = (conversations.valueOrNull ?? const <ConversationSummary>[])
        .where((c) => !_hiddenThreads.contains(c.threadId))
        .fold<int>(0, (n, c) => n + c.failed);
    final Widget? fab = selected != null
        ? null
        : hasTexts
            ? FloatingActionButton.extended(
                heroTag: 'fab-messages',
                onPressed: () => context.push(view == _View.chats ? '/messages/new-chat' : '/messages/new'),
                icon: const Icon(Icons.edit_outlined),
                label: Text(view == _View.chats ? 'New chat' : 'New message'),
              )
            : signedIn
                ? FloatingActionButton.extended(
                    heroTag: 'fab-messages',
                    onPressed: () => canTextFromNumber ? _newSheet() : context.push('/messages/new-chat'),
                    icon: const Icon(Icons.edit_outlined),
                    label: Text(canTextFromNumber ? 'New' : 'New chat'),
                  )
                : null;
    return PopScope(
      canPop: selected == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) setState(() => _selected = null);
      },
      child: Scaffold(
        floatingActionButton: fab,
        bottomNavigationBar: selected == null
            ? null
            : _selectionBar(svc!, selected, ref.watch(mergedInboxProvider).valueOrNull ?? const []),
        body: SafeArea(
          bottom: false,
          child: Column(children: [
            if (selected != null)
              TabTitle('${selected.length} selected',
                  trailing: IconButton(
                      tooltip: 'Done',
                      icon: const Icon(Icons.close),
                      onPressed: () => setState(() => _selected = null)))
            else
              TabTitle('Messages',
                  trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                    if (searchable)
                      IconButton(
                        tooltip: 'Select',
                        icon: const Icon(Icons.checklist),
                        onPressed: () => setState(() => _selected = {}),
                      ),
                    if (hasTexts && view != _View.chats && unread > 0)
                      IconButton(
                        tooltip: 'Mark all as read',
                        icon: const Icon(Icons.done_all),
                        onPressed: () async {
                          await svc.markAllRead();
                          ref.read(messagesVersionProvider.notifier).state++;
                        },
                      ),
                    const ProfileButton(),
                  ])),
            // Banners, switch, search and filters: never more than most of the
            // screen (small phones, large text); they scroll if they need to.
            LayoutBuilder(
              builder: (context, box) => ConstrainedBox(
                constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.5),
                child: SingleChildScrollView(
                  child: Column(children: [
                    if (setup != null && !setup.complete)
                      Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          child: SetupBanner(missing: setup.missingRequired)),
                    if (ref.watch(relayWaitingProvider).isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                        child: Material(
                          color: AppColors.of(context).infoBg,
                          borderRadius: BorderRadius.circular(16),
                          child: ListTile(
                            leading: Icon(Icons.laptop_outlined, color: AppColors.of(context).infoFg),
                            title: Text(
                                '${ref.watch(relayWaitingProvider).length == 1 ? 'A send' : '${ref.watch(relayWaitingProvider).length} sends'} from the web '
                                'need you to tap Send',
                                style: TextStyle(color: AppColors.of(context).infoFg, fontWeight: FontWeight.w700)),
                            trailing: FilledButton.tonalIcon(
                              onPressed: () {
                                final waiting = ref.read(relayWaitingProvider);
                                ref.read(relayWaitingProvider.notifier).state = waiting.skip(1).toList();
                                context.push('/campaigns/${waiting.first}');
                              },
                              icon: const Icon(Icons.send_outlined),
                              label: const Text('Open'),
                            ),
                          ),
                        ),
                      ),
                    // Android while another app handles texts: chats work here; offer the rest.
                    if (svc != null && isDefault == false) _MakeDefaultStrip(svc: svc),
                    if (hasTexts && signedIn)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                        child: SegmentedButton<_View>(
                          showSelectedIcon: false,
                          segments: [
                            const ButtonSegment(
                                value: _View.all, icon: Icon(Icons.all_inbox_outlined), label: Text('All')),
                            const ButtonSegment(
                                value: _View.texts, icon: Icon(Icons.sms_outlined), label: Text('Texts')),
                            ButtonSegment(
                                value: _View.chats,
                                icon: const Icon(Icons.forum_outlined),
                                label: Text(unreadChats > 0 ? 'Chats · $unreadChats' : 'Chats')),
                          ],
                          selected: {view},
                          onSelectionChanged: (v) => setState(() => _view = v.first),
                        ),
                      ),
                    if (searchable) ...[
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                        child: TextField(
                          decoration: const InputDecoration(
                              prefixIcon: Icon(Icons.search), hintText: 'Search messages and people'),
                          onChanged: (v) => setState(() => _query = v.trim().toLowerCase()),
                        ),
                      ),
                      SizedBox(
                        height: 44,
                        child: ListView(
                            scrollDirection: Axis.horizontal,
                            padding: const EdgeInsets.symmetric(horizontal: 16),
                            children: [
                              for (final (f, label) in [
                                (_Filter.all, 'All'),
                                (_Filter.unread, 'Unread'),
                                (_Filter.failed, failed > 0 ? 'Failed · $failed' : 'Failed'),
                                (_Filter.campaign, 'Campaign replies')
                              ])
                                Padding(
                                  padding: const EdgeInsets.only(right: 8),
                                  child: ChoiceChip(
                                    label: Text(label),
                                    selected: _filter == f,
                                    showCheckmark: false,
                                    onSelected: (_) => setState(() => _filter = f),
                                  ),
                                ),
                            ]),
                      ),
                      const SizedBox(height: 8),
                    ],
                  ]),
                ),
              ),
            ),
            Expanded(
              child: Material(
                color: AppColors.of(context).surface,
                clipBehavior: Clip.antiAlias,
                shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
                child: body,
              ),
            ),
          ]),
        ),
      ),
    );
  }

  bool _matchesQuery(String title, String snippet, List<String> addresses) {
    if (_query.isEmpty) return true;
    final digits = _query.replaceAll(RegExp(r'\D'), '');
    return title.toLowerCase().contains(_query) ||
        snippet.toLowerCase().contains(_query) ||
        (digits.isNotEmpty && addresses.any((a) => a.replaceAll(RegExp(r'\D'), '').contains(digits)));
  }

  /// All: texts and chats, one row per person.
  Widget _mergedList(List<MergedEntry> all) {
    final normalizer = ref.watch(phoneNormalizerProvider);
    final campaignNumbers = ref.watch(_campaignNumbersProvider).valueOrNull ?? const <String>{};
    bool fromCampaign(MergedEntry e) =>
        e.text?.addresses.any((a) => campaignNumbers.contains(normalizer.normalize(a).e164 ?? a)) ?? false;
    final shown = all.where((e) {
      if (e.chat == null && _hiddenThreads.contains(e.text?.threadId)) return false;
      if (_filter == _Filter.unread && e.unread == 0) return false;
      if (_filter == _Filter.failed && (e.text?.failed ?? 0) == 0) return false;
      if (_filter == _Filter.campaign && !fromCampaign(e)) return false;
      return _matchesQuery(e.title, e.snippet, e.text?.addresses ?? [if (e.number != null) e.number!.other]);
    }).toList();
    _selectable = [
      for (final e in shown)
        if (e.text != null && !_hiddenThreads.contains(e.text!.threadId)) e.text!.threadId
    ];
    if (shown.isEmpty) {
      return EmptyState(
        icon: Icons.chat_bubble_outline,
        title: all.isEmpty ? 'No conversations yet' : 'Nothing here',
        text: all.isEmpty
            ? 'Texts and Contacts++ chats you send and receive appear here.'
            : 'Try another filter or search.',
      );
    }
    return RefreshIndicator(
      onRefresh: () async {
        ref.read(messagesVersionProvider.notifier).state++;
        await ref.read(chatsProvider.notifier).refresh();
      },
      child: PagedListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: pagePadding(context, extra: fabClearance).copyWith(left: 0, right: 0, top: 6),
        itemCount: shown.length,
        itemBuilder: (context, i) {
          final e = shown[i];
          final threadId = _hiddenThreads.contains(e.text?.threadId) ? null : e.text?.threadId;
          return _MergedTile(
            e,
            selected: _selected == null ? null : (threadId != null && _selected!.contains(threadId)),
            onSelect: threadId == null ? null : () => _toggle(threadId),
          );
        },
      ),
    );
  }

  Widget _list(List<ConversationSummary> all) {
    final normalizer = ref.watch(phoneNormalizerProvider);
    final campaignNumbers = ref.watch(_campaignNumbersProvider).valueOrNull ?? const <String>{};
    bool fromCampaign(ConversationSummary c) =>
        c.addresses.any((a) => campaignNumbers.contains(normalizer.normalize(a).e164 ?? a));
    final shown = all.where((c) {
      if (_hiddenThreads.contains(c.threadId)) return false;
      if (_filter == _Filter.unread && c.unread == 0) return false;
      if (_filter == _Filter.failed && c.failed == 0) return false;
      if (_filter == _Filter.campaign && !fromCampaign(c)) return false;
      return _matchesQuery(c.title, c.snippet, c.addresses);
    }).toList();
    if (shown.isEmpty) {
      return EmptyState(
        icon: Icons.chat_bubble_outline,
        title: all.isEmpty ? 'No conversations yet' : 'Nothing here',
        text: all.isEmpty ? 'Texts you send and receive appear here.' : 'Try another filter or search.',
      );
    }
    _selectable = [for (final c in shown) c.threadId];
    return PagedListView(
      padding: pagePadding(context, extra: fabClearance).copyWith(left: 0, right: 0, top: 6),
      itemCount: shown.length,
      itemBuilder: (context, i) => ConversationTile(
        shown[i],
        selected: _selected?.contains(shown[i].threadId),
        onSelect: () => _toggle(shown[i].threadId),
      ),
    );
  }
}

class ConversationTile extends ConsumerWidget {
  const ConversationTile(this.c, {super.key, this.selected, this.onSelect});
  final ConversationSummary c;

  /// Null when not selecting; long-press (or Select) starts selecting.
  final bool? selected;
  final VoidCallback? onSelect;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final unread = c.unread > 0;
    final sentFrom = sentFromSim(c.sentBySubId, ref.watch(simsProvider).valueOrNull ?? const []);
    final muted = AppColors.of(context).muted;
    final on = selected;
    return InkWell(
      onTap: on != null ? onSelect : () => context.push('/messages/thread/${c.threadId}'),
      onLongPress: on != null ? null : onSelect,
      child: Ink(
        color: on == true ? Theme.of(context).colorScheme.primary.withValues(alpha: 0.08) : null,
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
        child: Row(children: [
          on != null ? _SelectBox(on, onSelect) : InitialsAvatar(c.title, size: 48),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Expanded(
                  child: Text(c.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 16, fontWeight: unread ? FontWeight.w800 : FontWeight.w600)),
                ),
                Text(formatWhen(c.date), style: TextStyle(fontSize: 12, color: muted)),
              ]),
              const SizedBox(height: 2),
              Row(children: [
                if (c.failed > 0) _FailedMark(c.failed),
                Expanded(
                  child: Text(c.snippet,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 14,
                          color: unread ? Theme.of(context).colorScheme.onSurface : muted,
                          fontWeight: unread ? FontWeight.w600 : FontWeight.w400)),
                ),
                if (unread)
                  Container(
                    margin: const EdgeInsets.only(left: 8),
                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                    decoration: BoxDecoration(
                        color: Theme.of(context).colorScheme.primary, borderRadius: BorderRadius.circular(999)),
                    child: Text('${c.unread}',
                        style: TextStyle(
                            color: Theme.of(context).colorScheme.onPrimary, fontSize: 12, fontWeight: FontWeight.w700)),
                  ),
              ]),
              if (sentFrom != null)
                Padding(
                  padding: const EdgeInsets.only(top: 3),
                  child: Row(children: [
                    Icon(Icons.sim_card_outlined, size: 13, color: muted),
                    const SizedBox(width: 4),
                    Flexible(
                      child: Text('Sent from $sentFrom',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, color: muted)),
                    ),
                  ]),
                ),
            ]),
          ),
        ]),
      ),
    );
  }
}

/// One person in All: their latest message, marked SMS or Chat, and both
/// unread counts together. Opens one timeline with texts and chats.
class _MergedTile extends ConsumerWidget {
  const _MergedTile(this.e, {this.selected, this.onSelect});
  final MergedEntry e;

  /// Null when not selecting. Chat-only rows can't be selected (their
  /// texts are what gets deleted), so they show a greyed box.
  final bool? selected;
  final VoidCallback? onSelect;

  void _open(BuildContext context) {
    final t = e.text, c = e.chat;
    if (t != null) {
      context.push(
          Uri(path: '/messages/thread/${t.threadId}', queryParameters: c == null ? null : {'chat': c.id}).toString());
    } else if (c != null && e.number != null) {
      // Their chat and their texts on your Contacts++ number, together.
      context.push(Uri(path: '/messages/compose', queryParameters: {'to': e.number!.other, 'chat': c.id}).toString());
    } else if (c != null) {
      context.push(Uri(path: '/messages/chat/${c.id}', queryParameters: {'title': c.title}).toString());
    } else {
      // Only texts on your Contacts++ number so far: the conversation with that number.
      context.push(Uri(path: '/messages/compose', queryParameters: {'to': e.number!.other}).toString());
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final unread = e.unread > 0;
    final sentFrom = e.latestSource == MessageSource.sms
        ? sentFromSim(e.text?.sentBySubId, ref.watch(simsProvider).valueOrNull ?? const [])
        : null;
    final muted = AppColors.of(context).muted;
    final scheme = Theme.of(context).colorScheme;
    final chat = e.latestSource == MessageSource.chat;
    final number = e.latestSource == MessageSource.number;
    final on = selected;
    return InkWell(
      onTap: on != null ? onSelect : () => _open(context),
      onLongPress: on != null ? null : onSelect,
      child: Ink(
        color: on == true ? scheme.primary.withValues(alpha: 0.08) : null,
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
        child: Row(children: [
          if (on != null)
            _SelectBox(on, onSelect)
          else
            Stack(clipBehavior: Clip.none, children: [
              InitialsAvatar(e.title, size: 48),
              if (e.chat != null)
                Positioned(
                  right: -2,
                  bottom: -2,
                  child: Container(
                    padding: const EdgeInsets.all(3),
                    decoration: BoxDecoration(
                        color: scheme.tertiary,
                        shape: BoxShape.circle,
                        border: Border.all(color: AppColors.of(context).surface, width: 2)),
                    child: Icon(Icons.forum, size: 11, color: scheme.onTertiary),
                  ),
                ),
            ]),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Expanded(
                  child: Text(e.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 16, fontWeight: unread ? FontWeight.w800 : FontWeight.w600)),
                ),
                Text(formatWhen(e.date), style: TextStyle(fontSize: 12, color: muted)),
              ]),
              const SizedBox(height: 2),
              Row(children: [
                Tooltip(
                  message: chat
                      ? 'Latest message: Contacts++ chat'
                      : number
                          ? 'Latest message: your Contacts++ number'
                          : 'Latest message: SMS',
                  child: Icon(
                      chat
                          ? Icons.forum_outlined
                          : number
                              ? Icons.dialpad_outlined
                              : Icons.sms_outlined,
                      size: 15,
                      color: chat
                          ? scheme.tertiary
                          : number
                              ? scheme.secondary
                              : muted),
                ),
                const SizedBox(width: 5),
                if ((e.text?.failed ?? 0) > 0) _FailedMark(e.text!.failed),
                Expanded(
                  child: Text(e.snippet,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 14,
                          color: unread ? scheme.onSurface : muted,
                          fontWeight: unread ? FontWeight.w600 : FontWeight.w400)),
                ),
                if (unread)
                  Container(
                    margin: const EdgeInsets.only(left: 8),
                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                    decoration: BoxDecoration(color: scheme.primary, borderRadius: BorderRadius.circular(999)),
                    child: Text('${e.unread}',
                        style: TextStyle(color: scheme.onPrimary, fontSize: 12, fontWeight: FontWeight.w700)),
                  ),
              ]),
              if (sentFrom != null)
                Padding(
                  padding: const EdgeInsets.only(top: 3),
                  child: Row(children: [
                    Icon(Icons.sim_card_outlined, size: 13, color: muted),
                    const SizedBox(width: 4),
                    Flexible(
                      child: Text('Sent from $sentFrom',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, color: muted)),
                    ),
                  ]),
                ),
            ]),
          ),
        ]),
      ),
    );
  }
}

/// Before a conversation's latest message: how many of its texts didn't go.
class _FailedMark extends StatelessWidget {
  const _FailedMark(this.count);
  final int count;

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.error;
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(Icons.error_outline, size: 15, color: color),
        const SizedBox(width: 3),
        Text(count == 1 ? 'Failed' : '$count failed',
            style: TextStyle(fontSize: 13, color: color, fontWeight: FontWeight.w700)),
      ]),
    );
  }
}

/// The tick in place of the avatar while selecting; greyed when it can't be picked.
class _SelectBox extends StatelessWidget {
  const _SelectBox(this.value, this.onChanged);
  final bool value;
  final VoidCallback? onChanged;

  @override
  Widget build(BuildContext context) => SizedBox.square(
        dimension: 48,
        child: Checkbox(value: value, onChanged: onChanged == null ? null : (_) => onChanged!()),
      );
}

/// Chats while signed out (iPhone; Android while another app handles texts):
/// one tap to sign in with Contacts++, then the chats appear here.
class _ChatsSignIn extends ConsumerStatefulWidget {
  const _ChatsSignIn();

  @override
  ConsumerState<_ChatsSignIn> createState() => _ChatsSignInState();
}

class _ChatsSignInState extends ConsumerState<_ChatsSignIn> {
  bool _opening = false;

  Future<void> _signIn() async {
    setState(() => _opening = true);
    try {
      await ref.read(accountProvider.notifier).signIn();
    } on ContactsPlusException catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.message)));
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  @override
  Widget build(BuildContext context) => EmptyState(
        icon: Icons.forum_outlined,
        title: 'Chat with your Contacts++ people',
        text: 'Sign in with Contacts++ to chat with anyone in your contacts who uses it, '
            'on every device they have. Your password and phonebook are never shared.',
        action: FilledButton.icon(
          onPressed: _opening ? null : _signIn,
          icon: _opening
              ? const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.login),
          label: Text(_opening ? 'Opening Contacts++…' : 'Sign in with Contacts++'),
        ),
      );
}

/// Android while another app handles texts: Messages++ shows chats like on
/// iPhone; becoming the default adds the phone's texts, merged.
class _MakeDefaultStrip extends ConsumerWidget {
  const _MakeDefaultStrip({required this.svc});
  final MessagesService svc;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = AppColors.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
      child: Material(
        color: c.infoBg,
        borderRadius: BorderRadius.circular(16),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Icon(Icons.sms_outlined, color: c.infoFg),
              const SizedBox(width: 12),
              Expanded(
                child: Text('Make $appName your default messaging app to see your texts here, merged with chats.',
                    style: TextStyle(color: c.infoFg, fontWeight: FontWeight.w600)),
              ),
            ]),
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: FilledButton.tonal(
                onPressed: () async {
                  // The card can be gone by the time Android's prompt closes.
                  final app = ProviderScope.containerOf(context, listen: false);
                  final ok = await svc.requestDefault();
                  if (!ok) await svc.openDefaultAppsSettings();
                  app.invalidate(capabilitiesProvider);
                  app.read(messagesVersionProvider.notifier).state++;
                },
                child: const Text('Make default'),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}
