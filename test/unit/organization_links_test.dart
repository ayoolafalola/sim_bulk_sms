import 'package:flutter_test/flutter_test.dart';
import 'package:sim_bulk_sms/data/database/app_database.dart';
import 'package:sim_bulk_sms/data/repositories/campaign_repository.dart';
import 'package:sim_bulk_sms/domain/models/statuses.dart';
import 'package:sim_bulk_sms/features/organizations/organization_links.dart';
import 'package:sim_bulk_sms/features/relay/relay_runner.dart';
import 'package:sim_bulk_sms/platform/contacts_plus/contacts_plus_api.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// A tiny Contacts++ for organisation links.
class _Server implements OrgLinksTransport {
  final links = <Map<String, dynamic>>[];
  final shareable = <OrgShareable>[];
  final answers = <(String, Map<String, dynamic>)>[];
  final unlinked = <String>[];
  final inbounds = <List<Map<String, dynamic>>>[];
  bool offline = false;

  @override
  Future<({List<Map<String, dynamic>> links, List<OrgShareable> shareable})> fetch() async {
    if (offline) throw const ContactsPlusException('offline');
    return (links: [...links], shareable: [...shareable]);
  }

  @override
  Future<Map<String, dynamic>> answer(String linkId, Map<String, dynamic> body) async {
    if (offline) throw const ContactsPlusException('offline');
    answers.add((linkId, body));
    final l = links.firstWhere((l) => l['id'] == linkId);
    if (body['confirm'] == true) l['confirmed'] = true;
    for (final k in ['sim', 'daily_limit', 'paused']) {
      if (body.containsKey(k)) l[k] = body[k];
    }
    return {...l};
  }

  @override
  Future<void> unlink(String linkId) async {
    unlinked.add(linkId);
    links.removeWhere((l) => l['id'] == linkId);
  }

  @override
  Future<void> inbound(List<Map<String, dynamic>> texts) async => inbounds.add(texts);
}

Map<String, dynamic> link(String id, {bool confirmed = false, bool paused = false}) => {
      'id': id,
      'organization': {'id': 'org-$id', 'name': 'Org $id'},
      'asked_by': 'Ada',
      'sim': null,
      'daily_limit': 200,
      'confirmed': confirmed,
      'paused': paused,
      'sent_today': 3,
    };

void main() {
  sqfliteFfiInit();
  late Database db;
  late _Server server;
  late OrganizationLinks links;
  var now = DateTime.utc(2026, 12, 16, 9);

  setUp(() async {
    db = await openAppDatabase(databaseFactoryFfi, inMemoryDatabasePath);
    server = _Server();
    now = DateTime.utc(2026, 12, 16, 9);
    links = OrganizationLinks(db: db, transport: server, clock: () => now);
  });
  tearDown(() => db.close());

  test('a request waits for an answer: who asked, for which organisation', () async {
    server.links.add(link('a'));
    final list = await links.refresh();
    expect(list.single.waiting, isTrue);
    expect((await links.cached()).single.askedBy, 'Ada');
    expect((await links.cached()).single.organizationName, 'Org a');
  });

  test('confirming sends the SIM and daily limit', () async {
    server.links.add(link('a'));
    final l = (await links.refresh()).single;
    final confirmed = await links.confirm(l, sim: '2', dailyLimit: 150);

    expect(server.answers.single.$1, 'a');
    expect(server.answers.single.$2, {'confirm': true, 'sim': '2', 'daily_limit': 150});
    expect(confirmed.confirmed, isTrue);
    expect(confirmed.sim, '2');
    expect((await links.cached()).single.dailyLimit, 150, reason: 'stored for the screen');
  });

  test("share_all comes from the shareable list, and the numbers are stored", () async {
    server.links.addAll([link('a', confirmed: true), link('b', confirmed: true)]);
    server.shareable.addAll([
      const OrgShareable(organizationId: 'org-a', shareAll: false, numbers: ['+2348031111111']),
      const OrgShareable(organizationId: 'org-b', shareAll: true, numbers: []),
    ]);
    final list = await links.refresh();
    expect(list.map((l) => l.shareAll), [false, true]);
    expect(await links.shareableNumbers(), {
      'org-a': {'+2348031111111'}
    });
  });

  test('refreshed at least daily', () async {
    server.links.add(link('a', confirmed: true));
    await links.refreshIfStale();
    server.links.add(link('b'));
    now = now.add(const Duration(hours: 23));
    await links.refreshIfStale();
    expect(await links.cached(), hasLength(1), reason: 'still fresh');
    now = now.add(const Duration(hours: 2));
    await links.refreshIfStale();
    expect(await links.cached(), hasLength(2));
  });

  Future<(CampaignRepository, int)> orgCampaign(String org) async {
    final campaigns = CampaignRepository(db);
    final transport = _Relay()
      ..waiting = [
        RelayBatch(
            id: 'b-$org',
            organization: RelayOrganization(id: org, name: org),
            jobs: [RelayJob(id: 'j-$org', to: '+2348031111111', body: 'Hi')]),
      ];
    final id = (await RelayRunner(db: db, transport: transport, campaigns: campaigns).claim()).single;
    return (campaigns, id);
  }

  test("pause asks the server first: offline changes nothing; then it stops and resumes the texts here", () async {
    server.links.add(link('a', confirmed: true));
    final l = (await links.refresh()).single;
    final (campaigns, id) = await orgCampaign('org-a');

    server.offline = true;
    await expectLater(links.setPaused(l, true), throwsA(isA<ContactsPlusException>()));
    expect((await campaigns.get(id))!.status, CampaignStatus.ready, reason: 'nothing changed here');
    expect((await links.cached()).single.paused, isFalse);

    server.offline = false;
    final paused = await links.setPaused(l, true);
    expect(server.answers.last.$2, {'paused': true});
    expect(paused.paused, isTrue);
    expect((await campaigns.get(id))!.status, CampaignStatus.paused);
    final resumed = await links.setPaused(paused, false);
    expect(resumed.paused, isFalse);
    expect((await campaigns.get(id))!.status, CampaignStatus.ready);
  });

  test('unlink asks the server first: offline changes nothing', () async {
    server.links.add(link('a', confirmed: true));
    final l = (await links.refresh()).single;
    final (campaigns, id) = await orgCampaign('org-a');
    final failing = OrganizationLinks(db: db, transport: _Failing());
    await expectLater(failing.unlink(l), throwsA(isA<ContactsPlusException>()));
    expect(await links.cached(), hasLength(1));
    expect((await campaigns.get(id))!.status, CampaignStatus.ready);
  });

  test("refresh resumes texts held for a link the server says is on", () async {
    server.links.add(link('a', confirmed: true));
    await links.refresh();
    final (campaigns, id) = await orgCampaign('org-a');
    // Paused here earlier; resumed while this phone was offline.
    await RelayRunner.pauseForOrganization(db, 'org-a');
    expect((await campaigns.get(id))!.status, CampaignStatus.paused);

    await links.refresh();
    expect((await campaigns.get(id))!.status, CampaignStatus.ready);

    server.links.single['paused'] = true;
    await links.refresh();
    expect((await campaigns.get(id))!.status, CampaignStatus.paused, reason: 'a paused link stays paused');
  });

  group('organisation data belongs to the signed-in account', () {
    Future<void> fill() async {
      server.links.add(link('a', confirmed: true));
      server.shareable.add(const OrgShareable(organizationId: 'org-a', shareAll: false, numbers: ['+2348031111111']));
      await links.refresh();
      await db.insert('org_inbound_queue', {
        'organization_id': 'org-a',
        'sender': '+2348031111111',
        'body': 'Yes',
        'received_at': '2026-12-16T09:00:00Z'
      });
      await db.insert('workspaces', {'id': 'org-a', 'name': 'Org a', 'access': 'admin'});
      await db
          .insert('workspace_records', {'organization_id': 'org-a', 'kind': 'group', 'record_key': 'g', 'data': '{}'});
      await db
          .insert('workspace_cache', {'organization_id': 'org-a', 'name': 'inbox', 'json': '{}', 'updated_at': 'x'});
    }

    Future<int> rows() async {
      var n = 0;
      for (final t in OrganizationData.tables) {
        n += (await db.query(t)).length;
      }
      return n;
    }

    test('kept for the same account', () async {
      expect(await OrganizationData.ensureOwner(db, 'user-1'), isFalse);
      await fill();
      expect(await OrganizationData.ensureOwner(db, 'user-1'), isFalse);
      expect(await rows(), greaterThan(0));
    });

    test('signing out wipes it and cancels the organisation texts waiting here', () async {
      await OrganizationData.ensureOwner(db, 'user-1');
      await fill();
      final (campaigns, id) = await orgCampaign('org-a');
      final own = await campaigns.createDraft(name: 'Mine', template: 'Hi', platform: 'android');

      expect(await OrganizationData.ensureOwner(db, null), isTrue);
      expect(await rows(), 0);
      expect((await campaigns.get(id))!.status, CampaignStatus.cancelled);
      expect(await campaigns.get(own), isNotNull, reason: "the member's own campaigns stay");
    });

    test('another account signing in starts empty', () async {
      await OrganizationData.ensureOwner(db, 'user-1');
      await fill();
      expect(await OrganizationData.ensureOwner(db, 'user-2'), isTrue);
      expect(await rows(), 0);
      expect(await OrganizationData.ensureOwner(db, 'user-2'), isFalse);
    });
  });

  test('unlinking removes the link and cancels its waiting texts', () async {
    server.links.add(link('a', confirmed: true));
    server.shareable.add(const OrgShareable(organizationId: 'org-a', shareAll: false, numbers: ['+2348031111111']));
    final l = (await links.refresh()).single;
    final campaigns = CampaignRepository(db);
    final relay = RelayRunner(db: db, transport: _Relay(), campaigns: campaigns);
    (relay.transport as _Relay).waiting = [
      const RelayBatch(
          id: 'b1',
          organization: RelayOrganization(id: 'org-a', name: 'Org a'),
          jobs: [RelayJob(id: 'j1', to: '+2348031111111', body: 'Hi')]),
    ];
    final id = (await relay.claim()).single;

    await links.unlink(l);
    expect(server.unlinked, ['a']);
    expect(await links.cached(), isEmpty);
    expect(await links.shareableNumbers(), isEmpty, reason: 'replies are no longer shared');
    expect((await campaigns.get(id))!.status, CampaignStatus.cancelled);
  });

  test('a link an admin removed stops its texts here on the next refresh', () async {
    server.links.add(link('a', confirmed: true));
    await links.refresh();
    final campaigns = CampaignRepository(db);
    final relay = RelayRunner(db: db, transport: _Relay(), campaigns: campaigns);
    (relay.transport as _Relay).waiting = [
      const RelayBatch(
          id: 'b1',
          organization: RelayOrganization(id: 'org-a', name: 'Org a'),
          jobs: [RelayJob(id: 'j1', to: '+2348031111111', body: 'Hi')]),
    ];
    final id = (await relay.claim()).single;
    server.links.clear();
    await links.refresh();
    expect((await campaigns.get(id))!.status, CampaignStatus.cancelled);
  });
}

class _Failing extends _Server {
  @override
  Future<void> unlink(String linkId) async => throw const ContactsPlusException('offline');
}

class _Relay implements RelayTransport {
  @override
  Future<Map<String, String?>> takeBack(List<String> jobIds) async => {for (final id in jobIds) id: null};
  List<RelayBatch> waiting = [];
  @override
  Future<List<RelayBatch>> claim({bool priorityOnly = false}) async {
    final out = waiting;
    waiting = [];
    return out;
  }

  @override
  Future<void> report(List<Map<String, dynamic>> results) async {}
  @override
  Future<void> reportSims(List<Map<String, Object?>> sims) async {}
}
