import 'package:flutter_test/flutter_test.dart';
import 'package:sim_bulk_sms/core/phone_numbers/phone_normalizer.dart';
import 'package:sim_bulk_sms/data/database/app_database.dart';
import 'package:sim_bulk_sms/data/repositories/campaign_repository.dart';
import 'package:sim_bulk_sms/domain/models/statuses.dart';
import 'package:sim_bulk_sms/domain/services/campaign_planner.dart';
import 'package:sim_bulk_sms/features/relay/relay_runner.dart';
import 'package:sim_bulk_sms/features/replies/campaign_replies.dart';
import 'package:sim_bulk_sms/features/replies/reply_words.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/fakes.dart';

class _Transport implements RelayTransport {
  @override
  Future<Map<String, String?>> takeBack(List<String> jobIds) async => {for (final id in jobIds) id: null};
  List<RelayBatch> waiting = [];
  final reports = <Map<String, dynamic>>[];
  @override
  Future<List<RelayBatch>> claim({bool priorityOnly = false}) async => waiting;
  @override
  Future<void> report(List<Map<String, dynamic>> results) async => reports.addAll(results);
  @override
  Future<void> reportSims(List<Map<String, Object?>> sims) async {}
}

void main() {
  sqfliteFfiInit();
  late Database db;
  late CampaignRepository campaigns;
  late FakeMessagesService phone;
  final normalizer = PhoneNormalizer('NG');
  final now = DateTime.now();
  DateTime ago(int hours) => now.subtract(Duration(hours: hours));
  var job = 0;

  setUp(() async {
    db = await openAppDatabase(databaseFactoryFfi, inMemoryDatabasePath);
    campaigns = CampaignRepository(db);
    phone = FakeMessagesService();
  });
  tearDown(() => db.close());

  /// A campaign that texted [to] at [at]; [api]: its texts came through the API.
  Future<int> campaign(String name, List<String> to, DateTime at,
      {bool api = false, String body = 'Hello', String status = 'sent', String campaignStatus = 'completed'}) async {
    final id = await campaigns.createDraft(name: name, template: body, platform: 'android');
    await campaigns.saveSnapshot(
        id, [for (final p in to) SnapshotRecipient(name: 'Person $p', phoneE164: p, renderedMessage: body)]);
    final iso = at.toUtc().toIso8601String();
    await db.update('campaign_recipients', {'status': status, 'updated_at': iso},
        where: 'campaign_id = ?', whereArgs: [id]);
    await db.update('campaigns', {'status': campaignStatus, 'created_at': iso}, where: 'id = ?', whereArgs: [id]);
    if (api) {
      for (final r in await campaigns.recipients(id)) {
        await db.insert('relay_links', {'job_id': 'job-${job++}', 'campaign_recipient_id': r.id, 'created_at': iso});
      }
    }
    return id;
  }

  Future<List<RepliedCampaign>> load() async =>
      CampaignReplies(campaigns: campaigns, messages: phone).load(await phone.conversations(), normalizer);

  group('the Campaigns list', () {
    test("every day's texts of one API kind share a row; your own campaigns never do", () async {
      final a = await campaign('API · Outreach', ['+2348031111111'], ago(72), api: true);
      await campaign('Harvest', ['+2348031111111'], ago(60));
      await campaign('Harvest', ['+2348031111111'], ago(50));
      await campaign('API · mine', ['+2348031111111'], ago(45));
      await campaign('API · mine', ['+2348031111111'], ago(44));
      final b = await campaign('API · Outreach', ['+2348031111111', '+2348032222222'], ago(24),
          api: true, campaignStatus: 'paused');
      final c = await campaign('API · Outreach', ['+2348033333333'], ago(1), api: true);
      await campaign('API · Invitations', ['+2348033333333'], ago(2), api: true);

      final rows = await campaigns.recentGroups(limit: 20);
      expect(rows.map((g) => g.campaign.name),
          ['API · Outreach', 'API · Invitations', 'API · mine', 'API · mine', 'Harvest', 'Harvest']);
      expect(rows.first.ids, [c, b, a]);
      expect(rows.first.campaign.id, c);
      expect(rows.first.campaign.recipientCount, 4);
      expect(rows.first.campaign.status, CampaignStatus.paused, reason: 'a paused day needs attention');
      expect(await campaigns.countGroups(), 6);
      expect((await campaigns.groupOf(b)).map((x) => x.id), [c, b, a]);
      expect((await campaigns.recentGroups(limit: 1)).single.ids, hasLength(3));
      final counts = await campaigns.statusCountsOf([a, b]);
      expect(counts[b], {RecipientStatus.sent: 2});
    });
  });

  group('replies', () {
    test('go under the last campaign sent before them, with the text they answer', () async {
      final first = await campaign('Harvest', ['+2348031111111', '+2348032222222'], ago(48), body: 'Come on Sunday');
      final second = await campaign('Rehearsal', ['+2348031111111'], ago(24), body: 'Practice at 6');
      phone.receive(1, '08031111111', 'Before any campaign', at: ago(60));
      phone.receive(1, '08031111111', 'I will be there', at: ago(40));
      phone.receive(1, '08031111111', 'Can we do 7?', at: ago(10));
      phone.receive(1, '08031111111', 'Never mind', at: ago(9));
      phone.addSent(2, '08032222222', 'Come on Sunday', 5);
      phone.receive(3, '08039999999', 'Private', at: ago(3));

      final found = await load();
      expect(found.map((c) => (c.campaignId, c.name)), [(second, 'Rehearsal'), (first, 'Harvest')]);
      final p = found.first.people.single;
      expect(p.sent, 'Practice at 6');
      expect(p.replies.map((m) => m.body), ['Can we do 7?', 'Never mind']);
      expect(p.threadId, 1);
      expect(found.last.people.single.replies.map((m) => m.body), ['I will be there']);
    });

    test('to one API kind come together, one row per person', () async {
      await campaign('API · Outreach', ['+2348031111111'], ago(72), api: true, body: 'First');
      await campaign('API · Outreach', ['+2348031111111', '+2348032222222'], ago(24), api: true, body: 'Second');
      phone.receive(1, '+2348031111111', 'Who is this?', at: ago(70));
      phone.receive(1, '+2348031111111', 'STOP', at: ago(5));
      phone.receive(2, '+2348032222222', 'Yes', at: ago(20));

      final c = (await load()).single;
      expect(c.people.map((p) => (p.phone, p.sent, p.latest.body, p.stopped)), [
        ('+2348031111111', 'Second', 'STOP', true),
        ('+2348032222222', 'Second', 'Yes', false),
      ]);
      expect(c.unread, 2);
    });
  });

  test('which words stop and start', () {
    for (final s in ['STOP', 'Stop.', 'stop texting me', 'Unsubscribe', 'END', 'quit!']) {
      expect(replyWord(s), ReplyWord.stop, reason: s);
    }
    for (final s in ['Start', 'UNSTOP']) {
      expect(replyWord(s), ReplyWord.start, reason: s);
    }
    for (final s in ['End of the month is fine', 'Cancel my order please', 'Yes', 'Start at 6?', '', '👍']) {
      expect(replyWord(s), isNull, reason: s);
    }
  });

  group('STOP', () {
    ReplyStops stops() => ReplyStops(db: db, campaigns: campaigns, messages: phone, region: () async => 'NG');
    Future<List<Object?>> listed() async =>
        [for (final r in await db.query('suppression_list', orderBy: 'id')) r['phone_number_normalized']];

    test('puts someone a campaign texted on the list, once, and drops what is waiting for them', () async {
      await campaign('Harvest', ['+2348031111111'], ago(48));
      final waiting = await campaign('Next', ['+2348031111111', '+2348032222222'], ago(1), status: 'pending');
      phone.receive(1, '08031111111', 'STOP', at: ago(20));
      phone.receive(2, '08039999999', 'STOP', at: ago(20)); // no campaign texted them

      expect(await stops().apply(), 1);
      expect(await listed(), ['+2348031111111']);
      expect((await campaigns.recipients(waiting)).map((r) => r.status),
          [RecipientStatus.cancelled, RecipientStatus.pending]);

      // Taken off by hand: the same old STOP doesn't put them back.
      await db.delete('suppression_list');
      expect(await stops().apply(), 0);
      expect(await listed(), isEmpty);
    });

    test('START takes them off again, but not a number added by hand', () async {
      await campaign('Harvest', ['+2348031111111', '+2348032222222'], ago(48));
      await db.insert('suppression_list',
          {'phone_number_normalized': '+2348032222222', 'reason': 'added manually', 'created_at': 'x'});
      phone.receive(1, '08031111111', 'STOP', at: ago(20));
      await stops().apply();
      phone.receive(1, '08031111111', 'START', at: ago(1));
      phone.receive(2, '08032222222', 'START', at: ago(1));
      await stops().apply();
      expect(await listed(), ['+2348032222222']);
    });

    test('nothing is read while another app is the messaging app; it is read later', () async {
      await campaign('Harvest', ['+2348031111111'], ago(48));
      phone.receive(1, '08031111111', 'STOP', at: ago(20));
      phone.isDefaultApp = false;
      expect(await stops().apply(), 0);
      phone.isDefaultApp = true;
      expect(await stops().apply(), 1);
    });

    test("Contacts++'s own texts follow the server's list, a member's API texts this one", () async {
      await db.insert('suppression_list',
          {'phone_number_normalized': '+2348031111111', 'reason': ReplyStops.reason, 'created_at': 'x'});
      final transport = _Transport()
        ..waiting = [
          const RelayBatch(id: 'a', source: 'api', name: 'Sign-in codes', signature: false, jobs: [
            RelayJob(id: 'code', to: '+2348031111111', body: '123456'),
          ]),
          const RelayBatch(id: 'b', source: 'api', name: 'Shop', jobs: [
            RelayJob(id: 'shop', to: '+2348031111111', body: 'Sale'),
          ]),
        ];
      final ids = await RelayRunner(db: db, transport: transport, campaigns: campaigns).claim();
      expect((await campaigns.get(ids.single))!.name, 'API · Sign-in codes');
      expect(transport.reports.single, {'id': 'shop', 'status': 'opted_out', 'error_code': 'opted_out'});
    });
  });
}
