import 'package:sqflite/sqflite.dart';

import '../../core/phone_numbers/phone_normalizer.dart';
import '../../data/repositories/campaign_repository.dart';
import '../../platform/messages/messages_service.dart';
import 'reply_words.dart';

/// One person's answer to one campaign: the text they were sent and what
/// they wrote after it.
class CampaignReply {
  const CampaignReply({
    required this.threadId,
    required this.name,
    required this.phone,
    required this.sent,
    required this.sentAt,
    required this.replies,
    this.unread = 0,
    this.stopped = false,
  });
  final int threadId;
  final String name, phone, sent;
  final DateTime sentAt;

  /// Oldest first, never empty.
  final List<StoredMessage> replies;
  final int unread;

  /// Their last word on it was STOP.
  final bool stopped;
  StoredMessage get latest => replies.last;
}

/// A campaign (or every day's texts of one API kind) that people answered.
class RepliedCampaign {
  const RepliedCampaign({required this.key, required this.campaignId, required this.name, required this.people});

  /// See [CampaignRepository.groupKeySql].
  final String key, name;

  /// Its latest campaign that was answered.
  final int campaignId;

  /// Latest reply first, never empty.
  final List<CampaignReply> people;
  int get unread => people.fold(0, (n, p) => n + (p.unread > 0 ? 1 : 0));
  DateTime get latestAt => people.first.latest.date;
}

/// Finds the replies to campaigns in the phone's own message store (Android,
/// while Messages++ is the default messaging app). Nothing leaves the phone.
///
/// A reply belongs to the last campaign text sent to that number before it.
class CampaignReplies {
  CampaignReplies({required this.campaigns, required this.messages});
  final CampaignRepository campaigns;
  final MessagesService messages;

  static const _perThread = 200;
  static const _atOnce = 8;

  /// Conversations already read, so only changed ones are read again.
  final _read = <int, ({DateTime date, String snippet, int unread, List<StoredMessage> incoming})>{};

  Future<List<RepliedCampaign>> load(List<ConversationSummary> conversations, PhoneNormalizer normalizer) async {
    final sends = await campaigns.sentTexts();
    if (sends.isEmpty) return const [];
    final byPhone = <String, List<CampaignSend>>{};
    for (final s in sends) {
      (byPhone[s.phone] ??= []).add(s); // oldest first, as read
    }
    final threads = <({ConversationSummary c, List<CampaignSend> sends})>[];
    for (final c in conversations) {
      if (c.addresses.length != 1) continue;
      final to = byPhone[normalizer.normalize(c.addresses.first).e164 ?? c.addresses.first];
      if (to != null && !c.date.isBefore(to.first.at)) threads.add((c: c, sends: to));
    }
    final found = <String, List<({CampaignSend send, CampaignReply reply})>>{};
    for (var i = 0; i < threads.length; i += _atOnce) {
      final page = threads.skip(i).take(_atOnce).toList();
      final incoming = await Future.wait([for (final t in page) _incoming(t.c)]);
      for (var j = 0; j < page.length; j++) {
        for (final r in repliesIn(page[j].c, incoming[j], page[j].sends)) {
          (found[r.send.groupKey] ??= []).add(r);
        }
      }
    }
    final out = <RepliedCampaign>[];
    for (final e in found.entries) {
      // Someone texted several times by one kind of API message shows once,
      // with their latest reply and the text it answers.
      final people = <String, ({CampaignSend send, CampaignReply reply})>{};
      for (final r in e.value) {
        final other = people[r.reply.phone];
        if (other == null || r.reply.latest.date.isAfter(other.reply.latest.date)) people[r.reply.phone] = r;
      }
      final list = people.values.toList()..sort((a, b) => b.reply.latest.date.compareTo(a.reply.latest.date));
      out.add(RepliedCampaign(
          key: e.key,
          campaignId: list.map((r) => r.send.campaignId).reduce((a, b) => a > b ? a : b),
          name: list.first.send.campaignName,
          people: [for (final r in list) r.reply]));
    }
    return out..sort((a, b) => b.latestAt.compareTo(a.latestAt));
  }

  Future<List<StoredMessage>> _incoming(ConversationSummary c) async {
    final known = _read[c.threadId];
    if (known != null && known.date == c.date && known.snippet == c.snippet && known.unread == c.unread) {
      return known.incoming;
    }
    final incoming = [
      for (final m in await messages.messages(c.threadId, limit: _perThread))
        if (m.incoming) m
    ];
    _read[c.threadId] = (date: c.date, snippet: c.snippet, unread: c.unread, incoming: incoming);
    return incoming;
  }

  /// Splits one person's incoming texts between the campaign texts they were
  /// sent. Both lists are oldest first.
  static List<({CampaignSend send, CampaignReply reply})> repliesIn(
      ConversationSummary c, List<StoredMessage> incoming, List<CampaignSend> sends) {
    final bySend = <int, List<StoredMessage>>{};
    ReplyWord? word;
    for (final m in incoming) {
      final i = sends.lastIndexWhere((s) => !s.at.isAfter(m.date));
      if (i < 0) continue; // written before any campaign
      (bySend[i] ??= []).add(m);
      word = replyWord(m.body) ?? word;
    }
    // The newest incoming texts are the unread ones.
    final unread = {for (final m in incoming.skip((incoming.length - c.unread).clamp(0, incoming.length))) m.id};
    return [
      for (final e in bySend.entries)
        (
          send: sends[e.key],
          reply: CampaignReply(
            threadId: c.threadId,
            name: (c.name?.trim().isNotEmpty ?? false) ? c.name! : sends[e.key].recipientName,
            phone: sends[e.key].phone,
            sent: sends[e.key].body,
            sentAt: sends[e.key].at,
            replies: e.value,
            unread: e.value.where((m) => unread.contains(m.id)).length,
            stopped: word == ReplyWord.stop,
          ),
        ),
    ];
  }
}

/// Puts people who replied STOP to a campaign on this phone's "do not text"
/// list, and takes them off when they reply START. Works signed out too.
class ReplyStops {
  ReplyStops({
    required this.db,
    required this.campaigns,
    required this.messages,
    required this.region,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final Database db;
  final CampaignRepository campaigns;
  final MessagesService? messages;
  final Future<String> Function() region;
  final DateTime Function() _clock;

  static const sinceKey = 'reply_stops_since';

  /// Why a number is on the list, next to "added manually".
  static const reason = 'reply_stop';
  static const _firstLook = Duration(days: 30);

  /// Reads the texts that arrived since the last look (the first time, the
  /// last 30 days). A number you take off the list yourself stays off until
  /// a new STOP. Returns how many numbers were added.
  Future<int> apply() async {
    final svc = messages;
    if (svc == null || !await svc.isDefault()) return 0;
    final row = (await db.query('app_settings', where: 'key = ?', whereArgs: [sinceKey])).firstOrNull;
    final since = DateTime.tryParse(row?['value'] as String? ?? '') ?? _clock().subtract(_firstLook);
    final threads = (await svc.conversations()).where((c) => c.addresses.length == 1 && c.date.isAfter(since)).toList();
    var latest = since;
    var added = 0;
    if (threads.isNotEmpty) {
      final normalizer = PhoneNormalizer((await region()).toUpperCase());
      final first = <String, DateTime>{};
      for (final s in await campaigns.sentTexts()) {
        first.putIfAbsent(s.phone, () => s.at);
      }
      for (final c in threads) {
        final phone = normalizer.normalize(c.addresses.first).e164;
        ReplyWord? word;
        for (final m in await svc.messages(c.threadId)) {
          if (!m.incoming || !m.date.isAfter(since)) continue;
          if (m.date.isAfter(latest)) latest = m.date;
          final texted = phone == null ? null : first[phone];
          if (texted != null && !m.date.isBefore(texted)) word = replyWord(m.body) ?? word;
        }
        if (word == ReplyWord.stop && await _stop(phone!)) added++;
        if (word == ReplyWord.start) {
          await db.delete('suppression_list',
              where: 'phone_number_normalized = ? AND reason = ?', whereArgs: [phone, reason]);
        }
      }
    }
    if (row == null || latest.isAfter(since)) {
      await db.insert('app_settings', {'key': sinceKey, 'value': latest.toUtc().toIso8601String()},
          conflictAlgorithm: ConflictAlgorithm.replace);
    }
    return added;
  }

  Future<bool> _stop(String phone) => db.transaction((txn) async {
        final now = DateTime.now().toUtc().toIso8601String();
        final id = await txn.insert(
            'suppression_list', {'phone_number_normalized': phone, 'reason': reason, 'created_at': now},
            conflictAlgorithm: ConflictAlgorithm.ignore);
        // Texts still waiting to go to them don't. Those sent for Contacts++
        // or an organisation (no signature) follow the server's own list.
        await txn.rawUpdate('''
          UPDATE campaign_recipients SET status = 'cancelled', last_error_code = 'opted_out',
            last_error_message = 'They replied STOP', updated_at = ?
          WHERE phone_number_snapshot = ? AND channel = 'sms' AND status = 'pending'
            AND campaign_id IN (SELECT id FROM campaigns WHERE signature_off = 0)''', [now, phone]);
        return id > 0;
      });
}
