import 'package:sqflite/sqflite.dart';

import '../../platform/contacts_plus/contacts_plus_api.dart';
import '../../platform/contacts_plus/contacts_plus_auth.dart';
import '../relay/relay_runner.dart';

/// This phone's link to an organisation that sends its texts from it
/// (PRODUCT_SPEC §14.3.13). Nothing is sent before its owner confirms.
class OrgLink {
  const OrgLink({
    required this.id,
    required this.organizationId,
    required this.organizationName,
    this.askedBy,
    this.sim,
    this.dailyLimit = 200,
    this.confirmed = false,
    this.paused = false,
    this.shareAll = false,
    this.sentToday = 0,
  });

  final String id, organizationId, organizationName;
  final String? askedBy;

  /// The SIM slot ("1", "2") its texts go from; null: the phone's own choice.
  final String? sim;
  final int dailyLimit, sentToday;
  final bool confirmed, paused;

  /// "This SIM is only for <organisation>": every text that arrives on its
  /// SIM is shared with the organisation's inbox.
  final bool shareAll;

  bool get waiting => !confirmed;

  static OrgLink fromRow(Map<String, Object?> r) => OrgLink(
        id: r['id'] as String,
        organizationId: r['organization_id'] as String,
        organizationName: r['organization_name'] as String,
        askedBy: r['asked_by'] as String?,
        sim: r['sim'] as String?,
        dailyLimit: r['daily_limit'] as int,
        confirmed: r['confirmed'] == 1,
        paused: r['paused'] == 1,
        shareAll: r['share_all'] == 1,
        sentToday: r['sent_today'] as int,
      );
}

/// Replies from these numbers may go to the organisation's inbox.
class OrgShareable {
  const OrgShareable({required this.organizationId, required this.shareAll, required this.numbers});
  final String organizationId;
  final bool shareAll;
  final List<String> numbers;
}

/// Talks to Contacts++ for organisation links. Abstract for tests.
abstract interface class OrgLinksTransport {
  Future<({List<Map<String, dynamic>> links, List<OrgShareable> shareable})> fetch();
  Future<Map<String, dynamic>> answer(String linkId, Map<String, dynamic> body);
  Future<void> unlink(String linkId);
  Future<void> inbound(List<Map<String, dynamic>> texts);
}

class ContactsOrgLinksTransport implements OrgLinksTransport {
  ContactsOrgLinksTransport(this._auth);
  final ContactsPlusAuth _auth;

  Future<String> _token() async =>
      await _auth.accessToken() ?? (throw const ContactsPlusException('Sign in to Contacts++ first.', statusCode: 401));

  @override
  Future<({List<Map<String, dynamic>> links, List<OrgShareable> shareable})> fetch() async {
    final data = (await _auth.api.get('/messages-plus/organization-links', token: await _token()))['data'] as Map;
    return (
      links: [for (final l in (data['links'] as List? ?? const []).cast<Map>()) l.cast<String, dynamic>()],
      shareable: [
        for (final s in (data['shareable'] as List? ?? const []).cast<Map>())
          OrgShareable(
            organizationId: '${s['organization_id']}',
            shareAll: s['share_all'] == true,
            numbers: [for (final n in (s['numbers'] as List? ?? const [])) '$n'],
          ),
      ],
    );
  }

  @override
  Future<Map<String, dynamic>> answer(String linkId, Map<String, dynamic> body) async =>
      (((await _auth.api.put('/messages-plus/organization-links/$linkId', body, token: await _token()))['data']
                  as Map)['link'] as Map? ??
              const {})
          .cast<String, dynamic>();

  @override
  Future<void> unlink(String linkId) async =>
      _auth.api.delete('/messages-plus/organization-links/$linkId', token: await _token());

  @override
  Future<void> inbound(List<Map<String, dynamic>> texts) async =>
      _auth.api.post('/messages-plus/workspaces/inbound', {'texts': texts}, token: await _token());
}

/// This phone's organisation links, kept locally (`org_links`, with the
/// numbers whose replies it may share in `org_shareable`) so the screen
/// shows at once and the reply filter works offline.
class OrganizationLinks {
  OrganizationLinks({required this.db, required this.transport, DateTime Function()? clock})
      : _clock = clock ?? DateTime.now;

  final Database db;
  final OrgLinksTransport transport;
  final DateTime Function() _clock;

  static const refreshedKey = 'org_links_refreshed_at';

  /// Refreshed at least this often, so the list of shareable numbers is current.
  static const maxAge = Duration(hours: 24);

  Future<List<OrgLink>> cached() async =>
      [for (final r in await db.query('org_links', orderBy: 'position, organization_name')) OrgLink.fromRow(r)];

  Future<Map<String, Set<String>>> shareableNumbers() async {
    final out = <String, Set<String>>{};
    for (final r in await db.query('org_shareable')) {
      out.putIfAbsent(r['organization_id'] as String, () => {}).add(r['phone'] as String);
    }
    return out;
  }

  /// Loads links and shareable numbers from Contacts++ and stores them. A
  /// link that disappeared (an admin unlinked it, or the role was lost)
  /// stops its texts here too.
  Future<List<OrgLink>> refresh() async {
    final page = await transport.fetch();
    final before = {for (final l in await cached()) l.organizationId: l};
    final shareAll = {for (final s in page.shareable) s.organizationId: s.shareAll};
    final links = <OrgLink>[
      for (final l in page.links) _fromJson(l, shareAll: shareAll[_orgId(l)] ?? false),
    ];
    await db.transaction((txn) async {
      await txn.delete('org_links');
      for (var i = 0; i < links.length; i++) {
        await txn.insert('org_links', {..._toRow(links[i]), 'position': i});
      }
      await txn.delete('org_shareable');
      final b = txn.batch();
      for (final s in page.shareable) {
        for (final n in s.numbers.toSet()) {
          b.insert('org_shareable', {'organization_id': s.organizationId, 'phone': n},
              conflictAlgorithm: ConflictAlgorithm.ignore);
        }
      }
      await b.commit(noResult: true);
      final now = {for (final l in links) l.organizationId: l};
      for (final gone in before.keys.where((id) => !now.containsKey(id))) {
        await RelayRunner.cancelForOrganization(txn, gone);
      }
      // The server's word on each link: texts held here for a link that is
      // on (e.g. resumed while this phone was offline) carry on, and a
      // paused one's stay paused.
      for (final l in links) {
        if (l.confirmed && !l.paused) {
          await RelayRunner.resumeForOrganization(txn, l.organizationId);
        } else if (l.paused) {
          await RelayRunner.pauseForOrganization(txn, l.organizationId);
        }
      }
      await txn.insert('app_settings', {'key': refreshedKey, 'value': _clock().toUtc().toIso8601String()},
          conflictAlgorithm: ConflictAlgorithm.replace);
    });
    return links;
  }

  /// Refreshes when the stored list is older than a day (or never loaded).
  Future<void> refreshIfStale() async {
    final at = DateTime.tryParse((await db.query('app_settings', where: 'key = ?', whereArgs: [refreshedKey]))
            .firstOrNull?['value'] as String? ??
        '');
    if (at != null && _clock().toUtc().difference(at) < maxAge) return;
    await refresh();
  }

  /// The owner confirms: the SIM its texts go from, and how many a day.
  Future<OrgLink> confirm(OrgLink link, {required String? sim, required int dailyLimit}) =>
      _answer(link, {'confirm': true, 'sim': sim, 'daily_limit': dailyLimit});

  /// Pausing stops this phone's texts for the organisation (the server
  /// stops handing them out); resuming carries them on. The server answers
  /// first: nothing changes here if it can't be reached.
  Future<OrgLink> setPaused(OrgLink link, bool paused) async {
    final updated = await _answer(link, {'paused': paused});
    paused
        ? await RelayRunner.pauseForOrganization(db, link.organizationId)
        : await RelayRunner.resumeForOrganization(db, link.organizationId);
    return updated;
  }

  Future<OrgLink> setDailyLimit(OrgLink link, int limit) => _answer(link, {'daily_limit': limit});

  Future<OrgLink> setSim(OrgLink link, String? sim) => _answer(link, {'sim': sim});

  Future<OrgLink> setShareAll(OrgLink link, bool shareAll) async {
    final updated = await _answer(link, {'share_all': shareAll});
    // The numbers list changes with it (empty while the whole SIM is shared).
    try {
      await refresh();
    } on ContactsPlusException {/* refreshed again on the next run */}
    return updated;
  }

  /// Unlinks: the organisation's texts that haven't gone are never sent from here.
  /// The server answers first: nothing changes here if it can't be reached.
  Future<void> unlink(OrgLink link) async {
    await transport.unlink(link.id);
    await db.transaction((txn) async {
      await txn.delete('org_links', where: 'id = ?', whereArgs: [link.id]);
      await txn.delete('org_shareable', where: 'organization_id = ?', whereArgs: [link.organizationId]);
      await RelayRunner.cancelForOrganization(txn, link.organizationId);
    });
  }

  Future<OrgLink> _answer(OrgLink link, Map<String, dynamic> body) async {
    final json = await transport.answer(link.id, body);
    final updated = json.isEmpty ? link : _fromJson(json, shareAll: body['share_all'] as bool? ?? link.shareAll);
    await db.update('org_links', _toRow(updated), where: 'id = ?', whereArgs: [link.id]);
    return updated;
  }

  static String _orgId(Map<String, dynamic> j) => '${(j['organization'] as Map?)?['id'] ?? ''}';

  static OrgLink _fromJson(Map<String, dynamic> j, {required bool shareAll}) => OrgLink(
        id: '${j['id']}',
        organizationId: _orgId(j),
        organizationName: '${(j['organization'] as Map?)?['name'] ?? ''}',
        askedBy: j['asked_by'] is String ? j['asked_by'] as String : null,
        sim: switch (j['sim']) { final String s when s.isNotEmpty => s, _ => null },
        dailyLimit: (j['daily_limit'] as num?)?.toInt() ?? 200,
        confirmed: j['confirmed'] == true,
        paused: j['paused'] == true,
        shareAll: shareAll,
        sentToday: (j['sent_today'] as num?)?.toInt() ?? 0,
      );

  static Map<String, Object?> _toRow(OrgLink l) => {
        'id': l.id,
        'organization_id': l.organizationId,
        'organization_name': l.organizationName,
        'asked_by': l.askedBy,
        'sim': l.sim,
        'daily_limit': l.dailyLimit,
        'confirmed': l.confirmed ? 1 : 0,
        'paused': l.paused ? 1 : 0,
        'share_all': l.shareAll ? 1 : 0,
        'sent_today': l.sentToday,
      };
}

/// Organisation data belongs to the signed-in Contacts++ account: links,
/// shareable numbers, queued replies and workspaces. It is wiped when the
/// account signs out or another one signs in, and that account's
/// organisation texts waiting on this phone are cancelled.
abstract final class OrganizationData {
  static const ownerKey = 'org_data_account';

  static const tables = [
    'org_inbound_queue',
    'org_shareable',
    'org_links',
    'workspace_cache',
    'workspace_records',
    'workspaces'
  ];

  /// Wipes it unless it belongs to [accountId] (null: signed out). Returns
  /// whether anything was wiped.
  static Future<bool> ensureOwner(Database db, String? accountId) async {
    final owner =
        (await db.query('app_settings', where: 'key = ?', whereArgs: [ownerKey])).firstOrNull?['value'] as String?;
    if (owner == accountId && owner != null) return false;
    final hadData = owner != null || await _any(db);
    await db.transaction((txn) async {
      if (hadData) await clear(txn);
      if (accountId == null) {
        await txn.delete('app_settings', where: 'key = ?', whereArgs: [ownerKey]);
      } else {
        await txn.insert('app_settings', {'key': ownerKey, 'value': accountId},
            conflictAlgorithm: ConflictAlgorithm.replace);
      }
    });
    return hadData;
  }

  static Future<void> clear(DatabaseExecutor db) async {
    for (final org in {
      for (final r
          in await db.rawQuery('SELECT DISTINCT organization_id FROM relay_links WHERE organization_id IS NOT NULL'))
        r['organization_id'] as String,
    }) {
      await RelayRunner.cancelForOrganization(db, org);
    }
    for (final t in tables) {
      await db.delete(t);
    }
    await db.delete('app_settings',
        where: 'key IN (?, ?, ?)',
        whereArgs: [OrganizationLinks.refreshedKey, 'org_inbound_since', 'org_replies_caught_up']);
  }

  static Future<bool> _any(DatabaseExecutor db) async {
    for (final t in tables) {
      if ((await db.query(t, limit: 1)).isNotEmpty) return true;
    }
    return (await db.query('relay_links', where: 'organization_id IS NOT NULL', limit: 1)).isNotEmpty;
  }
}
