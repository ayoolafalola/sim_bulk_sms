import 'package:sqflite/sqflite.dart';

import '../../data/repositories/attempt_repository.dart';
import '../../data/repositories/campaign_repository.dart';
import '../../domain/services/campaign_planner.dart';
import '../../platform/contacts_plus/contacts_plus_api.dart';
import '../../platform/contacts_plus/contacts_plus_auth.dart';
import '../../platform/sms/sms_capability_service.dart';
import '../../domain/models/send_settings.dart';
import '../replies/campaign_replies.dart';
import '../sms_sending/sim_health.dart';

/// Talks to Contacts++ for the phone relay. Abstract for tests.
abstract interface class RelayTransport {
  /// Claims the texts waiting for this phone; with [priorityOnly], only the
  /// ones that can't wait behind others.
  Future<List<RelayBatch>> claim({bool priorityOnly = false});
  Future<void> report(List<Map<String, dynamic>> results);

  /// Asks before texts that didn't go are sent again by hand, so Contacts++
  /// doesn't also send them: why each shouldn't go, or null when it may.
  /// Throws when Contacts++ can't be asked.
  Future<Map<String, String?>> takeBack(List<String> jobIds);

  /// Tells Contacts++ which SIMs this phone has ([{slot: 1, label: "MTN NG"}]),
  /// so the web can offer them. Never the SIM's number.
  Future<void> reportSims(List<Map<String, Object?>> sims);
}

class RelayJob {
  const RelayJob({required this.id, required this.to, required this.body, this.name});
  final String id, to, body;
  final String? name;
}

/// The organisation a batch is sent for (PRODUCT_SPEC §14.3.13).
class RelayOrganization {
  const RelayOrganization({required this.id, required this.name});
  final String id, name;
}

class RelayBatch {
  const RelayBatch(
      {required this.id,
      required this.jobs,
      this.name,
      this.source = 'web',
      this.signature = true,
      this.sim,
      this.priority = false,
      this.organization});
  final String id, source;
  final String? name;

  /// The SIM chosen on the web: "all", a slot ("2"), or null for Send settings.
  final String? sim;

  /// False only for Comeriver's own texts (receipts, invitations, codes from
  /// its business phone), which go without the free app's signature.
  /// Organisations' texts go without the signature too.
  final bool signature;

  /// Contacts++'s own sign-in codes and urgent texts.
  final bool priority;
  final List<RelayJob> jobs;

  /// Set when the texts are an organisation's, sent from this phone because
  /// its owner linked it ("For St Mary's Choir").
  final RelayOrganization? organization;
}

/// What relayed texts are called in Messages++: "For St Mary's Choir",
/// "From the web · Choir"…
String relayCampaignName(RelayBatch batch) {
  final org = batch.organization;
  final label = org != null
      ? 'For ${org.name.trim().isEmpty ? 'your organisation' : org.name.trim()}'
      : switch (batch.source) {
          'api' => 'API',
          'contacts' => 'Contacts++',
          _ => 'From the web',
        };
  final name = batch.name?.trim() ?? '';
  return name.isEmpty || name == org?.name.trim() ? label : '$label · $name';
}

class ContactsRelayTransport implements RelayTransport {
  ContactsRelayTransport(this._auth, {this.installationId});
  final ContactsPlusAuth _auth;

  /// Names this phone, so its next sign-in is known to be the same one.
  final Future<String?> Function()? installationId;

  @override
  Future<List<RelayBatch>> claim({bool priorityOnly = false}) async {
    final token = await _auth.accessToken();
    if (token == null) return const [];
    // "redelivery": claims of ours that never reported come back too (claim
    // below skips the ones this phone already holds).
    final installation = await installationId?.call();
    final data = (await _auth.api.post(
        '/messages-plus/relay/claim',
        {
          'redelivery': true,
          if (priorityOnly) 'priority_only': true,
          if (installation != null) 'installation_id': installation,
        },
        token: token))['data'] as Map;
    return [
      for (final b in (data['batches'] as List).cast<Map>())
        RelayBatch(
          id: '${b['batch_id']}',
          name: b['name'] as String?,
          source: '${b['source'] ?? 'web'}',
          signature: b['signature'] != false,
          priority: b['priority'] == true,
          sim: switch (b['sim']) { final String s when s.isNotEmpty => s, _ => null },
          organization: switch (b['organization']) {
            final Map o when o['id'] != null => RelayOrganization(id: '${o['id']}', name: '${o['name'] ?? ''}'),
            _ => null,
          },
          jobs: [
            for (final j in (b['jobs'] as List).cast<Map>())
              RelayJob(id: '${j['id']}', to: '${j['to']}', body: '${j['body']}', name: j['name'] as String?),
          ],
        ),
    ];
  }

  @override
  Future<void> report(List<Map<String, dynamic>> results) async {
    final token = await _auth.accessToken();
    if (results.isEmpty) return;
    // Not told: they are kept to tell after signing in.
    if (token == null) throw const ContactsPlusException('Not signed in to Contacts++.');
    await _auth.api.post('/messages-plus/relay/results', {'results': results}, token: token);
  }

  @override
  Future<Map<String, String?>> takeBack(List<String> jobIds) async {
    final token = await _auth.accessToken();
    if (token == null) throw const ContactsPlusException('Not signed in to Contacts++.');
    final data = (await _auth.api.post('/messages-plus/relay/retries', {'ids': jobIds}, token: token))['data'] as Map;
    return {
      for (final r in (data['results'] as List).cast<Map>())
        '${r['id']}': r['ok'] == true ? null : '${r['reason'] ?? 'unknown'}',
    };
  }

  @override
  Future<void> reportSims(List<Map<String, Object?>> sims) async {
    final token = await _auth.accessToken();
    if (token == null) return;
    await _auth.api.put('/messages-plus/relay/sims', {'sims': sims}, token: token);
  }
}

/// Texts written on the web, sent from this phone.
///
/// Claimed texts become an ordinary campaign ("From the web · …"; one per
/// kind a day, since Contacts++ queues its texts one at a time), so they go
/// through the same pipeline as a campaign made here: Contacts++
/// chats first, then the SIM, with the send limits, delays and opt-out list.
/// Opted-out numbers are never texted and are reported as `opted_out`.
class RelayRunner {
  RelayRunner(
      {required this.db, required this.transport, required this.campaigns, this.signInId, String Function()? platform})
      : _platform = platform ?? (() => 'android');

  final Database db;
  final RelayTransport transport;
  final CampaignRepository campaigns;

  /// Which sign-in this is (ContactsPlusAuth.signInId); null when signed out.
  final Future<String?> Function()? signInId;
  final String Function() _platform;
  static const _toldKey = 'relay_told_sign_in';

  /// Claims waiting texts and makes campaigns of them. Returns the new
  /// campaign ids (ready to send).
  Future<List<int>> claim({bool priorityOnly = false}) async {
    final List<RelayBatch> batches;
    try {
      batches = await transport.claim(priorityOnly: priorityOnly);
    } on ContactsPlusException {
      return const [];
    }
    final suppressed = {
      for (final r in await db.query('suppression_list')) r['phone_number_normalized'] as String,
      for (final r in await db.query('contacts', columns: ['phone_normalized'], where: "consent_status = 'opted_out'"))
        if (r['phone_normalized'] != null) r['phone_normalized'] as String,
    };
    // People who replied STOP to a campaign here. Contacts++'s own texts and
    // organisations' follow the server's list instead: it reads the same
    // replies, and a sign-in code someone asks for still has to reach them.
    final repliedStop = {
      for (final r in await db.query('suppression_list', where: 'reason = ?', whereArgs: [ReplyStops.reason]))
        r['phone_number_normalized'] as String,
    };
    // Texts this phone already holds (handed out again by the server because
    // their result wasn't reported yet): never a second campaign for them.
    final held = {
      for (final r in await db.query('relay_links', columns: ['job_id'])) r['job_id'] as String
    };
    // Organisations this phone's owner paused or unlinked here: their texts
    // wait (the server stops handing them out too; this covers a race).
    final stopped = {
      for (final r in await db.query('org_links', columns: ['organization_id'], where: 'paused = 1 OR confirmed = 0'))
        r['organization_id'] as String,
    };
    final created = <int>[];
    final optedOut = <Map<String, dynamic>>[];
    for (final batch in batches) {
      final fresh = [
        for (final j in batch.jobs)
          if (!held.contains(j.id)) j
      ];
      bool blocked(RelayJob j) =>
          suppressed.contains(j.to) && (batch.signature || !repliedStop.contains(j.to));
      final keep = [
        for (final j in fresh)
          if (!blocked(j)) j
      ];
      optedOut.addAll([
        for (final j in fresh)
          if (blocked(j)) {'id': j.id, 'status': 'opted_out', 'error_code': 'opted_out'},
      ]);
      if (keep.isEmpty) continue;
      final name = relayCampaignName(batch);
      final recipients = [
        for (final j in keep) SnapshotRecipient(name: j.name ?? j.to, phoneE164: j.to, renderedMessage: j.body),
      ];
      // Contacts++ queues its texts one at a time: the day's texts of one
      // kind go into one campaign instead of a campaign each.
      final priority =
          !batch.signature && (batch.priority || AttemptRepository.urgentCampaigns.contains(name));
      final today = await _todays(name, signatureOff: !batch.signature, sim: batch.sim, priority: priority);
      final int id;
      final List<int> rowIds;
      if (today != null) {
        id = today.id;
        rowIds = await campaigns.appendRecipients(id, recipients);
      } else {
        id = await campaigns.createDraft(name: name, template: keep.first.body, platform: _platform());
        if (!batch.signature) await campaigns.setSignatureOff(id);
        if (priority) await campaigns.setPriority(id);
        if (batch.sim != null) await campaigns.setSimChoice(id, batch.sim);
        await campaigns.saveSnapshot(id, recipients);
        // saveSnapshot keeps the order.
        rowIds = [
          for (final r in await db.query('campaign_recipients',
              columns: ['id'], where: 'campaign_id = ?', whereArgs: [id], orderBy: 'id'))
            r['id'] as int,
        ];
      }
      final now = DateTime.now().toUtc().toIso8601String();
      final b = db.batch();
      for (var i = 0; i < keep.length && i < rowIds.length; i++) {
        b.insert(
            'relay_links',
            {
              'job_id': keep[i].id,
              'campaign_recipient_id': rowIds[i],
              'created_at': now,
              'organization_id': batch.organization?.id,
            },
            conflictAlgorithm: ConflictAlgorithm.ignore);
      }
      await b.commit(noResult: true);
      if (batch.organization != null && stopped.contains(batch.organization!.id)) {
        await pauseForOrganization(db, batch.organization!.id);
        continue;
      }
      // One that is sending picks the new texts up itself (the sender checks
      // for more before it finishes); asking to start it again would fail.
      if (today?.running != true && !created.contains(id)) created.add(id);
    }
    if (optedOut.isNotEmpty) {
      try {
        await transport.report(optedOut);
      } on ContactsPlusException {
        // Not linked locally, so not retried: the server expires them.
      }
    }
    return created;
  }

  /// Today's campaign of relayed texts with this name and SIM choice, if it
  /// can still take more: not cancelled, and not waiting for your taps.
  Future<({int id, bool running})?> _todays(String name, 
      {required bool signatureOff, String? sim, required bool priority}) async {
    final now = DateTime.now();
    final startOfDay = DateTime(now.year, now.month, now.day).toUtc().toIso8601String();
    final rows = await db.rawQuery('''
      SELECT c.id, c.status FROM campaigns c
      WHERE c.name = ? AND c.signature_off = ? AND c.sim_choice IS ? AND c.priority = ? AND c.schedule_id IS NULL AND c.created_at >= ?
        AND c.status NOT IN ('draft', 'cancelled', 'awaiting_user_action')
        AND EXISTS (SELECT 1 FROM campaign_recipients r JOIN relay_links l ON l.campaign_recipient_id = r.id
          WHERE r.campaign_id = c.id)
      ORDER BY c.id DESC LIMIT 1''', [name, signatureOff ? 1 : 0, sim, priority ? 1 : 0, startOfDay]);
    if (rows.isEmpty) return null;
    return (id: rows.first['id'] as int, running: rows.first['status'] == 'running');
  }

  /// Campaigns made from claimed texts that never started sending (the phone
  /// or app stopped in between). The server will not hand these texts out
  /// again, so they are sent from here.
  Future<List<int>> unstarted() async => [
        for (final r in await db.rawQuery('''
          SELECT DISTINCT c.id FROM relay_links l
          JOIN campaign_recipients r ON r.id = l.campaign_recipient_id
          JOIN campaigns c ON c.id = r.campaign_id
          WHERE c.status = 'ready' AND l.reported = 'claimed' ORDER BY c.id''')) r['id'] as int,
      ];

  /// Tells Contacts++ what happened to each text since the last report. The
  /// first time after signing in, the last 30 days are told again: results
  /// from around a sign-out may not have been taken (repeats are ignored).
  Future<int> reportResults() async {
    final signIn = await signInId?.call();
    final told = signIn == null
        ? null
        : (await db.query('app_settings', where: 'key = ?', whereArgs: [_toldKey])).firstOrNull?['value'] as String?;
    final again = signIn != null && signIn != told;
    final since = DateTime.now().toUtc().subtract(const Duration(days: 30)).toIso8601String();
    final rows = await db.rawQuery('''
      SELECT l.job_id, l.reported, l.created_at, r.status, r.last_error_code, r.last_error_message, r.last_sim,
        (SELECT a.platform FROM send_attempts a WHERE a.campaign_recipient_id = r.id
          ORDER BY a.attempt_number DESC LIMIT 1) AS platform
      FROM relay_links l JOIN campaign_recipients r ON r.id = l.campaign_recipient_id''');
    final results = <Map<String, dynamic>>[];
    for (final r in rows) {
      final status = switch (r['status']) {
        'sent' => 'sent',
        'delivered' => 'delivered',
        'failed' => 'failed',
        'cancelled' => 'cancelled',
        _ => null, // still on its way, or unknown until resolved
      };
      final repeat = again && '${r['created_at']}'.compareTo(since) >= 0;
      if (status == null || (status == r['reported'] && !repeat)) continue;
      // The server needs "sent" before "delivered".
      if (status == 'delivered' && (repeat || r['reported'] == 'claimed')) {
        results.add({'id': r['job_id'], 'status': 'sent', 'channel': _channel(r['platform'])});
      }
      results.add({
        'id': r['job_id'],
        'status': status,
        'channel': _channel(r['platform']),
        if (r['last_error_code'] != null && status == 'failed') 'error_code': _cut('${r['last_error_code']}', 40),
        // Why, in words, so staff can follow a failing number or SIM up.
        if (r['last_error_message'] != null && status == 'failed') 'error': _cut('${r['last_error_message']}', 255),
        // Which SIM it went from ("SIM 1 · MTN NG"), to track each SIM's sending.
        if (r['last_sim'] != null) 'sim': _cut('${r['last_sim']}', 60),
      });
    }
    for (var i = 0; i < results.length; i += 500) {
      await transport.report(results.sublist(i, (i + 500).clamp(0, results.length)));
    }
    final b = db.batch();
    for (final r in results) {
      b.update('relay_links', {'reported': r['status']}, where: 'job_id = ?', whereArgs: [r['id']]);
    }
    if (again) {
      b.insert('app_settings', {'key': _toldKey, 'value': signIn}, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await b.commit(noResult: true);
    return results.length;
  }

  /// Before [recipientIds] are sent again by hand: which of them came from
  /// Contacts++, and why it says not to send one (null: go ahead, its own
  /// retry is off and the result counts there). Others aren't in the answer.
  /// Throws when it can't be asked.
  Future<Map<int, String?>> takeBack(List<int> recipientIds) async {
    final jobs = <String, int>{};
    for (var i = 0; i < recipientIds.length; i += 500) {
      final some = recipientIds.sublist(i, (i + 500).clamp(0, recipientIds.length));
      for (final r in await db.query('relay_links',
          columns: ['job_id', 'campaign_recipient_id'],
          where: 'campaign_recipient_id IN (${List.filled(some.length, '?').join(',')})',
          whereArgs: some)) {
        jobs[r['job_id'] as String] = r['campaign_recipient_id'] as int;
      }
    }
    final ids = jobs.keys.toList(), out = <int, String?>{};
    for (var i = 0; i < ids.length; i += 200) {
      final some = ids.sublist(i, (i + 200).clamp(0, ids.length));
      final answers = await transport.takeBack(some);
      for (final id in some) {
        final reason = answers.containsKey(id) ? answers[id] : 'unknown';
        out[jobs[id]!] = reason;
        if (reason == null) {
          await db.update('relay_links', {'reported': 'claimed'}, where: 'job_id = ?', whereArgs: [id]);
        }
      }
    }
    return out;
  }

  /// The people in this campaign whose text came from Contacts++.
  Future<Set<int>> fromContacts(int campaignId) async => {
        for (final r in await db.rawQuery(
            'SELECT l.campaign_recipient_id AS id FROM relay_links l '
            'JOIN campaign_recipients r ON r.id = l.campaign_recipient_id WHERE r.campaign_id = ?',
            [campaignId]))
          r['id'] as int,
      };

  static String? _lastSims;

  /// Stops this phone's texts for an organisation (its link paused here):
  /// campaigns of its texts that are waiting or sending pause after the
  /// current text, marked so resuming the link carries them on.
  static Future<void> pauseForOrganization(DatabaseExecutor db, String organizationId) => db.rawUpdate('''
      UPDATE campaigns SET status = 'paused', paused_reason = 'organization', resume_at = NULL, updated_at = ?
      WHERE status IN ('ready', 'running', 'awaiting_user_action') AND id IN (
        SELECT r.campaign_id FROM relay_links l JOIN campaign_recipients r ON r.id = l.campaign_recipient_id
        WHERE l.organization_id = ?)''', [DateTime.now().toUtc().toIso8601String(), organizationId]);

  /// The link is on again: its paused campaigns are ready to carry on
  /// ([unstarted] picks them up). Returns their ids.
  static Future<List<int>> resumeForOrganization(DatabaseExecutor db, String organizationId) async {
    final ids = [
      for (final r in await db.rawQuery('''
        SELECT DISTINCT c.id FROM campaigns c JOIN campaign_recipients r ON r.campaign_id = c.id
        JOIN relay_links l ON l.campaign_recipient_id = r.id
        WHERE l.organization_id = ? AND c.status = 'paused' AND c.paused_reason = 'organization' ORDER BY c.id''',
          [organizationId]))
        r['id'] as int,
    ];
    for (final id in ids) {
      await db.update('campaigns',
          {'status': 'ready', 'paused_reason': null, 'updated_at': DateTime.now().toUtc().toIso8601String()},
          where: 'id = ?', whereArgs: [id]);
    }
    return ids;
  }

  /// The link is gone: its texts that haven't gone are cancelled here (and
  /// reported so), never sent.
  static Future<void> cancelForOrganization(DatabaseExecutor db, String organizationId) async {
    final now = DateTime.now().toUtc().toIso8601String();
    await pauseForOrganization(db, organizationId);
    await db.rawUpdate('''
      UPDATE campaign_recipients SET status = 'cancelled', updated_at = ?
      WHERE status = 'pending' AND id IN (SELECT campaign_recipient_id FROM relay_links WHERE organization_id = ?)''',
        [now, organizationId]);
    await db.rawUpdate('''
      UPDATE campaigns SET status = 'cancelled', paused_reason = NULL, updated_at = ?
      WHERE status = 'paused' AND paused_reason = 'organization' AND id IN (
        SELECT r.campaign_id FROM relay_links l JOIN campaign_recipients r ON r.id = l.campaign_recipient_id
        WHERE l.organization_id = ?)''', [now, organizationId]);
  }

  /// Tells Contacts++ which SIMs may send ([cfg]: only those turned on in Send
  /// settings; it doesn't hear of the others) and how each is doing
  /// ([health]), when that changed since the last time this app ran it (and
  /// once per run).
  Future<void> reportSims(List<SimSubscription> subs,
      {SendSettings cfg = const SendSettings(), Map<int, SimState> health = const {}}) async {
    if (subs.isEmpty) return; // the phone doesn't list them
    final sims = <Map<String, Object?>>[
      for (final s in [...subs]..sort((a, b) => a.slotIndex.compareTo(b.slotIndex)))
        if (s.slotIndex >= 0 && cfg.isOn(s.slot))
          {
            'slot': s.slot,
            'label': _label(s),
            'state': (health[s.slot] ?? const SimState()).name,
            if ((health[s.slot]?.refused ?? 0) > 0) 'refused': health[s.slot]!.refused,
            if (health[s.slot]?.reason case final why?) 'reason': _cut(why, 255),
          },
    ];
    final key = '$sims';
    if (key == _lastSims) return;
    await transport.reportSims(sims);
    _lastSims = key;
  }

  /// "MTN NG" for "SIM 1 · MTN NG": the slot goes separately.
  static String? _label(SimSubscription s) {
    final label = simName(s).replaceFirst(RegExp(r'^SIM \d+( · )?'), '');
    return label.isEmpty ? null : _cut(label, 60);
  }

  static String _cut(String s, int max) => s.length <= max ? s : s.substring(0, max);

  static String _channel(Object? platform) => platform == 'contacts_chat' ? 'chat' : 'sms';
}
