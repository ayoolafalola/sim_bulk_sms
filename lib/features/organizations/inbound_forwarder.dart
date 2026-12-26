import 'package:sqflite/sqflite.dart';

import '../../core/phone_numbers/phone_normalizer.dart';
import '../../platform/contacts_plus/contacts_plus_api.dart';
import '../../platform/messages/messages_service.dart';
import '../../platform/sms/sms_capability_service.dart';
import 'organization_links.dart';

/// A text that arrived on this phone.
class IncomingText {
  const IncomingText({required this.from, required this.body, required this.at, this.subId});
  final String from, body;
  final DateTime at;

  /// The SIM subscription it arrived on (Android), when known.
  final int? subId;
}

/// Which organisations [text] may be shared with, by the rules of
/// PRODUCT_SPEC §14.3.13: only from numbers the organisation texted from this
/// phone (its `shareable` list), or anything that arrived on a SIM its owner
/// said is only for the organisation. Paused links still share replies;
/// links waiting for an answer never do. Everything else stays on the phone.
List<String> organizationsFor(
  IncomingText text, {
  required List<OrgLink> links,
  required Map<String, Set<String>> shareable,
  required PhoneNormalizer normalizer,
  List<SimSubscription> sims = const [],
}) {
  final parsed = normalizer.normalize(text.from);
  final from = parsed.isValid ? parsed.e164! : null;
  return [
    for (final link in links)
      if (link.confirmed &&
          ((from != null && (shareable[link.organizationId]?.contains(from) ?? false)) ||
              (link.shareAll && _onLinkSim(link, text, sims))))
        link.organizationId,
  ];
}

/// The country to read [text]'s sender in: the country of the SIM it came
/// in on, else the one country all the phone's SIMs share, else [fallback]
/// (the default country in Send settings).
String countryFor(IncomingText text, List<SimSubscription> sims, {required String fallback}) {
  final on = sims.where((s) => s.id == text.subId).firstOrNull?.countryIso;
  if (on != null && on.length == 2) return on.toUpperCase();
  final all = {for (final s in sims) s.countryIso?.toUpperCase()};
  final only = all.length == 1 ? all.first : null;
  return only != null && only.length == 2 ? only : fallback.toUpperCase();
}

/// Whether [text] came in on the link's SIM. When that can't be told (no
/// SIM chosen, or the phone doesn't say which SIM a text came on), only a
/// phone with a single SIM counts: a second SIM's texts are never shared.
bool _onLinkSim(OrgLink link, IncomingText text, List<SimSubscription> sims) {
  if (sims.length <= 1 && (link.sim == null || text.subId == null || text.subId! < 0)) return true;
  final slot = int.tryParse(link.sim ?? '');
  if (slot == null || text.subId == null) return false;
  final sub = sims.where((s) => s.slotIndex == slot - 1).firstOrNull;
  return sub != null && sub.id == text.subId;
}

/// Shares replies to organisations' texts with their Messages++ workspace.
///
/// Texts are read from the phone's message store (Android, while
/// Messages++ is the default messaging app, which is what lets it receive
/// texts at all), from where the last look ended. Those that may be shared
/// are queued (`org_inbound_queue`) and sent to Contacts++, retried while
/// offline. Nothing else ever leaves the phone.
class InboundForwarder {
  InboundForwarder({
    required this.db,
    required this.links,
    required this.region,
    this.messages,
    this.sims,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final Database db;
  final OrganizationLinks links;
  final MessagesService? messages;

  /// The phone's default country ("NG"), to read local numbers ("0803…").
  final Future<String> Function() region;
  final Future<List<SimSubscription>> Function()? sims;
  final DateTime Function() _clock;

  static const sinceKey = 'org_inbound_since';
  static const _maxAttempts = 20;

  /// Contacts++'s own "organisation": replies to the texts Contacts++ sends
  /// from its business phone (no other phone gets this link).
  static const platformId = '00000000-0000-4000-8000-000000000c01';

  /// Set once the last [_catchUp] of replies to Contacts++'s own texts went.
  /// Forgotten on sign-out, so signing in again looks back once more; the
  /// server counts each reply once.
  static const caughtUpKey = 'org_replies_caught_up';
  static const _catchUp = Duration(days: 30);

  /// Queues and sends what may be shared, with the app open or closed. When a
  /// text has arrived, the numbers whose replies may be shared are loaded
  /// first: it may answer a text sent minutes ago. If they can't be loaded the
  /// new texts wait in the phone's message store for the next try.
  Future<int> share() async {
    if (await _catchUpDue() || await _hasNew()) {
      try {
        await links.refresh();
      } on ContactsPlusException {
        return flush();
      }
    }
    try {
      await scan();
    } catch (_) {/* the phone's messages can't be read now: next time */}
    return flush();
  }

  Future<bool> _hasNew() async {
    final since = DateTime.tryParse(await _setting(sinceKey) ?? '');
    final svc = messages;
    if (since == null || svc == null || !(await links.cached()).any((l) => l.confirmed)) return false;
    if (!await svc.isDefault()) return false;
    for (final thread in await svc.conversations()) {
      if (!thread.date.isAfter(since)) continue;
      if ((await svc.messages(thread.threadId, limit: 100)).any((m) => m.incoming && m.date.isAfter(since))) return true;
    }
    return false;
  }

  Future<bool> _catchUpDue() async =>
      await _setting(caughtUpKey) == null &&
      (await links.cached()).any((l) => l.confirmed && l.organizationId == platformId) &&
      (await messages?.isDefault() ?? false);

  /// Queues the replies to Contacts++'s own texts from the last 30 days, once:
  /// those missed while signed out or before the numbers were known.
  /// Organisations' links are left out: earlier texts are never theirs.
  Future<int> _catchUpNow() async {
    final link = (await links.cached()).where((l) => l.organizationId == platformId).toList();
    final queued = await enqueue(await _incomingSince(_clock().subtract(_catchUp), limit: 200), linked: link);
    await _setSetting(caughtUpKey, _clock().toUtc().toIso8601String());
    return queued;
  }

  Future<List<IncomingText>> _incomingSince(DateTime since, {int limit = 100}) async {
    final svc = messages!;
    return [
      for (final thread in await svc.conversations())
        if (thread.date.isAfter(since))
          for (final m in await svc.messages(thread.threadId, limit: limit))
            if (m.incoming && m.date.isAfter(since))
              IncomingText(from: m.address, body: m.body, at: m.date, subId: m.subId),
    ];
  }

  /// Looks for new texts and queues those that may be shared. Returns how many were queued.
  Future<int> scan() async {
    final linked = (await links.cached()).where((l) => l.confirmed).toList();
    final svc = messages;
    final now = _clock();
    final caughtUp = await _catchUpDue() ? await _catchUpNow() : 0;
    final since = DateTime.tryParse(await _setting(sinceKey) ?? '');
    // Starts from the first link: earlier texts are never shared.
    if (since == null || linked.isEmpty) {
      await _setSetting(sinceKey, now.toUtc().toIso8601String());
      return caughtUp;
    }
    if (svc == null || !await svc.isDefault()) return 0;
    final texts = await _incomingSince(since);
    final queued = await enqueue(texts, linked: linked);
    final latest = texts.fold<DateTime>(since, (a, t) => t.at.isAfter(a) ? t.at : a);
    await _setSetting(sinceKey, latest.toUtc().toIso8601String());
    return caughtUp + queued;
  }

  /// Queues the texts that may be shared, each once per organisation.
  Future<int> enqueue(List<IncomingText> texts, {List<OrgLink>? linked}) async {
    if (texts.isEmpty) return 0;
    final all = linked ?? await links.cached();
    final shareable = await links.shareableNumbers();
    final fallback = (await region()).toUpperCase();
    final normalizers = <String, PhoneNormalizer>{};
    final subs = await sims?.call() ?? const <SimSubscription>[];
    var queued = 0;
    for (final t in texts) {
      if (t.body.trim().isEmpty) continue;
      // The SIM's own country reads its local numbers best; else Send settings'.
      var iso = countryFor(t, subs, fallback: fallback);
      PhoneNormalizer normalizer;
      try {
        normalizer = normalizers[iso] ??= PhoneNormalizer(iso);
      } on ArgumentError {
        iso = fallback;
        normalizer = normalizers[iso] ??= PhoneNormalizer(iso);
      }
      for (final org in organizationsFor(t, links: all, shareable: shareable, normalizer: normalizer, sims: subs)) {
        final id = await db.insert(
            'org_inbound_queue',
            {
              'organization_id': org,
              'sender': t.from,
              'body': t.body.length > 2000 ? t.body.substring(0, 2000) : t.body,
              'received_at': t.at.toUtc().toIso8601String(),
              'country_iso': iso,
            },
            conflictAlgorithm: ConflictAlgorithm.ignore);
        if (id > 0) queued++;
      }
    }
    return queued;
  }

  /// Sends what is queued. Kept while Contacts++ can't be reached; dropped
  /// when it refuses them (no longer linked) or after many tries.
  Future<int> flush() async {
    var sent = 0;
    while (true) {
      final rows = await db.query('org_inbound_queue', orderBy: 'id', limit: 200);
      if (rows.isEmpty) return sent;
      final ids = [for (final r in rows) r['id'] as int];
      try {
        await links.transport.inbound([
          for (final r in rows)
            {
              'organization_id': r['organization_id'],
              'from': r['sender'],
              'body': r['body'],
              'received_at': r['received_at'],
              if (r['country_iso'] != null) 'country_iso': r['country_iso'],
            },
        ]);
      } on ContactsPlusException catch (e) {
        if (e.offline || (e.statusCode ?? 0) >= 500 || e.statusCode == 429 || e.statusCode == 401) {
          await db.rawUpdate('UPDATE org_inbound_queue SET attempts = attempts + 1 WHERE id IN (${ids.join(',')})');
          await db.delete('org_inbound_queue', where: 'attempts >= ?', whereArgs: [_maxAttempts]);
          return sent;
        }
        // Refused (e.g. the link is gone): not sent again.
      }
      await db.delete('org_inbound_queue', where: 'id IN (${ids.join(',')})');
      sent += rows.length;
    }
  }

  Future<String?> _setting(String key) async =>
      (await db.query('app_settings', where: 'key = ?', whereArgs: [key])).firstOrNull?['value'] as String?;

  Future<void> _setSetting(String key, String value) =>
      db.insert('app_settings', {'key': key, 'value': value}, conflictAlgorithm: ConflictAlgorithm.replace);
}
