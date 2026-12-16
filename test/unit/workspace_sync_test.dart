import 'package:flutter_test/flutter_test.dart';
import 'package:sim_bulk_sms/data/database/app_database.dart';
import 'package:sim_bulk_sms/features/backup/backup_sync.dart' show SyncRecord;
import 'package:sim_bulk_sms/features/workspaces/workspace_api.dart';
import 'package:sim_bulk_sms/features/workspaces/workspace_store.dart';
import 'package:sim_bulk_sms/platform/contacts_plus/contacts_plus_api.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// A tiny Contacts++ workspace server: one sequence per workspace; it holds
/// campaigns from non-admins for approval, like the real one.
class _Server implements WorkspaceTransport {
  final records = <String, SyncRecord>{};
  var seq = 0;
  final pulls = <int>[];
  final pushes = <List<SyncRecord>>[];
  List<Workspace> workspaces = [
    const Workspace(id: 'org', name: 'Rotary', access: 'communications', enabled: true, approval: true)
  ];
  ContactsPlusException? refuse;
  int pageSize = 500;

  void edit(String kind, String key, Map<String, dynamic>? data) =>
      records['$kind/$key'] = SyncRecord(kind: kind, key: key, data: data, deleted: data == null, seq: ++seq);

  @override
  Future<List<Workspace>> list() async => workspaces;

  @override
  Future<({List<SyncRecord> records, int cursor, bool hasMore, Map<String, String?> by})> pull(
      String org, int since) async {
    pulls.add(since);
    final changed = records.values.where((r) => r.seq > since).toList()..sort((a, b) => a.seq.compareTo(b.seq));
    final page = changed.take(pageSize).toList();
    return (
      records: page,
      cursor: page.isEmpty ? since : page.last.seq,
      hasMore: changed.length > pageSize,
      by: {for (final r in page) '${r.kind}/${r.key}': 'Ada'},
    );
  }

  @override
  Future<int> push(String org, List<SyncRecord> batch) async {
    if (refuse != null) throw refuse!;
    pushes.add(batch);
    for (final r in batch) {
      var data = r.data;
      if (r.kind == 'campaign_plan' && data != null && data['enabled'] == true) {
        data = {...data, 'enabled': false, 'awaiting_approval': true};
      }
      edit(r.kind, r.key, r.deleted ? null : data);
    }
    return seq;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  sqfliteFfiInit();
  late Database db;
  late _Server server;
  late WorkspaceStore store;
  late WorkspaceSync sync;

  setUp(() async {
    db = await openAppDatabase(databaseFactoryFfi, inMemoryDatabasePath);
    server = _Server();
    store = WorkspaceStore(db);
    sync = WorkspaceSync(store: store, transport: server);
    await sync.refreshList();
  });
  tearDown(() => db.close());

  test('pulls page by page from the stored cursor, then only what is new', () async {
    server.pageSize = 2;
    server.edit('campaign_plan', 'p1', {'name': 'Sunday', 'template': 'Hi {first_name}'});
    server.edit('group', 'g1', {
      'name': 'Choir',
      'members': ['u:1']
    });
    server.edit('template', 't1', {'name': 'Thanks', 'body': 'Thank you'});

    expect(await sync.sync('org'), 3);
    expect(server.pulls, [0, 2]);
    expect((await store.records('org', 'campaign_plan')).single.updatedBy, 'Ada');
    expect(await store.cursor('org'), 3);

    server.edit('group', 'g1', null);
    await sync.sync('org');
    expect(server.pulls.last, 3);
    expect(await store.records('org', 'group'), isEmpty, reason: 'deleted on the server');
    expect((await store.records('org', 'template')).single.name, 'Thanks');
  });

  test('a change made here shows at once, goes up, and the server version replaces it', () async {
    final key = await store.save('org', 'campaign_plan', {'name': 'Fair', 'template': 'Come', 'enabled': true});
    final shown = (await store.records('org', 'campaign_plan')).single;
    expect(shown.pending, isTrue);
    expect(shown.data['enabled'], isTrue);

    await sync.sync('org');
    final after = (await store.record('org', 'campaign_plan', key))!;
    expect(server.pushes.single.single.key, key);
    expect(after.pending, isFalse);
    expect(after.data['awaiting_approval'], isTrue, reason: "the server's own version: held for approval");
    expect(after.data['enabled'], isFalse);
  });

  test('a change the server refuses is undone, with its reason', () async {
    server.edit('template', 't1', {'name': 'Thanks', 'body': 'Thank you'});
    await sync.sync('org');
    await store.save('org', 'template', {'name': 'Changed', 'body': 'x'}, key: 't1');
    await store.save('org', 'group', {'name': 'New group'});
    server.refuse = const ContactsPlusException('Your role in this organisation can’t change this.', statusCode: 422);

    expect(await sync.push('org'), 'Your role in this organisation can’t change this.');
    final t = (await store.records('org', 'template')).single;
    expect(t.name, 'Thanks');
    expect(t.error, contains('role'));
    expect(await store.records('org', 'group'), isEmpty, reason: 'never on the server: gone');
  });

  test('offline: the change waits and goes up next time', () async {
    await store.save('org', 'template', {'name': 'Later', 'body': 'x'});
    server.refuse = const ContactsPlusException('offline');
    await expectLater(sync.sync('org'), throwsA(isA<ContactsPlusException>()));
    expect((await store.records('org', 'template')).single.pending, isTrue);
    server.refuse = null;
    await sync.sync('org');
    expect((await store.records('org', 'template')).single.pending, isFalse);
  });

  test("workspaces never touch the member's own campaigns, groups or contacts", () async {
    server.edit('campaign_plan', 'p1', {'name': 'Sunday', 'template': 'Hi'});
    server.edit('group', 'g1', {'name': 'Choir', 'members': []});
    await sync.sync('org');
    for (final table in ['campaigns', 'recipient_groups', 'contacts', 'sync_links']) {
      expect(await db.query(table), isEmpty, reason: table);
    }
  });

  test('a workspace no longer open to this member goes, with its records', () async {
    server.edit('group', 'g1', {'name': 'Choir'});
    await sync.sync('org');
    server.workspaces = [];
    expect(await sync.refreshList(), isEmpty);
    expect(await store.workspaces(), isEmpty);
    expect(await db.query('workspace_records'), isEmpty);
  });

  test('roles decide what the area offers', () {
    const lead = Workspace(id: 'o', name: 'O', access: 'lead');
    const membership = Workspace(id: 'o', name: 'O', access: 'membership');
    expect((lead.canCampaign, lead.canGroups, lead.canInbox), (true, false, true));
    expect((membership.canCampaign, membership.canGroups, membership.canInbox), (false, true, false));
    expect(const Workspace(id: 'o', name: 'O', access: 'admin').isAdmin, isTrue);
  });
}
