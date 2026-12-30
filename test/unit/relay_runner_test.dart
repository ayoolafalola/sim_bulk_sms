import 'package:flutter_test/flutter_test.dart';
import 'package:sim_bulk_sms/data/database/app_database.dart';
import 'package:sim_bulk_sms/data/repositories/campaign_repository.dart';
import 'package:sim_bulk_sms/domain/models/statuses.dart';
import 'package:sim_bulk_sms/features/campaigns/campaign_labels.dart';
import 'package:sim_bulk_sms/domain/models/send_settings.dart';
import 'package:sim_bulk_sms/features/relay/relay_runner.dart';
import 'package:sim_bulk_sms/features/sms_sending/sim_health.dart';
import 'package:sim_bulk_sms/platform/sms/sms_capability_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Transport implements RelayTransport {
  List<RelayBatch> waiting = [];
  final reports = <Map<String, dynamic>>[];
  @override
  Future<List<RelayBatch>> claim({bool priorityOnly = false}) async {
    final out = waiting;
    waiting = [];
    return out;
  }

  @override
  Future<void> report(List<Map<String, dynamic>> results) async => reports.addAll(results);

  Map<String, String?>? answers;
  final asked = <String>[];
  @override
  Future<Map<String, String?>> takeBack(List<String> jobIds) async {
    asked.addAll(jobIds);
    if (answers == null) throw Exception('offline');
    return answers!;
  }

  final simReports = <List<Map<String, Object?>>>[];
  @override
  Future<void> reportSims(List<Map<String, Object?>> sims) async => simReports.add(sims);
}

void main() {
  sqfliteFfiInit();
  late Database db;
  late _Transport transport;
  late RelayRunner runner;
  late CampaignRepository campaigns;

  setUp(() async {
    db = await openAppDatabase(databaseFactoryFfi, inMemoryDatabasePath);
    transport = _Transport();
    campaigns = CampaignRepository(db);
    runner = RelayRunner(db: db, transport: transport, campaigns: campaigns);
  });
  tearDown(() => db.close());

  test('texts from the web become a ready campaign; opted-out numbers are never texted', () async {
    await db.insert('suppression_list', {'phone_number_normalized': '+2348039999999', 'created_at': '2026-11-11'});
    transport.waiting = [
      const RelayBatch(id: 'b1', name: 'Choir', jobs: [
        RelayJob(id: 'j1', to: '+2348031111111', body: 'Practice at 6', name: 'Bola'),
        RelayJob(id: 'j2', to: '+2348039999999', body: 'Practice at 6'),
      ]),
    ];

    final ids = await runner.claim();

    final campaign = (await campaigns.get(ids.single))!;
    expect(campaign.name, 'From the web · Choir');
    final recipients = await campaigns.recipients(ids.single);
    expect(recipients.map((r) => r.phone), ['+2348031111111']);
    expect(transport.reports, [
      {'id': 'j2', 'status': 'opted_out', 'error_code': 'opted_out'},
    ]);
  });

  test('priority texts get a campaign of their own, also from a server that only names them', () async {
    transport.waiting = [
      const RelayBatch(id: 'b1', name: 'App texts', source: 'api', signature: false, priority: true,
          jobs: [RelayJob(id: 'j1', to: '+2348031111111', body: 'Help')]),
      const RelayBatch(id: 'b2', name: 'App texts', source: 'api', signature: false,
          jobs: [RelayJob(id: 'j2', to: '+2348032222222', body: 'News')]),
      const RelayBatch(id: 'b3', name: 'Sign-in codes', source: 'api', signature: false,
          jobs: [RelayJob(id: 'j3', to: '+2348033333333', body: 'Code')]),
      // A developer's batch with that name keeps its signature: not ours.
      const RelayBatch(id: 'b4', name: 'Sign-in codes', source: 'api', priority: true,
          jobs: [RelayJob(id: 'j4', to: '+2348034444444', body: 'Code')]),
    ];
    final ids = await runner.claim();
    expect(ids, hasLength(4));
    expect(await campaigns.priorityDue(), [ids[0], ids[2]]);
    expect(await campaigns.hasPriority(), isTrue);
  });

  test('a text sent again by hand is asked for first, and its result is reported afresh', () async {
    transport.waiting = [
      const RelayBatch(id: 'b1', jobs: [
        RelayJob(id: 'j1', to: '+2348031111111', body: 'Hi'),
        RelayJob(id: 'j2', to: '+2348032222222', body: 'Hi'),
      ]),
    ];
    final id = (await runner.claim()).single;
    final people = await campaigns.recipients(id);
    await db.update('campaign_recipients', {'status': 'failed', 'last_error_code': 'generic_failure'});
    await runner.reportResults();
    transport.reports.clear();
    expect(await runner.fromContacts(id), {people[0].id, people[1].id});

    await expectLater(runner.takeBack([people[0].id]), throwsException);
    transport.answers = {'j1': null, 'j2': 'already'};
    expect(await runner.takeBack([people[0].id, people[1].id, 999]), {people[0].id: null, people[1].id: 'already'});

    await db.update('campaign_recipients', {'status': 'delivered', 'last_error_code': null},
        where: 'id = ?', whereArgs: [people[0].id]);
    await runner.reportResults();
    expect([for (final r in transport.reports) (r['id'], r['status'])], [('j1', 'sent'), ('j1', 'delivered')]);
  });

  test('a text handed out again is not made into a second campaign', () async {
    const batch = RelayBatch(id: 'b1', jobs: [RelayJob(id: 'j1', to: '+2348031111111', body: 'Hi')]);
    transport.waiting = [batch];
    final first = await runner.claim();
    transport.waiting = [batch];

    expect(await runner.claim(), isEmpty);
    expect(await runner.unstarted(), first, reason: 'the held one is still sent from here');
    expect(transport.reports, isEmpty);
  });

  test('results go back once per change, with "sent" before "delivered"', () async {
    transport.waiting = [
      const RelayBatch(id: 'b1', jobs: [RelayJob(id: 'j1', to: '+2348031111111', body: 'Hi')]),
    ];
    final id = (await runner.claim()).single;
    final row = (await campaigns.recipients(id)).single;

    expect(await runner.reportResults(), 0, reason: 'still pending');
    await db.update('campaign_recipients', {'status': 'delivered'}, where: 'id = ?', whereArgs: [row.id]);
    await runner.reportResults();
    expect(transport.reports.map((r) => r['status']), ['sent', 'delivered']);
    expect(await runner.reportResults(), 0);
  });

  test('results say which SIM sent each text, and why one failed', () async {
    transport.waiting = [
      const RelayBatch(id: 'b1', jobs: [
        RelayJob(id: 'j1', to: '+2348031111111', body: 'Hi'),
        RelayJob(id: 'j2', to: '+2348032222222', body: 'Hi'),
      ]),
    ];
    final id = (await runner.claim()).single;
    final rows = await campaigns.recipients(id);
    await db.update('campaign_recipients', {'status': 'sent', 'last_sim': 'SIM 1 · MTN NG'},
        where: 'id = ?', whereArgs: [rows[0].id]);
    await db.update('campaign_recipients', {
      'status': 'failed', 'last_sim': 'SIM 2 · Airtel', 'last_error_code': 'no_service',
      'last_error_message': 'No mobile signal (code 4)',
    }, where: 'id = ?', whereArgs: [rows[1].id]);

    await runner.reportResults();
    expect(transport.reports, [
      {'id': 'j1', 'status': 'sent', 'channel': 'sms', 'sim': 'SIM 1 · MTN NG'},
      {'id': 'j2', 'status': 'failed', 'channel': 'sms', 'error_code': 'no_service',
        'error': 'No mobile signal (code 4)', 'sim': 'SIM 2 · Airtel'},
    ]);
  });

  test('claimed texts that never started sending are picked up again', () async {
    transport.waiting = [
      const RelayBatch(id: 'b1', name: 'Choir', jobs: [RelayJob(id: 'j1', to: '+2348031111111', body: 'Hi')]),
      const RelayBatch(id: 'b2', name: 'Ushers', jobs: [RelayJob(id: 'j2', to: '+2348032222222', body: 'Hello')]),
    ];
    final ids = await runner.claim();
    expect(await runner.unstarted(), ids, reason: 'both still ready, never started');

    await db.update('campaigns', {'status': 'running'}, where: 'id = ?', whereArgs: [ids.first]);
    expect(await runner.unstarted(), [ids.last]);

    await db.update('campaigns', {'status': 'running'}, where: 'id = ?', whereArgs: [ids.last]);
    expect(await runner.unstarted(), isEmpty);
  });

  test('the SIM chosen on the web goes with its texts; different choices stay apart', () async {
    transport.waiting = [
      const RelayBatch(id: 'b1', name: 'Choir', sim: '2', jobs: [RelayJob(id: 'j1', to: '+2348031111111', body: 'Hi')]),
      const RelayBatch(id: 'b2', name: 'Choir', jobs: [RelayJob(id: 'j2', to: '+2348032222222', body: 'Hi')]),
      const RelayBatch(id: 'b3', name: 'Choir', sim: '2', jobs: [RelayJob(id: 'j3', to: '+2348033333333', body: 'Hi')]),
    ];
    final ids = await runner.claim();
    expect(ids, hasLength(2));
    expect((await campaigns.get(ids.first))!.simChoice, '2');
    expect((await campaigns.recipients(ids.first)).map((r) => r.phone), ['+2348031111111', '+2348033333333']);
    expect((await campaigns.get(ids.last))!.simChoice, isNull);
  });

  test("the phone's SIMs go to the server by slot and carrier, again only when they change", () async {
    const subs = [
      SimSubscription(id: 7, slotIndex: 1, label: 'SIM 2', carrier: 'Airtel'),
      SimSubscription(id: 3, slotIndex: 0, label: 'Work', carrier: 'MTN NG'),
    ];
    await runner.reportSims(subs);
    await runner.reportSims(subs);
    expect(transport.simReports, [
      [{'slot': 1, 'label': 'MTN NG · Work', 'state': 'ok'}, {'slot': 2, 'label': 'Airtel', 'state': 'ok'}],
    ]);
    await runner.reportSims(const [SimSubscription(id: 3, slotIndex: 0, carrier: 'MTN NG')]);
    expect(transport.simReports.last, [{'slot': 1, 'label': 'MTN NG', 'state': 'ok'}]);

    // One turned off in Send settings: Contacts++ doesn't hear of it. One in trouble says so.
    await runner.reportSims(subs,
        cfg: const SendSettings(simRules: {2: SimRule()}, otherSimsOn: false),
        health: {2: SimState(refused: 5, reason: 'No airtime', pausedAt: DateTime(2026), retryAt: DateTime(2026))});
    expect(transport.simReports.last, [
      {'slot': 2, 'label': 'Airtel', 'state': 'paused', 'refused': 5, 'reason': 'No airtime'},
    ]);
    final reports = transport.simReports.length;
    await runner.reportSims(const []);
    expect(transport.simReports, hasLength(reports), reason: 'a phone that lists no SIMs says nothing');
  });

  test("the day's texts of one kind share a campaign, even after it finished", () async {
    transport.waiting = [
      const RelayBatch(id: 'b1', name: 'Invitations', source: 'api', jobs: [RelayJob(id: 'j1', to: '+2348031111111', body: 'Join')]),
      const RelayBatch(id: 'b2', name: 'Invitations', source: 'api', jobs: [RelayJob(id: 'j2', to: '+2348032222222', body: 'Join')]),
      const RelayBatch(id: 'b3', name: 'Receipts', source: 'api', jobs: [RelayJob(id: 'j3', to: '+2348033333333', body: 'Paid')]),
    ];
    final ids = await runner.claim();
    expect(ids, hasLength(2));
    final invitations = ids.first;
    expect((await campaigns.get(invitations))!.name, 'API · Invitations');
    expect((await campaigns.recipients(invitations)).map((r) => r.phone), ['+2348031111111', '+2348032222222']);

    await db.update('campaign_recipients', {'status': 'delivered'}, where: 'campaign_id = ?', whereArgs: [invitations]);
    await db.update('campaigns', {'status': 'completed'}, where: 'id = ?', whereArgs: [invitations]);
    transport.waiting = [
      const RelayBatch(id: 'b4', name: 'Invitations', source: 'api', jobs: [RelayJob(id: 'j4', to: '+2348034444444', body: 'Join')]),
    ];

    expect(await runner.claim(), [invitations]);
    final c = (await campaigns.get(invitations))!;
    expect((c.status, c.recipientCount), (CampaignStatus.ready, 3));
    expect((await campaigns.statusCounts(invitations))[RecipientStatus.pending], 1, reason: 'only the new one is sent');
  });

  test('texts for a campaign that is sending join it without asking to start it again', () async {
    transport.waiting = [
      const RelayBatch(id: 'b1', name: 'Invitations', source: 'api', jobs: [RelayJob(id: 'j1', to: '+2348031111111', body: 'Join')]),
    ];
    final id = (await runner.claim()).single;
    await db.update('campaigns', {'status': 'running'}, where: 'id = ?', whereArgs: [id]);
    transport.waiting = [
      const RelayBatch(id: 'b2', name: 'Invitations', source: 'api', jobs: [RelayJob(id: 'j2', to: '+2348032222222', body: 'Join')]),
    ];

    expect(await runner.claim(), isEmpty);
    expect((await campaigns.get(id))!.status, CampaignStatus.running);
    expect(await campaigns.recipients(id), hasLength(2));
  });

  test("Comeriver's own texts are marked to go without the signature, apart from a member's", () async {
    transport.waiting = [
      const RelayBatch(id: 'b1', name: 'Invitations', source: 'api', signature: false,
          jobs: [RelayJob(id: 'j1', to: '+2348031111111', body: 'Join')]),
      const RelayBatch(id: 'b2', name: 'Invitations', source: 'api',
          jobs: [RelayJob(id: 'j2', to: '+2348032222222', body: 'Join')]),
    ];
    final ids = await runner.claim();
    expect(ids, hasLength(2), reason: 'never mixed in one campaign');
    expect([for (final id in ids) await campaigns.signatureOff(id)], [true, false]);

    transport.waiting = [
      const RelayBatch(id: 'b3', name: 'Invitations', source: 'api', signature: false,
          jobs: [RelayJob(id: 'j3', to: '+2348033333333', body: 'Join')]),
    ];
    await runner.claim();
    expect(await campaigns.recipients(ids.first), hasLength(2));
  });

  test('a campaign you cancelled is not reused', () async {
    const batch = RelayBatch(id: 'b1', name: 'Invitations', source: 'api', jobs: [RelayJob(id: 'j1', to: '+2348031111111', body: 'Join')]);
    transport.waiting = [batch];
    final first = (await runner.claim()).single;
    await db.update('campaigns', {'status': 'cancelled'}, where: 'id = ?', whereArgs: [first]);
    transport.waiting = [
      const RelayBatch(id: 'b2', name: 'Invitations', source: 'api', jobs: [RelayJob(id: 'j2', to: '+2348032222222', body: 'Join')]),
    ];

    expect((await runner.claim()).single, isNot(first));
  });

  test("an organisation's texts are labelled for it, go without the signature, from the link's SIM", () async {
    transport.waiting = [
      const RelayBatch(
          id: 'b1',
          name: 'Sunday reminder',
          source: 'organization',
          signature: false,
          sim: '2',
          organization: RelayOrganization(id: 'org-1', name: "St Mary's Choir"),
          jobs: [RelayJob(id: 'j1', to: '+2348031111111', body: 'Practice at 6')]),
      // A reply from the shared inbox: named after the organisation itself.
      const RelayBatch(
          id: 'b2',
          name: "St Mary's Choir",
          source: 'organization',
          signature: false,
          organization: RelayOrganization(id: 'org-1', name: "St Mary's Choir"),
          jobs: [RelayJob(id: 'j2', to: '+2348032222222', body: 'Thanks!')]),
    ];
    final ids = await runner.claim();
    final made = [for (final id in ids) (await campaigns.get(id))!];

    expect(made.map((c) => c.name), ["For St Mary's Choir · Sunday reminder", "For St Mary's Choir"]);
    expect([for (final id in ids) await campaigns.signatureOff(id)], [true, true]);
    expect(made.first.simChoice, '2');
    expect((await db.query('relay_links', columns: ['organization_id'])).map((r) => r['organization_id']),
        everyElement('org-1'));
  });

  test('relayed texts are named by where they come from', () {
    expect(
        relayCampaignName(const RelayBatch(id: 'b', jobs: [], name: 'Choir')), 'From the web · Choir');
    expect(
        relayCampaignName(const RelayBatch(
            id: 'b', jobs: [], name: '', organization: RelayOrganization(id: 'o', name: 'Rotary'))),
        'For Rotary');
  });

  test("pausing an organisation's link stops its texts here; resuming carries them on", () async {
    const org = RelayOrganization(id: 'org-1', name: 'Rotary');
    transport.waiting = [
      const RelayBatch(id: 'b1', organization: org, signature: false, jobs: [RelayJob(id: 'j1', to: '+2348031111111', body: 'Hi')]),
      const RelayBatch(id: 'b2', name: 'Mine', jobs: [RelayJob(id: 'j2', to: '+2348032222222', body: 'Hi')]),
    ];
    final ids = await runner.claim();
    await db.update('campaigns', {'status': 'running'}, where: 'id = ?', whereArgs: [ids.first]);

    await RelayRunner.pauseForOrganization(db, 'org-1');
    final paused = (await campaigns.get(ids.first))!;
    expect(paused.status, CampaignStatus.paused);
    expect(paused.pausedReason, 'organization');
    expect(pausedReasonText(paused), contains('Settings › Organisations'), reason: 'why Resume is off');
    expect((await campaigns.get(ids.last))!.status, CampaignStatus.ready, reason: "the member's own texts go on");
    expect(await runner.unstarted(), [ids.last]);

    expect(await RelayRunner.resumeForOrganization(db, 'org-1'), [ids.first]);
    expect(await runner.unstarted(), ids, reason: 'sent from here again');
  });

  test('texts for a paused organisation that still arrive wait, paused', () async {
    await db.insert('org_links', {'id': 'l1', 'organization_id': 'org-1', 'organization_name': 'Rotary', 'confirmed': 1, 'paused': 1});
    transport.waiting = [
      const RelayBatch(
          id: 'b1',
          organization: RelayOrganization(id: 'org-1', name: 'Rotary'),
          jobs: [RelayJob(id: 'j1', to: '+2348031111111', body: 'Hi')]),
    ];
    expect(await runner.claim(), isEmpty);
    final c = (await campaigns.recent()).single;
    expect(c.status, CampaignStatus.paused);
    expect(c.pausedReason, 'organization');
  });

  test("unlinking cancels the organisation's texts not yet sent, and reports them", () async {
    transport.waiting = [
      const RelayBatch(
          id: 'b1',
          organization: RelayOrganization(id: 'org-1', name: 'Rotary'),
          jobs: [RelayJob(id: 'j1', to: '+2348031111111', body: 'Hi')]),
    ];
    final id = (await runner.claim()).single;
    await RelayRunner.cancelForOrganization(db, 'org-1');
    expect((await campaigns.get(id))!.status, CampaignStatus.cancelled);
    await runner.reportResults();
    expect(transport.reports.single, containsPair('status', 'cancelled'));
  });

  test('after signing in again the results are told once more, and only then', () async {
    var signIn = 's-1';
    final signedIn = RelayRunner(db: db, transport: transport, campaigns: campaigns, signInId: () async => signIn);
    transport.waiting = [
      const RelayBatch(id: 'b1', jobs: [
        RelayJob(id: 'j1', to: '+2348031111111', body: 'Hi'),
        RelayJob(id: 'j2', to: '+2348032222222', body: 'Hi'),
      ]),
    ];
    final id = (await signedIn.claim()).single;
    await db.update('campaign_recipients', {'status': 'delivered'},
        where: 'campaign_id = ? AND phone_number_snapshot = ?', whereArgs: [id, '+2348031111111']);
    await signedIn.reportResults();
    transport.reports.clear();
    await signedIn.reportResults();
    expect(transport.reports, isEmpty);

    signIn = 's-2';
    await signedIn.reportResults();
    // One still waiting to be sent has no result to tell.
    expect(transport.reports.map((r) => '${r['id']} ${r['status']}'), ['j1 sent', 'j1 delivered']);
    transport.reports.clear();
    await signedIn.reportResults();
    expect(transport.reports, isEmpty);
  });
}
