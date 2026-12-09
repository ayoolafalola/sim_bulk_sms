import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/sending_providers.dart';
import '../../app/settings_providers.dart';
import '../../platform/contacts_plus/contacts_chat_service.dart';
import '../../platform/contacts_plus/contacts_number_service.dart';
import '../../platform/messages/messages_service.dart';
import 'chats_providers.dart';

/// Where a message (or a conversation's latest message) came from: the SIM,
/// a Contacts++ chat, or a text on your Contacts++ number.
enum MessageSource { sms, chat, number }

/// One person in the merged "All" list: their texts, their Contacts++ chat,
/// their texts on your Contacts++ number, or any of these together.
class MergedEntry {
  const MergedEntry({this.text, this.chat, this.number});
  final ConversationSummary? text;
  final ChatSummary? chat;
  final NumberThread? number;

  static final _never = DateTime.fromMillisecondsSinceEpoch(0);

  DateTime get date => [text?.date, chat?.lastMessageAt, number?.lastAt]
      .whereType<DateTime>()
      .fold(_never, (a, b) => b.isAfter(a) ? b : a);

  /// The source of the newest message.
  MessageSource get latestSource {
    final latest = date;
    if (number?.lastAt != null && number!.lastAt == latest) return MessageSource.number;
    if (chat?.lastMessageAt != null && chat!.lastMessageAt == latest) return MessageSource.chat;
    if (text != null) return MessageSource.sms;
    return chat != null ? MessageSource.chat : MessageSource.number;
  }

  /// The phone's name for them first (it is the person's own address book), else Contacts++.
  String get title =>
      text?.name?.trim().isNotEmpty == true ? text!.title : (chat?.title ?? text?.title ?? number?.other ?? '');

  String get snippet => switch (latestSource) {
        MessageSource.chat => '${chat!.lastMessageIsMine ? 'You: ' : ''}${chat!.lastMessage ?? ''}',
        MessageSource.number =>
          '${number!.lastIncoming ? '' : 'You: '}${(number!.last ?? '').isEmpty ? 'Photo or file' : number!.last}',
        MessageSource.sms => text!.snippet,
      };

  int get unread => (text?.unread ?? 0) + (chat?.unread ?? 0) + (number?.unread ?? 0);

  bool get both => text != null && chat != null;
}

/// Combines text threads, chats and texts on your Contacts++ number into one
/// list, newest first. A one-to-one text thread and a chat are the same
/// person when the thread's number belongs to the chat's Contacts++ member;
/// a number thread joins the text thread with the same number
/// ([e164ForThread]), the newest when there are several, else the chat with
/// the Contacts++ member who has that number ([chatUserForNumber]). Pure, for tests.
List<MergedEntry> mergeInbox(
    List<ConversationSummary> texts, List<ChatSummary> chats, Map<int, String> chatUserForThread,
    {List<NumberThread> numberThreads = const [],
    Map<int, String> e164ForThread = const {},
    Map<String, String> chatUserForNumber = const {}}) {
  final numberByOther = <String, NumberThread>{};
  for (final n in numberThreads) {
    final had = numberByOther[n.other];
    if (had == null || (n.lastAt ?? DateTime(0)).isAfter(had.lastAt ?? DateTime(0))) numberByOther[n.other] = n;
  }
  final usedNumbers = <String>{};
  final chatByUser = <String, ChatSummary>{
    for (final c in chats)
      if (c.otherUserId != null) c.otherUserId!: c,
  };
  final used = <String>{};
  final entries = <MergedEntry>[];
  for (final t in texts) {
    final user = chatUserForThread[t.threadId];
    final chat = user == null || used.contains(user) ? null : chatByUser[user];
    if (chat != null) used.add(chat.otherUserId!);
    final e164 = e164ForThread[t.threadId];
    final number = e164 == null || usedNumbers.contains(e164) ? null : numberByOther[e164];
    if (number != null) usedNumbers.add(e164!);
    entries.add(MergedEntry(text: t, chat: chat, number: number));
  }
  final numberForUser = <String, String>{
    for (final e in chatUserForNumber.entries)
      if (numberByOther.containsKey(e.key) && !usedNumbers.contains(e.key)) e.value: e.key,
  };
  for (final c in chats) {
    if (c.otherUserId != null && used.contains(c.otherUserId)) continue;
    final e164 = c.otherUserId == null ? null : numberForUser[c.otherUserId];
    final number = e164 == null || usedNumbers.contains(e164) ? null : numberByOther[e164];
    if (number != null) usedNumbers.add(e164!);
    entries.add(MergedEntry(chat: c, number: number));
  }
  for (final e in numberByOther.entries) {
    if (!usedNumbers.contains(e.key)) entries.add(MergedEntry(number: e.value));
  }
  entries.sort((a, b) => b.date.compareTo(a.date));
  return entries;
}

/// Thread id → Contacts++ member id, for one-to-one text threads whose number
/// is on Contacts++ (looked up in batches and cached for hours by the service).
final chatUserForThreadProvider = FutureProvider<Map<int, String>>((ref) async {
  final texts = await ref.watch(conversationsProvider.future);
  final chats = ref.watch(chatsProvider).valueOrNull ?? const <ChatSummary>[];
  if (texts.isEmpty || chats.isEmpty) return const {};
  final normalizer = ref.watch(phoneNormalizerProvider);
  final numberOf = <int, String>{};
  for (final t in texts) {
    if (t.addresses.length != 1) continue;
    final e164 = normalizer.normalize(t.addresses.single).e164;
    if (e164 != null) numberOf[t.threadId] = e164;
  }
  final reach = await ref.watch(contactsChatServiceProvider).reachability(numberOf.values.toSet());
  return {
    for (final e in numberOf.entries)
      if (reach[e.value] != null) e.key: reach[e.value]!.userId,
  };
});

/// Conversations on your Contacts++ numbers (none when you have none,
/// signed out or offline). Re-read with the messages and the numbers.
final numberThreadsProvider = FutureProvider<List<NumberThread>>((ref) async {
  ref.watch(messagesVersionProvider);
  final texting = await ref.watch(numberTextingProvider.future);
  if (texting == null || texting.numbers.isEmpty) return const [];
  try {
    return await ref.watch(contactsNumberServiceProvider).threads();
  } catch (_) {
    return const [];
  }
});

/// Number on your Contacts++ number's conversations → Contacts++ member, for
/// those with no text thread here, so their chat and texts share one row.
final chatUserForNumberProvider = FutureProvider<Map<String, String>>((ref) async {
  final numberThreads = await ref.watch(numberThreadsProvider.future);
  final chats = ref.watch(chatsProvider).valueOrNull ?? const <ChatSummary>[];
  if (numberThreads.isEmpty || chats.isEmpty) return const {};
  try {
    final reach = await ref.watch(contactsChatServiceProvider).reachability({for (final n in numberThreads) n.other});
    return {
      for (final e in reach.entries)
        if (e.value != null) e.key: e.value!.userId,
    };
  } catch (_) {
    return const {};
  }
});

/// The merged list: texts, chats and your Contacts++ number's conversations
/// (on phones that can't read texts, chats and the number's conversations).
final mergedInboxProvider = Provider<AsyncValue<List<MergedEntry>>>((ref) {
  final texts = ref.watch(conversationsProvider);
  final chats = ref.watch(chatsProvider);
  final links = ref.watch(chatUserForThreadProvider).valueOrNull ?? const <int, String>{};
  final numberThreads = ref.watch(numberThreadsProvider).valueOrNull ?? const <NumberThread>[];
  if (texts.isLoading && !texts.hasValue) return const AsyncLoading();
  if (texts.hasError && chats.hasError) return AsyncError(texts.error!, texts.stackTrace ?? StackTrace.current);
  final normalizer = ref.watch(phoneNormalizerProvider);
  final e164 = <int, String>{
    if (numberThreads.isNotEmpty)
      for (final t in texts.valueOrNull ?? const <ConversationSummary>[])
        if (t.addresses.length == 1 && normalizer.normalize(t.addresses.single).e164 != null)
          t.threadId: normalizer.normalize(t.addresses.single).e164!,
  };
  return AsyncData(mergeInbox(texts.valueOrNull ?? const [], chats.valueOrNull ?? const [], links,
      numberThreads: numberThreads,
      e164ForThread: e164,
      chatUserForNumber: ref.watch(chatUserForNumberProvider).valueOrNull ?? const {}));
});

/// The Contacts++ chat for a text thread, when that person is on Contacts++
/// and you already chat (for opening a thread with both in one timeline).
final chatForThreadProvider = Provider.family<ChatSummary?, int>((ref, threadId) {
  final user = ref.watch(chatUserForThreadProvider).valueOrNull?[threadId];
  if (user == null) return null;
  return (ref.watch(chatsProvider).valueOrNull ?? const <ChatSummary>[])
      .where((c) => c.otherUserId == user)
      .firstOrNull;
});
