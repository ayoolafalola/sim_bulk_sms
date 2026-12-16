import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import '../../platform/contacts_plus/contacts_chat_service.dart';
import '../../platform/contacts_plus/contacts_plus_api.dart';
import '../backup/backup_sync.dart' show SyncRecord;
import 'workspace_api.dart';

/// One shared record (campaign, its status, group, template, setting) as
/// shown here: a change made on this phone shows at once, before the server
/// has it.
class WorkspaceRecord {
  const WorkspaceRecord({
    required this.kind,
    required this.key,
    required this.data,
    this.updatedAt,
    this.updatedBy,
    this.pending = false,
    this.error,
  });

  final String kind, key;
  final Map<String, dynamic> data;
  final String? updatedAt, updatedBy;

  /// Saved here, not yet on the server.
  final bool pending;

  /// Why the server refused the last change here (it was undone).
  final String? error;

  String get name => '${data['name'] ?? ''}';
}

/// The workspaces this member manages and their shared records, kept on the
/// phone apart from the member's own Messages++ (its campaigns, groups and
/// contacts are never touched). Screens show what is stored first, then
/// [WorkspaceSync] refreshes it.
class WorkspaceStore {
  WorkspaceStore(this.db);
  final Database db;

  static const kinds = ['campaign_plan', 'campaign_status', 'group', 'template', 'setting'];

  Future<List<Workspace>> workspaces() async => [
        for (final r in await db.query('workspaces', orderBy: 'position, name'))
          Workspace(
            id: r['id'] as String,
            name: r['name'] as String,
            access: r['access'] as String,
            logoUrl: r['logo_url'] as String?,
            enabled: r['enabled'] == 1,
            premium: r['premium'] == 1,
            units: [for (final u in jsonDecode(r['units'] as String? ?? '[]') as List) '$u'],
            approval: r['approval'] == 1,
            phones: r['phones'] as int,
            unread: r['unread'] as int,
          ),
      ];

  /// Replaces the list; workspaces no longer open to this member are removed
  /// with everything stored for them.
  Future<void> saveWorkspaces(List<Workspace> list) => db.transaction((txn) async {
        final ids = [for (final w in list) w.id];
        await txn.delete('workspaces',
            where: ids.isEmpty ? null : 'id NOT IN (${List.filled(ids.length, '?').join(',')})',
            whereArgs: ids.isEmpty ? null : ids);
        for (var i = 0; i < list.length; i++) {
          await upsertWorkspace(list[i], position: i, txn: txn);
        }
      });

  Future<void> upsertWorkspace(Workspace w, {int? position, DatabaseExecutor? txn}) async {
    final e = txn ?? db;
    final values = {
      'name': w.name,
      'logo_url': w.logoUrl,
      'enabled': w.enabled ? 1 : 0,
      'premium': w.premium ? 1 : 0,
      'access': w.access,
      'units': jsonEncode(w.units),
      'approval': w.approval ? 1 : 0,
      'phones': w.phones,
      'unread': w.unread,
      if (position != null) 'position': position,
    };
    final n = await e.update('workspaces', values, where: 'id = ?', whereArgs: [w.id]);
    if (n == 0) await e.insert('workspaces', {...values, 'id': w.id});
  }

  Future<int> cursor(String org) async =>
      (await db.query('workspaces', columns: ['cursor'], where: 'id = ?', whereArgs: [org])).firstOrNull?['cursor']
          as int? ??
      0;

  Future<List<WorkspaceRecord>> records(String org, String kind) async => [
        for (final r in await db.query('workspace_records',
            where:
                'organization_id = ? AND kind = ? AND NOT (CASE WHEN pending = 1 THEN local_deleted ELSE deleted END)',
            whereArgs: [org, kind]))
          if (_shown(r) case final data?)
            WorkspaceRecord(
              kind: kind,
              key: r['record_key'] as String,
              data: data,
              updatedAt: r['updated_at'] as String?,
              updatedBy: r['updated_by'] as String?,
              pending: r['pending'] == 1,
              error: r['error'] as String?,
            ),
      ]..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));

  Future<WorkspaceRecord?> record(String org, String kind, String key) async =>
      (await records(org, kind)).where((r) => r.key == key).firstOrNull;

  static Map<String, dynamic>? _shown(Map<String, Object?> r) {
    final raw = r['pending'] == 1 ? r['local_data'] : r['data'];
    return raw == null ? null : (jsonDecode(raw as String) as Map).cast<String, dynamic>();
  }

  /// Saves a change here at once; [WorkspaceSync.push] sends it. Returns the key.
  Future<String> save(String org, String kind, Map<String, dynamic> data, {String? key}) async {
    final k = key ?? ContactsChatService.newClientId();
    final values = {'local_data': jsonEncode(data), 'local_deleted': 0, 'pending': 1, 'error': null};
    final n = await db.update('workspace_records', values,
        where: 'organization_id = ? AND kind = ? AND record_key = ?', whereArgs: [org, kind, k]);
    if (n == 0) {
      await db.insert('workspace_records', {...values, 'organization_id': org, 'kind': kind, 'record_key': k});
    }
    return k;
  }

  Future<void> delete(String org, String kind, String key) =>
      db.update('workspace_records', {'local_data': null, 'local_deleted': 1, 'pending': 1, 'error': null},
          where: 'organization_id = ? AND kind = ? AND record_key = ?', whereArgs: [org, kind, key]);

  Future<List<SyncRecord>> pending(String org) async => [
        for (final r
            in await db.query('workspace_records', where: 'organization_id = ? AND pending = 1', whereArgs: [org]))
          SyncRecord(
            kind: r['kind'] as String,
            key: r['record_key'] as String,
            deleted: r['local_deleted'] == 1,
            data:
                r['local_data'] == null ? null : (jsonDecode(r['local_data'] as String) as Map).cast<String, dynamic>(),
          ),
      ];

  /// The server has the change: it becomes the stored copy until the next
  /// pull brings the server's own version (which may differ: a campaign held
  /// for approval comes back switched off). Hence seq 0.
  Future<void> accepted(String org, List<SyncRecord> sent) => db.transaction((txn) async {
        for (final r in sent) {
          await txn.rawUpdate('''
            UPDATE workspace_records SET data = CASE WHEN local_deleted = 1 THEN NULL ELSE local_data END,
              deleted = local_deleted, seq = 0, local_data = NULL, local_deleted = 0, pending = 0, error = NULL
            WHERE organization_id = ? AND kind = ? AND record_key = ?''', [org, r.kind, r.key]);
        }
      });

  /// The server refused the change: it is undone here, with the reason kept to show.
  Future<void> refused(String org, List<SyncRecord> sent, String why) => db.transaction((txn) async {
        for (final r in sent) {
          await txn.update('workspace_records', {'local_data': null, 'local_deleted': 0, 'pending': 0, 'error': why},
              where: 'organization_id = ? AND kind = ? AND record_key = ?', whereArgs: [org, r.kind, r.key]);
          // Never on the server: nothing to go back to.
          await txn.delete('workspace_records',
              where: 'organization_id = ? AND kind = ? AND record_key = ? AND data IS NULL AND seq = 0',
              whereArgs: [org, r.kind, r.key]);
        }
      });

  /// Changes from the server. A change still waiting here keeps showing
  /// until it is sent.
  Future<int> apply(String org, List<SyncRecord> records, int cursor, Map<String, String?> by) =>
      db.transaction((txn) async {
        var applied = 0;
        for (final r in records) {
          final values = {
            'data': r.deleted || r.data == null ? null : jsonEncode(r.data),
            'deleted': r.deleted ? 1 : 0,
            'seq': r.seq,
            'updated_by': by['${r.kind}/${r.key}'],
            'updated_at': DateTime.now().toUtc().toIso8601String(),
          };
          final n = await txn.update('workspace_records', values,
              where: 'organization_id = ? AND kind = ? AND record_key = ? AND seq < ?',
              whereArgs: [org, r.kind, r.key, r.seq]);
          if (n == 0) {
            await txn.insert(
                'workspace_records', {...values, 'organization_id': org, 'kind': r.kind, 'record_key': r.key},
                conflictAlgorithm: ConflictAlgorithm.ignore);
          }
          applied++;
        }
        await txn.update('workspaces', {'cursor': cursor}, where: 'id = ?', whereArgs: [org]);
        return applied;
      });

  Future<Map<String, dynamic>?> cached(String org, String name) async {
    final raw = (await db.query('workspace_cache',
            columns: ['json'], where: 'organization_id = ? AND name = ?', whereArgs: [org, name]))
        .firstOrNull?['json'] as String?;
    return raw == null ? null : (jsonDecode(raw) as Map).cast<String, dynamic>();
  }

  Future<void> cache(String org, String name, Map<String, dynamic> json) async {
    if (!await _exists(org)) return;
    await db.insert(
        'workspace_cache',
        {
          'organization_id': org,
          'name': name,
          'json': jsonEncode(json),
          'updated_at': DateTime.now().toUtc().toIso8601String()
        },
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<bool> _exists(String org) async =>
      (await db.query('workspaces', where: 'id = ?', whereArgs: [org])).isNotEmpty;
}

/// Keeps a workspace's shared records in step with Contacts++: changes made
/// here go up first, then everything newer than the stored cursor comes down.
/// A `workspace` push wakes it.
class WorkspaceSync {
  WorkspaceSync({required this.store, required this.transport});
  final WorkspaceStore store;
  final WorkspaceTransport transport;

  /// Refreshes the list of workspaces. Empty: the Workspaces area stays hidden.
  Future<List<Workspace>> refreshList() async {
    final list = await transport.list();
    await store.saveWorkspaces(list);
    return list;
  }

  /// Pushes then pulls one workspace. Returns the number of records that came down.
  Future<int> sync(String org) async {
    await push(org);
    var cursor = await store.cursor(org);
    var applied = 0;
    while (true) {
      final page = await transport.pull(org, cursor);
      applied += await store.apply(org, page.records, page.cursor, page.by);
      if (!page.hasMore || page.cursor == cursor) break;
      cursor = page.cursor;
    }
    return applied;
  }

  /// Sends changes made here. Refused ones are undone (with the reason);
  /// offline ones wait for the next sync.
  Future<String?> push(String org) async {
    final pending = await store.pending(org);
    if (pending.isEmpty) return null;
    String? refusal;
    for (var i = 0; i < pending.length; i += 200) {
      final chunk = pending.sublist(i, (i + 200).clamp(0, pending.length));
      try {
        await transport.push(org, chunk);
        await store.accepted(org, chunk);
      } on ContactsPlusException catch (e) {
        if (e.offline || (e.statusCode ?? 0) >= 500 || e.statusCode == 429) rethrow;
        await store.refused(org, chunk, e.message);
        refusal = e.message;
      }
    }
    return refusal;
  }

  /// Syncs every workspace this member has (on a `workspace` push without an id).
  Future<void> syncAll() async {
    for (final w in await refreshList()) {
      if (w.enabled) await sync(w.id);
    }
  }
}
