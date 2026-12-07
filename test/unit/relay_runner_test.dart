import 'package:flutter_test/flutter_test.dart';
import 'package:sim_bulk_sms/data/database/app_database.dart';
import 'package:sim_bulk_sms/data/repositories/campaign_repository.dart';
import 'package:sim_bulk_sms/domain/models/statuses.dart';
import 'package:sim_bulk_sms/features/relay/relay_runner.dart';
import 'package:sim_bulk_sms/platform/sms/sms_capability_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Transport implements RelayTransport {
  List<RelayBatch> waiting = [];
  final reports = <Map<String, dynamic>>[];
  @override
  Future<List<RelayBatch>> claim() async {
    final out = waiting;
    waiting = [];
    return out;
  }

  @override
  Future<void> report(List<Map<String, dynamic>> results) async => reports.addAll(results);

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
      [{'slot': 1, 'label': 'MTN NG · Work'}, {'slot': 2, 'label': 'Airtel'}],
    ]);
    await runner.reportSims(const [SimSubscription(id: 3, slotIndex: 0, carrier: 'MTN NG')]);
    expect(transport.simReports.last, [{'slot': 1, 'label': 'MTN NG'}]);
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
}
