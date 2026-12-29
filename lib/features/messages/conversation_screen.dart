import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../app/providers.dart';
import '../../app/settings_providers.dart';
import '../../domain/models/contact.dart';
import '../../platform/sms/sms_capability_service.dart';
import '../../app/sending_providers.dart';
import '../../app/theme.dart';
import '../../platform/contacts_plus/contacts_chat_service.dart';
import '../../platform/contacts_plus/contacts_number_service.dart';
import '../../platform/contacts_plus/contacts_plus_api.dart';
import '../../platform/messages/messages_service.dart';
import '../common/linkified_text.dart';
import '../contacts/contact_picker.dart';
import '../common/ui.dart';
import '../account/account_controller.dart';
import '../campaigns/message_counter.dart';
import '../chats/chat_feed.dart';
import '../chats/chats_providers.dart';
import '../chats/merged_inbox.dart';
import '../chats/on_contacts_banner.dart';
import '../numbers/number_ui.dart';

/// Which campaign sent each of these stored texts ("1,2,3" → labels).
final _labelsProvider = FutureProvider.family<Map<int, ({int campaignId, String name})>, String>((ref, key) {
  ref.watch(dataVersionProvider);
  if (key.isEmpty) return const {};
  return ref.watch(campaignRepositoryProvider).campaignsForStoredMessages(key.split(',').map(int.parse));
});

/// The app contact for a number (if saved) and their groups.
final _contactForProvider =
    FutureProvider.family<({Contact? contact, List<String> groups}), String>((ref, address) async {
  ref.watch(dataVersionProvider);
  final e164 = ref.watch(phoneNormalizerProvider).normalize(address).e164;
  if (e164 == null) return (contact: null, groups: const <String>[]);
  final c = await ref.watch(contactRepositoryProvider).findByE164(e164);
  return (
    contact: c,
    groups: c == null ? const <String>[] : await ref.watch(groupRepositoryProvider).groupNamesOf(c.id!)
  );
});

/// One conversation: bubbles with status and campaign labels, quick replies,
/// SIM choice and a reply box that stays above the keyboard. Opened for a
/// thread, or for a number (another app's "Send SMS", a notification), with an
/// optional draft. With [chatId] (the merged "All" list) the person's
/// Contacts++ chat joins the same timeline, each message marked SMS or Chat,
/// and replies go as a chat or a text.
class ConversationScreen extends ConsumerStatefulWidget {
  const ConversationScreen({super.key, this.threadId, this.address, this.draft, this.chatId});
  final int? threadId;
  final String? address, draft, chatId;

  @override
  ConsumerState<ConversationScreen> createState() => _ConversationScreenState();
}

class _ConversationScreenState extends ConsumerState<ConversationScreen> {
  late final _reply = TextEditingController(text: widget.draft ?? '');
  int? _threadId;
  bool _sending = false;
  int _lastCount = -1;
  int? _subId; // chosen SIM (null = phone default)
  bool _simLoaded = false;
  final _hidden = <int>{}; // deleted with Undo still possible
  Set<int>? _picked; // messages chosen to copy or delete; null = not selecting
  static const _page = 200;
  int _limit = _page; // texts loaded; grows as you scroll back
  List<StoredMessage> _lastAll = const []; // shown while a bigger page loads
  ChatFeed? _feed; // the person's Contacts++ chat, in the merged view
  MessageSource _sendAs = MessageSource.chat;
  String? _numberId; // replies go from this Contacts++ number instead of a SIM
  List<({String numberId, NumberText text})> _numberTexts = const []; // texts on your Contacts++ numbers
  String? _numberTextsFor; // the number they were loaded for
  Timer? _numberPoll;
  bool _numberTextsLoaded = false;
  // Phones that can't send texts themselves: texts go from your Contacts++ number.
  String? _fallbackNumberId; // what to reply from waits for them (they may have texted your number last)
  final _abroadOk = <String>{}; // numbers checked for this person: at home, or you chose to text abroad anyway

  static const _quick = ['Thank you!', 'See you there', 'I\'ll call you back'];

  @override
  void initState() {
    super.initState();
    _threadId = widget.threadId;
    _resolve();
    final chatId = widget.chatId;
    if (chatId != null) {
      _feed = ChatFeed(ref.read(contactsChatServiceProvider), chatId)..addListener(_feedChanged);
      _feed!.start();
      WidgetsBinding.instance.addPostFrameCallback((_) => ref.read(chatsProvider.notifier).markOpened(chatId));
    }
  }

  void _feedChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _numberPoll?.cancel();
    _feed?.dispose();
    _reply.dispose();
    super.dispose();
  }

  Future<void> _resolve() async {
    final svc = ref.read(messagesServiceProvider);
    if (_threadId == null && widget.address != null && svc != null && await svc.isDefault()) {
      final id = await svc.threadIdFor(widget.address!);
      if (mounted) setState(() => _threadId = id);
    }
    _markRead();
  }

  Future<void> _markRead() async {
    final id = _threadId;
    if (id == null) return;
    await ref.read(messagesServiceProvider)?.markRead(id);
    ref.read(messagesVersionProvider.notifier).state++;
  }

  /// What this conversation sends from: what you chose here before (a SIM
  /// or your Contacts++ number), else what they last texted you on, else
  /// what's chosen in Send settings.
  Future<void> _loadSim(List<StoredMessage> msgs, List<ContactsNumber> numbers) async {
    _simLoaded = true;
    final id = _threadId;
    final settings = ref.read(settingsRepositoryProvider);
    bool mine(String? n) => n != null && numbers.any((x) => x.id == n);
    final savedNumber = id == null ? null : await settings.numberForThread(id);
    final saved = id == null ? null : await settings.simForThread(id);
    final lastIn = msgs.reversed.where((m) => m.incoming && (m.subId ?? -1) >= 0).firstOrNull;
    final lastNumberIn = _numberTexts.reversed.where((t) => t.text.incoming).firstOrNull;
    final cfg = await settings.load();
    String? number;
    int? sub;
    if (mine(savedNumber)) {
      number = savedNumber;
    } else if (savedNumber == '' || saved != null) {
      sub = saved;
    } else if (lastNumberIn != null &&
        (lastIn == null || lastNumberIn.text.at.isAfter(lastIn.date)) &&
        mine(lastNumberIn.numberId)) {
      number = lastNumberIn.numberId; // they texted your Contacts++ number last
    } else if (lastIn != null) {
      sub = lastIn.subId;
    } else if (mine(cfg.numberId)) {
      number = cfg.numberId;
    } else if (cfg.simSlot != null) {
      try {
        sub = (await ref.read(smsServiceProvider).getAvailableSubscriptions())
            .where((s) => s.slot == cfg.simSlot)
            .firstOrNull
            ?.id;
      } catch (_) {/* no SIM list: the phone's default */}
    }
    if (mounted) {
      setState(() {
        _numberId = number;
        _subId = sub;
      });
    }
  }

  /// Texts with this person on your Contacts++ numbers, for the timeline.
  Future<void> _loadNumberTexts(String address, List<ContactsNumber> numbers) async {
    final e164 = ref.read(phoneNormalizerProvider).normalize(address).e164;
    if (e164 == null || numbers.isEmpty) {
      if (mounted && !_numberTextsLoaded) setState(() => _numberTextsLoaded = true);
      return;
    }
    _numberTextsFor = address;
    final svc = ref.read(contactsNumberServiceProvider);
    final loaded = <({String numberId, NumberText text})>[];
    for (final n in numbers) {
      try {
        loaded.addAll([for (final t in await svc.thread(n.id, e164)) (numberId: n.id, text: t)]);
      } catch (_) {/* offline: the SIM texts still show */}
    }
    if (!mounted) return;
    // Opening them marks them read: the inbox's counts follow.
    if (loaded.length != _numberTexts.length) ref.invalidate(numberThreadsProvider);
    setState(() {
      _numberTexts = loaded;
      _numberTextsLoaded = true;
    });
    // New texts to your number show while the conversation is open.
    _numberPoll ??= Timer.periodic(const Duration(seconds: 30), (_) {
      final now = ref.read(numberTextingProvider).valueOrNull?.numbers ?? const <ContactsNumber>[];
      if (mounted && _numberTextsFor != null) _loadNumberTexts(_numberTextsFor!, now);
    });
  }

  Future<void> _chooseSim(List<SimSubscription> sims, List<ContactsNumber> numbers,
      {required bool canGetNumber, bool canAllowNumber = false, bool canUseSim = true, String? address}) async {
    final current = _numberId ?? _fallbackNumberId;
    final picked = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          if (!canUseSim)
            ListTile(
              leading: const Icon(Icons.open_in_new),
              title: const Text('Your Messages app'),
              subtitle: const Text('From this phone\'s number'),
              onTap: () => Navigator.pop(ctx, 'app'),
            )
          else if (sims.length > 1)
            for (final s in sims)
              ListTile(
                leading: const Icon(Icons.sim_card_outlined),
                title: Text(simShortName(s)),
                trailing: current == null && s.id == _subId ? const Icon(Icons.check) : null,
                onTap: () => Navigator.pop(ctx, 'sim:${s.id}'),
              )
          else
            ListTile(
              leading: const Icon(Icons.sim_card_outlined),
              title: const Text('This phone\'s SIM'),
              trailing: current == null ? const Icon(Icons.check) : null,
              onTap: () => Navigator.pop(ctx, 'sim:'),
            ),
          for (final n in numbers)
            ListTile(
              leading: const Icon(Icons.dialpad_outlined),
              title: Text(n.label),
              subtitle: const Text('Paid from Contacts++ call credit'),
              trailing: n.id == current ? const Icon(Icons.check) : null,
              onTap: () => Navigator.pop(ctx, '$numberChoicePrefix${n.id}'),
            ),
          if (canAllowNumber)
            ListTile(
              leading: const Icon(Icons.dialpad_outlined),
              title: const Text('Your Contacts++ number'),
              subtitle: const Text('Allow Messages++ to text from it, paid from your call credit'),
              onTap: () => Navigator.pop(ctx, 'allow'),
            )
          else if (canGetNumber)
            ListTile(
              leading: const Icon(Icons.add),
              title: const Text('Get a Contacts++ number'),
              subtitle: const Text('A second number for texts and calls that keeps your SIM number private'),
              onTap: () => Navigator.pop(ctx, 'get'),
            ),
        ]),
      ),
    );
    if (picked == null || !mounted) return;
    if (picked == 'get') {
      await openContactsNumbers(ref, ContactsNumberService.getNumberUrl);
      return;
    }
    if (picked == 'allow') {
      await allowNumberTexts(context, ref);
      return;
    }
    if (picked == 'app') {
      if (address != null) await ref.read(messagesAppProvider)?.open(address, _reply.text);
      return;
    }
    final number = numberIdOf(picked);
    final sub = number == null ? int.tryParse(picked.substring(4)) : null;
    setState(() {
      _numberId = number;
      if (number == null) _subId = sub;
    });
    final id = _threadId;
    if (id == null) return;
    final settings = ref.read(settingsRepositoryProvider);
    await settings.setNumberForThread(id, number);
    if (sub != null) await settings.setSimForThread(id, sub);
  }

  String? _address(List<StoredMessage> msgs) => widget.address ?? (msgs.isNotEmpty ? msgs.last.address : null);

  Future<void> _send(String address, String text) async {
    final body = text.trim();
    if (body.isEmpty || _sending) return;
    final feed = _feed;
    if (feed != null && _sendAs == MessageSource.chat) {
      if (identical(text, _reply.text)) _reply.clear();
      if (!await feed.send(body) && mounted) {
        _snack('Contacts++ didn’t take this chat. Tap Retry, or send it as a text.');
      }
      return;
    }
    final numberId = _numberId ?? _fallbackNumberId;
    if (numberId != null) {
      await _sendFromNumber(numberId, address, text, body);
      return;
    }
    setState(() => _sending = true);
    final ok = await ref.read(messagesServiceProvider)?.send(address, body, subId: _subId) ?? false;
    if (!mounted) return;
    setState(() => _sending = false);
    if (ok) {
      if (identical(text, _reply.text)) _reply.clear();
      ref.read(messagesVersionProvider.notifier).state++;
    } else {
      _snack('Couldn\'t send. Check your signal and try again.');
    }
  }

  /// A reply from your Contacts++ number. Texting abroad from it is asked
  /// once per conversation (dearer, may not arrive; the SIM is suggested).
  Future<void> _sendFromNumber(String numberId, String address, String typed, String body) async {
    final svc = ref.read(contactsNumberServiceProvider);
    final to = ref.read(phoneNormalizerProvider).normalize(address).e164 ?? address;
    setState(() => _sending = true);
    try {
      if (!_abroadOk.contains(numberId)) {
        final NumberQuote quote;
        try {
          quote = await svc.quote(numberId, to);
        } on ContactsPlusException catch (e) {
          if (!mounted) return;
          if (e.code == 'insufficient_scope') {
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(
              content: const Text('Allow Messages++ to text from your Contacts++ number, then send again.'),
              action: SnackBarAction(label: 'Allow', onPressed: () => allowNumberTexts(context, ref)),
            ));
          } else {
            _snack(e.message);
          }
          return;
        }
        if (!mounted) return;
        if (quote.optedOut) {
          _snack('They asked not to get texts from your Contacts++ number. Text them from your SIM instead.');
          return;
        }
        if (quote.foreign) {
          final choice = await showDialog<String>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: Text('Text someone in ${countryLabel(quote.countryIso)} from your Contacts++ number?'),
              content: Text('Each text costs ${formatCents(quote.centsPerSegment)} from your call credit. '
                  '${abroadWarning([
                    CountryCost(
                        countryIso: quote.countryIso,
                        texts: 1,
                        cents: 0,
                        centsPerSegment: quote.centsPerSegment,
                        foreign: true)
                  ])}'),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(ctx, 'sim'),
                    child: Text(_fallbackNumberId != null ? 'Use Messages app' : 'Use my SIM')),
                FilledButton(onPressed: () => Navigator.pop(ctx, 'number'), child: const Text('Send anyway')),
              ],
            ),
          );
          if (!mounted || choice == null) return;
          if (choice == 'sim' && _fallbackNumberId != null) {
            // No SIM sending here: the phone's Messages app sends it.
            setState(() => _sending = false);
            await ref.read(messagesAppProvider)?.open(address, typed);
            return;
          }
          if (choice == 'sim') {
            setState(() => _numberId = null);
            if (_threadId != null) await ref.read(settingsRepositoryProvider).setNumberForThread(_threadId!, null);
            setState(() => _sending = false);
            await _send(address, typed);
            return;
          }
        }
        _abroadOk.add(numberId); // asked once per conversation
      }
      final res = await svc.send(numberId, to, body);
      if (!mounted) return;
      switch (res.outcome) {
        case NumberSendOutcome.sent:
          if (identical(typed, _reply.text)) _reply.clear();
          ref.read(numberTextingVersionProvider.notifier).state++;
          final numbers = ref.read(numberTextingProvider).valueOrNull?.numbers ?? const <ContactsNumber>[];
          await _loadNumberTexts(address, numbers.isEmpty ? [ContactsNumber(id: numberId, number: '')] : numbers);
        case NumberSendOutcome.refused when res.errorCode == 'no_credit':
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(res.error ?? 'Add call credit to send texts.'),
            action: SnackBarAction(
                label: 'Add in Contacts++', onPressed: () => openContactsNumbers(ref, ContactsNumberService.addCreditUrl)),
          ));
        case NumberSendOutcome.refused:
          _snack(res.error ?? 'Couldn\'t send from your Contacts++ number.');
        case NumberSendOutcome.uncertain:
          _snack('Contacts++ didn\'t answer, so this may not have gone. Check before sending it again.');
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  void _snack(String m) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));

  Future<void> _messageActions(StoredMessage m) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(leading: const Icon(Icons.copy), title: const Text('Copy'), onTap: () => Navigator.pop(ctx, 'copy')),
          ListTile(
              leading: const Icon(Icons.checklist),
              title: const Text('Select more'),
              onTap: () => Navigator.pop(ctx, 'select')),
          ListTile(
              leading: Icon(Icons.delete_outline, color: Theme.of(ctx).colorScheme.error),
              title: Text('Delete', style: TextStyle(color: Theme.of(ctx).colorScheme.error)),
              onTap: () => Navigator.pop(ctx, 'delete')),
        ]),
      ),
    );
    if (!mounted) return;
    if (action == 'copy') {
      await Clipboard.setData(ClipboardData(text: m.body));
      _snack('Copied');
    } else if (action == 'select') {
      setState(() => _picked = {m.id});
    } else if (action == 'delete') {
      _deleteMessages({m.id});
    }
  }

  /// Hidden now; deleted from the phone when the Undo snackbar closes.
  void _deleteMessages(Set<int> ids) {
    final svc = ref.read(messagesServiceProvider);
    final version = ref.read(messagesVersionProvider.notifier);
    setState(() {
      _hidden.addAll(ids);
      _picked = null;
    });
    final n = ids.length;
    final closed = ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(n == 1 ? 'Message deleted' : '$n messages deleted'),
        action: SnackBarAction(label: 'Undo', onPressed: () {})));
    closed.closed.then((reason) async {
      if (reason == SnackBarClosedReason.action) {
        if (mounted) setState(() => _hidden.removeAll(ids));
        return;
      }
      for (final id in ids) {
        await svc?.deleteMessage(id);
      }
      version.state++;
    });
  }

  void _togglePick(int id) => setState(() {
        final s = _picked!;
        if (!s.remove(id)) s.add(id);
      });

  Future<void> _copyPicked(List<StoredMessage> msgs) async {
    final text = [
      for (final m in msgs)
        if (_picked!.contains(m.id)) m.body
    ].join('\n\n');
    setState(() => _picked = null);
    await _copy(text);
  }

  Future<void> _deleteConversation() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete this conversation?'),
        content: const Text('All its messages are deleted from this phone, also from other messaging apps.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton.icon(
              onPressed: () => Navigator.pop(ctx, true),
              icon: const Icon(Icons.delete_outline),
              label: const Text('Delete')),
        ],
      ),
    );
    if (ok != true || _threadId == null) return;
    await ref.read(messagesServiceProvider)?.deleteThread(_threadId!);
    ref.read(messagesVersionProvider.notifier).state++;
    if (mounted) context.pop();
  }

  /// Saves the number as an app contact (if needed) and returns its id.
  Future<int?> _ensureContact(String address, String suggestedName) async {
    final e164 = ref.read(phoneNormalizerProvider).normalize(address).e164;
    if (e164 == null) {
      _snack('This number can\'t be saved as a contact.');
      return null;
    }
    final existing = await ref.read(contactRepositoryProvider).findByE164(e164);
    if (existing != null) return existing.id;
    final ctrl = TextEditingController(text: suggestedName == address ? '' : suggestedName);
    if (!mounted) return null;
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Save contact'),
        content: TextField(
            controller: ctrl,
            autofocus: true,
            textCapitalization: TextCapitalization.words,
            decoration: InputDecoration(labelText: 'Name', helperText: address)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton.icon(
              onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
              icon: const Icon(Icons.check),
              label: const Text('Save')),
        ],
      ),
    );
    if (name == null || name.isEmpty) return null;
    final id =
        await ref.read(contactRepositoryProvider).add(Contact(name: name, phoneRaw: address, phoneNormalized: e164));
    ref.read(dataVersionProvider.notifier).state++;
    return id;
  }

  Future<void> _addToGroup(String address, String title) async {
    final groups = await ref.read(groupsProvider.future);
    if (!mounted) return;
    final repo = ref.read(groupRepositoryProvider);
    String? newName;
    final gid = await pickGroup(context, groups, create: (name) {
      newName = name;
      return repo.create(name);
    });
    if (gid == null) return;
    final id = await _ensureContact(address, title);
    if (id == null) return;
    await repo.addContacts(gid, [id]);
    ref.read(dataVersionProvider.notifier).state++;
    _snack('Added to ${newName ?? groups.firstWhere((g) => g.id == gid).name}');
  }

  @override
  Widget build(BuildContext context) {
    final id = _threadId;
    final isDefault = ref.watch(isDefaultSmsProvider).valueOrNull;
    final loaded = id == null ? null : ref.watch(threadMessagesProvider((threadId: id, limit: _limit))).valueOrNull;
    if (loaded != null) _lastAll = loaded;
    final all = id == null ? const <StoredMessage>[] : _lastAll;
    // A full page means there may be older texts: they load as you scroll back.
    final moreOlder = all.length >= _limit;
    final msgs = all.where((m) => !_hidden.contains(m.id)).toList();
    final convo = ref.watch(conversationsProvider).valueOrNull?.where((c) => c.threadId == id).firstOrNull;
    final address = _address(msgs) ?? convo?.addresses.firstOrNull;
    final saved = address == null ? null : ref.watch(_contactForProvider(address)).valueOrNull;
    final title = convo?.name ?? saved?.contact?.name ?? address ?? 'New message';
    final labels = ref
            .watch(_labelsProvider([
              for (final m in msgs)
                if (!m.incoming) m.id
            ].join(',')))
            .valueOrNull ??
        const {};
    final feed = _feed;
    final me = ref.watch(accountProvider).valueOrNull?.userId;
    // One timeline: texts and (merged view) chat messages, oldest first.
    final texting = ref.watch(numberTextingProvider);
    final numbers = texting.valueOrNull?.numbers.where((n) => n.ready).toList() ?? const <ContactsNumber>[];
    if (address != null && numbers.isNotEmpty && _numberTextsFor != address) {
      _numberTextsFor = address;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _loadNumberTexts(address, numbers);
      });
    }
    final timeline = <({DateTime at, StoredMessage? sms, ChatMessage? chat, PendingChat? pending, NumberText? num})>[
      for (final m in msgs) (at: m.date, sms: m, chat: null, pending: null, num: null),
      if (feed != null) ...[
        for (final m in feed.messages) (at: m.at, sms: null, chat: m, pending: null, num: null),
        for (final o in feed.pending) (at: o.at, sms: null, chat: null, pending: o, num: null),
      ],
      for (final t in _numberTexts) (at: t.text.at, sms: null, chat: null, pending: null, num: t.text),
    ]..sort((a, b) => a.at.compareTo(b.at));
    final sims = ref.watch(simsProvider).valueOrNull ?? const <SimSubscription>[];
    final c = AppColors.of(context);

    // New texts arrived while open: they're read now.
    if (all.length != _lastCount) {
      if (_lastCount >= 0 && all.isNotEmpty && all.last.incoming) {
        WidgetsBinding.instance.addPostFrameCallback((_) => _markRead());
      }
      _lastCount = all.length;
    }
    // Once the SIMs and your Contacts++ numbers are known.
    if (!_simLoaded &&
        texting.hasValue &&
        (sims.length > 1 || numbers.isNotEmpty) &&
        (all.isNotEmpty || loaded != null || id == null) &&
        (numbers.isEmpty || address == null || _numberTextsLoaded)) {
      _loadSim(all, numbers);
    }
    final sim = sims.where((s) => s.id == _subId).firstOrNull;
    // Can't read or send texts here (an iPhone, or Android while another app
    // handles texts): the conversation on your Contacts++ number instead.
    final onlyNumber = isDefault == false && address != null && numbers.isNotEmpty;
    _fallbackNumberId = onlyNumber && numbers.every((n) => n.id != _numberId) ? numbers.first.id : null;
    final fromNumber = numbers.where((n) => n.id == (_numberId ?? _fallbackNumberId)).firstOrNull;
    final notAllowed = texting.valueOrNull?.allowed == false;

    final picked = _picked;
    return PopScope(
      canPop: picked == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) setState(() => _picked = null);
      },
      child: Scaffold(
        appBar: picked != null
            ? AppBar(
                leading: IconButton(
                    tooltip: 'Done', icon: const Icon(Icons.close), onPressed: () => setState(() => _picked = null)),
                title: Text('${picked.length} selected'),
                actions: [
                  IconButton(
                    tooltip: picked.length == msgs.length ? 'Clear' : 'Select all',
                    icon: Icon(picked.length == msgs.length ? Icons.deselect : Icons.select_all),
                    onPressed: () =>
                        setState(() => _picked = picked.length == msgs.length ? {} : {for (final m in msgs) m.id}),
                  ),
                  IconButton(
                      tooltip: 'Copy',
                      icon: const Icon(Icons.copy),
                      onPressed: picked.isEmpty ? null : () => _copyPicked(msgs)),
                  IconButton(
                      tooltip: 'Delete',
                      icon: const Icon(Icons.delete_outline),
                      onPressed: picked.isEmpty ? null : () => _deleteMessages({...picked})),
                ],
              )
            : AppBar(
                titleSpacing: 0,
                title: Row(children: [
                  InitialsAvatar(title, size: 40),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 17)),
                      Text(
                        [if (address != null && address != title) address, ...?saved?.groups].join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 13, color: c.muted, fontWeight: FontWeight.w500),
                      ),
                    ]),
                  ),
                ]),
                actions: [
                  if (address != null && isDefault != false)
                    PopupMenuButton<String>(
                      tooltip: 'More',
                      onSelected: (v) async {
                        switch (v) {
                          case 'save':
                            if (await _ensureContact(address, title) != null) _snack('Saved to contacts');
                          case 'group':
                            await _addToGroup(address, title);
                          case 'select':
                            setState(() => _picked = {});
                          case 'delete':
                            await _deleteConversation();
                        }
                      },
                      itemBuilder: (_) => [
                        if (saved?.contact == null) const PopupMenuItem(value: 'save', child: Text('Add to contacts')),
                        const PopupMenuItem(value: 'group', child: Text('Add to group…')),
                        if (msgs.isNotEmpty) const PopupMenuItem(value: 'select', child: Text('Select messages')),
                        if (id != null) const PopupMenuItem(value: 'delete', child: Text('Delete conversation')),
                      ],
                    ),
                ],
              ),
        body: Column(children: [
          if (address != null) OnContactsBanner(phone: address, name: title),
          Expanded(
            child: isDefault == false && !onlyNumber
                ? _NotDefault(address: address, draft: _reply.text, canAllowNumber: notAllowed)
                : timeline.isEmpty
                    ? (feed != null && !feed.loaded || onlyNumber && !_numberTextsLoaded
                        ? const Center(child: CircularProgressIndicator())
                        : onlyNumber && feed == null
                            ? EmptyState(
                                icon: Icons.dialpad_outlined,
                                title: 'Text from your Contacts++ number',
                                text: 'Texts you send here go from ${fromNumber!.number}, paid from your call credit. '
                                    'Their replies come here too.')
                            : const EmptyState(
                                icon: Icons.chat_bubble_outline, title: 'No messages yet', text: 'Say hello.'))
                    : NotificationListener<ScrollNotification>(
                        onNotification: (n) {
                          // Near the oldest loaded text: fetch the page before it.
                          if (moreOlder && loaded != null && n.metrics.extentAfter < 400) {
                            WidgetsBinding.instance.addPostFrameCallback((_) {
                              if (mounted && _lastAll.length >= _limit) setState(() => _limit += _page);
                            });
                          }
                          return false;
                        },
                        child: ListView.builder(
                          reverse: true,
                          padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
                          itemCount: timeline.length + (moreOlder ? 1 : 0),
                          itemBuilder: (context, i) {
                            if (i == timeline.length) {
                              return Padding(
                                padding: const EdgeInsets.symmetric(vertical: 14),
                                child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                                  const SizedBox.square(
                                      dimension: 14, child: CircularProgressIndicator(strokeWidth: 2)),
                                  const SizedBox(width: 10),
                                  Text('Loading earlier messages', style: TextStyle(color: c.muted, fontSize: 13)),
                                ]),
                              );
                            }
                            final e = timeline[timeline.length - 1 - i];
                            final prev = timeline.length - 2 - i >= 0 ? timeline[timeline.length - 2 - i] : null;
                            final newDay = prev == null || !_sameDay(prev.at, e.at);
                            final m = e.sms;
                            final nt = e.num;
                            if (nt != null) {
                              return Column(children: [
                                if (newDay) _DayLabel(e.at),
                                _ChatBubble(
                                  text: nt.text.isEmpty && nt.hasMedia
                                      ? 'Photo or file (open it in Contacts++)'
                                      : nt.text,
                                  mine: !nt.incoming,
                                  at: nt.at,
                                  state: nt.incoming ? null : (nt.failed ? 'not_sent' : nt.status),
                                  source: MessageSource.number,
                                  onLongPress: nt.text.isEmpty ? null : () => _copy(nt.text),
                                ),
                              ]);
                            }
                            if (m == null) {
                              final cm = e.chat;
                              final p = e.pending;
                              return Column(children: [
                                if (newDay) _DayLabel(e.at),
                                cm != null
                                    ? _ChatBubble(
                                        text: cm.deleted ? 'Message deleted' : (cm.body ?? _chatTypeLabel(cm.type)),
                                        mine: cm.senderId == me,
                                        at: cm.at,
                                        state: cm.senderId == me ? cm.state : null,
                                        muted: cm.deleted,
                                        onLongPress: cm.body == null ? null : () => _copy(cm.body!),
                                      )
                                    : _ChatBubble(
                                        text: p!.body,
                                        mine: true,
                                        at: p.at,
                                        state: p.failed ? 'failed' : 'sending',
                                        onRetry: p.failed ? () => feed!.send(p.body, p) : null,
                                      ),
                              ]);
                            }
                            final label = labels[m.id];
                            return Column(children: [
                              if (newDay) _DayLabel(m.date),
                              if (label != null)
                                Align(
                                  alignment: Alignment.centerRight,
                                  child: TextButton.icon(
                                    style: TextButton.styleFrom(
                                        minimumSize: const Size(0, 32), visualDensity: VisualDensity.compact),
                                    onPressed: () => context.push('/campaigns/${label.campaignId}'),
                                    icon: const Icon(Icons.campaign_outlined, size: 16),
                                    label: Text('Campaign · ${label.name}', style: const TextStyle(fontSize: 12)),
                                  ),
                                ),
                              _Bubble(
                                m,
                                // Which SIM sent it, on phones with more than one.
                                sim: m.incoming ? null : sentFromSim(m.subId, sims),
                                showSource: feed != null || _numberTexts.isNotEmpty,
                                picked: picked?.contains(m.id),
                                onRetry: picked != null
                                    ? () => _togglePick(m.id)
                                    : m.status == StoredStatus.failed && address != null
                                        ? () => _send(address, m.body)
                                        : null,
                                onLongPress: picked != null ? () => _togglePick(m.id) : () => _messageActions(m),
                              ),
                            ]);
                          },
                        ),
                      ),
          ),
          if ((isDefault != false || onlyNumber) && address != null && picked == null) ...[
            SizedBox(
              height: 44,
              child: ListView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  children: [
                    if (feed != null)
                      Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: ActionChip(
                          avatar:
                              Icon(_sendAs == MessageSource.chat ? Icons.forum_outlined : Icons.sms_outlined, size: 18),
                          label: Text(_sendAs == MessageSource.chat
                              ? 'Send as Chat'
                              : onlyNumber
                                  ? 'Send as text'
                                  : 'Send as SMS'),
                          tooltip: 'Switch between a Contacts++ chat and a text',
                          onPressed: () => setState(
                              () => _sendAs = _sendAs == MessageSource.chat ? MessageSource.sms : MessageSource.chat),
                        ),
                      ),
                    if ((sims.length > 1 || numbers.isNotEmpty) && (feed == null || _sendAs == MessageSource.sms))
                      Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: ActionChip(
                          avatar: Icon(fromNumber != null ? Icons.dialpad_outlined : Icons.sim_card_outlined, size: 18),
                          label: Text(fromNumber != null
                              ? 'Contacts++ number'
                              : sim == null
                                  ? (sims.length > 1 ? 'Default SIM' : 'SIM')
                                  : simShortName(sim)),
                          tooltip: 'Choose what this text goes from',
                          onPressed: () => _chooseSim(sims, numbers,
                              canGetNumber: texting.hasValue && numbers.isEmpty,
                              canAllowNumber: notAllowed,
                              canUseSim: isDefault != false,
                              address: address),
                        ),
                      ),
                    for (final q in _quick)
                      Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: ActionChip(label: Text(q), onPressed: () => _send(address, q)),
                      ),
                  ]),
            ),
            SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                    Expanded(
                      child: TextField(
                        controller: _reply,
                        minLines: 1,
                        maxLines: 5,
                        textCapitalization: TextCapitalization.sentences,
                        decoration: InputDecoration(
                          hintText: feed != null && _sendAs == MessageSource.chat
                              ? 'Chat message'
                              : fromNumber != null
                                  ? 'Text from your Contacts++ number'
                                  : 'Text message',
                          border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(24), borderSide: BorderSide(color: c.line)),
                          enabledBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(24), borderSide: BorderSide(color: c.line)),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    IconButton.filled(
                      tooltip: 'Send',
                      style: IconButton.styleFrom(minimumSize: const Size(52, 52)),
                      onPressed: _sending ? null : () => _send(address, _reply.text),
                      icon: const Icon(Icons.send),
                    ),
                  ]),
                  // Chats aren't split into SMS.
                  if (feed == null || _sendAs != MessageSource.chat) ReplyCounter(controller: _reply),
                ]),
              ),
            ),
          ],
        ]),
      ),
    );
  }

  static bool _sameDay(DateTime a, DateTime b) => a.year == b.year && a.month == b.month && a.day == b.day;

  Future<void> _copy(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) _snack('Copied');
  }

  static String _chatTypeLabel(String type) => switch (type) {
        'image' => 'Photo · open in Contacts++',
        'video' => 'Video · open in Contacts++',
        'voice' => 'Voice message · open in Contacts++',
        'document' => 'Document · open in Contacts++',
        'call' => 'Call',
        _ => 'Message',
      };
}

/// "SMS" or "Chat" under a bubble in the merged timeline.
class _SourceTag extends StatelessWidget {
  const _SourceTag(this.source);
  final MessageSource source;

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final chat = source == MessageSource.chat;
    final number = source == MessageSource.number;
    return Padding(
      padding: const EdgeInsets.only(right: 4),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(
            chat
                ? Icons.forum_outlined
                : number
                    ? Icons.dialpad_outlined
                    : Icons.sms_outlined,
            size: 12,
            color: chat ? Theme.of(context).colorScheme.tertiary : c.muted),
        const SizedBox(width: 3),
        Text(
            chat
                ? 'Chat'
                : number
                    ? 'Contacts++ number'
                    : 'SMS',
            style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                color: chat ? Theme.of(context).colorScheme.tertiary : c.muted)),
        const SizedBox(width: 4),
      ]),
    );
  }
}

/// A Contacts++ chat message in the merged timeline: same shape as a text,
/// in the chat colour, marked "Chat".
class _ChatBubble extends StatelessWidget {
  const _ChatBubble(
      {required this.text,
      required this.mine,
      required this.at,
      this.state,
      this.onRetry,
      this.onLongPress,
      this.muted = false,
      this.source = MessageSource.chat});
  final String text;
  final bool mine, muted;

  /// A Contacts++ chat, or a text on your Contacts++ number.
  final MessageSource source;
  final DateTime at;
  final String? state;
  final VoidCallback? onRetry, onLongPress;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final c = AppColors.of(context);
    final time = '${at.hour.toString().padLeft(2, '0')}:${at.minute.toString().padLeft(2, '0')}';
    final status = switch (state) {
      'sending' => 'Sending…',
      'failed' => 'Not sent · tap to try again',
      'not_sent' => 'Not sent',
      'read' => '$time · Read',
      'delivered' => '$time · Delivered',
      'sent' => '$time · Sent',
      _ => time,
    };
    return Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * 0.78),
        child: GestureDetector(
          onTap: onRetry,
          onLongPress: onLongPress,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 3),
            child: Column(crossAxisAlignment: mine ? CrossAxisAlignment.end : CrossAxisAlignment.start, children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                decoration: BoxDecoration(
                  color: source == MessageSource.number
                      ? (mine ? scheme.secondary : scheme.secondaryContainer)
                      : (mine ? scheme.tertiary : scheme.tertiaryContainer),
                  borderRadius: BorderRadius.only(
                    topLeft: const Radius.circular(20),
                    topRight: const Radius.circular(20),
                    bottomLeft: Radius.circular(mine ? 20 : 6),
                    bottomRight: Radius.circular(mine ? 6 : 20),
                  ),
                ),
                child: LinkifiedText(text,
                    linkColor: source == MessageSource.number
                        ? (mine ? scheme.onSecondary : scheme.onSecondaryContainer)
                        : (mine ? scheme.onTertiary : scheme.onTertiaryContainer),
                    style: TextStyle(
                        color: source == MessageSource.number
                            ? (mine ? scheme.onSecondary : scheme.onSecondaryContainer)
                            : (mine ? scheme.onTertiary : scheme.onTertiaryContainer),
                        fontSize: 15,
                        height: 1.4,
                        fontStyle: muted ? FontStyle.italic : FontStyle.normal)),
              ),
              Padding(
                padding: const EdgeInsets.only(top: 3, left: 4, right: 4),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  _SourceTag(source),
                  Text(status,
                      style: TextStyle(
                          fontSize: 11,
                          color: state == 'failed' || state == 'not_sent' ? scheme.error : c.muted,
                          fontWeight: state == 'failed' || state == 'not_sent' ? FontWeight.w700 : FontWeight.w400)),
                ]),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}

class _DayLabel extends StatelessWidget {
  const _DayLabel(this.date);
  final DateTime date;

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final day = DateTime(date.year, date.month, date.day);
    final label = day == today
        ? 'Today'
        : day == today.subtract(const Duration(days: 1))
            ? 'Yesterday'
            : '${const ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'][date.weekday - 1]} ${date.day}/${date.month}';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Center(child: StatusTag(label)),
    );
  }
}

class _Bubble extends StatelessWidget {
  const _Bubble(this.m, {this.onRetry, this.onLongPress, this.showSource = false, this.picked, this.sim});
  final StoredMessage m;

  /// "SIM 2 · MTN": the SIM that sent it, when worth saying.
  final String? sim;
  final VoidCallback? onRetry, onLongPress;

  /// Null when not selecting; else whether this text is chosen.
  final bool? picked;

  /// Merged timeline: mark it "SMS".
  final bool showSource;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final c = AppColors.of(context);
    final mine = !m.incoming;
    final time = '${m.date.hour.toString().padLeft(2, '0')}:${m.date.minute.toString().padLeft(2, '0')}';
    final status = switch (m.status) {
      StoredStatus.received => time,
      StoredStatus.sending => 'Sending…',
      StoredStatus.sent => '$time · Sent',
      StoredStatus.delivered => '$time · Delivered',
      StoredStatus.failed => 'Not sent · tap to try again',
      StoredStatus.undelivered => '$time · Not delivered',
    };
    final bubble = Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * 0.78),
        child: GestureDetector(
          onTap: onRetry,
          onLongPress: onLongPress,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 3),
            child: Column(crossAxisAlignment: mine ? CrossAxisAlignment.end : CrossAxisAlignment.start, children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                decoration: BoxDecoration(
                  color: mine ? scheme.primary : c.surface,
                  border: mine ? null : Border.all(color: c.line),
                  borderRadius: BorderRadius.only(
                    topLeft: const Radius.circular(20),
                    topRight: const Radius.circular(20),
                    bottomLeft: Radius.circular(mine ? 20 : 6),
                    bottomRight: Radius.circular(mine ? 6 : 20),
                  ),
                ),
                child: LinkifiedText(m.body,
                    linkColor: mine ? scheme.onPrimary : null,
                    style: TextStyle(color: mine ? scheme.onPrimary : scheme.onSurface, fontSize: 15, height: 1.4)),
              ),
              Padding(
                padding: const EdgeInsets.only(top: 3, left: 4, right: 4),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  if (showSource) const _SourceTag(MessageSource.sms),
                  Flexible(
                    child: Text([status, if (sim != null) sim!].join(' · '),
                        textAlign: mine ? TextAlign.end : TextAlign.start,
                        style: TextStyle(
                            fontSize: 11,
                            color: m.didNotGo ? scheme.error : c.muted,
                            fontWeight: m.didNotGo ? FontWeight.w700 : FontWeight.w400)),
                  ),
                ]),
              ),
            ]),
          ),
        ),
      ),
    );
    final on = picked;
    if (on == null) return bubble;
    // Selecting: a tick on the left, the whole row tappable.
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onRetry,
      child: Container(
        color: on ? scheme.primary.withValues(alpha: 0.10) : null,
        child: Row(children: [
          Icon(on ? Icons.check_circle : Icons.radio_button_unchecked, color: on ? scheme.primary : c.muted, size: 22),
          const SizedBox(width: 6),
          Expanded(child: IgnorePointer(child: bubble)),
        ]),
      ),
    );
  }
}

/// Opened for a number while this isn't the default messaging app.
class _NotDefault extends ConsumerWidget {
  const _NotDefault({required this.address, required this.draft, this.canAllowNumber = false});
  final String? address;
  final String draft;

  /// Messages++ may not text from a Contacts++ number yet: offer it.
  final bool canAllowNumber;

  @override
  Widget build(BuildContext context, WidgetRef ref) => EmptyState(
        icon: Icons.forum_outlined,
        title: 'Send from your Messages app',
        text: 'This app isn\'t your default messaging app, so texts are sent from your Messages app.',
        action: address == null
            ? null
            : Column(mainAxisSize: MainAxisSize.min, children: [
                FilledButton.icon(
                  onPressed: () => ref.read(messagesAppProvider)?.open(address!, draft),
                  icon: const Icon(Icons.open_in_new),
                  label: const Text('Open Messages app'),
                ),
                if (canAllowNumber) ...[
                  const SizedBox(height: 8),
                  TextButton.icon(
                    onPressed: () => allowNumberTexts(context, ref),
                    icon: const Icon(Icons.dialpad_outlined),
                    label: const Text('Text from your Contacts++ number here'),
                  ),
                ],
              ]),
      );
}
