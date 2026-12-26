import 'package:flutter_test/flutter_test.dart';
import 'package:sim_bulk_sms/core/phone_numbers/phone_normalizer.dart';
import 'package:sim_bulk_sms/data/database/app_database.dart';
import 'package:sim_bulk_sms/features/organizations/inbound_forwarder.dart';
import 'package:sim_bulk_sms/features/organizations/organization_links.dart';
import 'package:sim_bulk_sms/platform/contacts_plus/contacts_plus_api.dart';
import 'package:sim_bulk_sms/platform/messages/messages_service.dart';
import 'package:sim_bulk_sms/platform/sms/sms_capability_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Server implements OrgLinksTransport {
  final sent = <Map<String, dynamic>>[];
  ContactsPlusException? fail, failFetch;
  var links = <Map<String, dynamic>>[];
  var shareable = <OrgShareable>[];
  int fetches = 0;
  @override
  Future<({List<Map<String, dynamic>> links, List<OrgShareable> shareable})> fetch() async {
    fetches++;
    if (failFetch != null) throw failFetch!;
    return (links: links, shareable: shareable);
  }

  @override
  Future<Map<String, dynamic>> answer(String linkId, Map<String, dynamic> body) async => const {};
  @override
  Future<void> unlink(String linkId) async {}
  @override
  Future<void> inbound(List<Map<String, dynamic>> texts) async {
    if (fail != null) throw fail!;
    sent.addAll(texts);
  }
}

/// The phone's message store, as Messages++ reads it while the default messaging app.
class _Phone implements MessagesService {
  final texts = <StoredMessage>[];
  bool isDefaultApp = true;

  @override
  Future<bool> isDefault() async => isDefaultApp;
  @override
  Future<List<ConversationSummary>> conversations() async => [
        for (final a in texts.map((t) => t.address).toSet())
          ConversationSummary(
              threadId: a.hashCode,
              addresses: [a],
              snippet: '',
              date: texts.where((t) => t.address == a).map((t) => t.date).reduce((x, y) => x.isAfter(y) ? x : y)),
      ];
  @override
  Future<List<StoredMessage>> messages(int threadId, {int limit = 200}) async =>
      texts.where((t) => t.address.hashCode == threadId).toList();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  sqfliteFfiInit();
  late Database db;
  late _Server server;
  late _Phone phone;
  late OrganizationLinks links;
  late InboundForwarder forwarder;
  var now = DateTime.utc(2026, 12, 16, 9);
  var sims = <SimSubscription>[];

  Future<void> addLink(String org,
      {bool confirmed = true, bool shareAll = false, String? sim, List<String> numbers = const []}) async {
    await db.insert('org_links', {
      'id': 'link-$org',
      'organization_id': org,
      'organization_name': org,
      'confirmed': confirmed ? 1 : 0,
      'share_all': shareAll ? 1 : 0,
      'sim': sim,
    });
    for (final n in numbers) {
      await db.insert('org_shareable', {'organization_id': org, 'phone': n});
    }
  }

  setUp(() async {
    db = await openAppDatabase(databaseFactoryFfi, inMemoryDatabasePath);
    server = _Server();
    phone = _Phone();
    now = DateTime.utc(2026, 12, 16, 9);
    sims = [];
    links = OrganizationLinks(db: db, transport: server);
    forwarder = InboundForwarder(
        db: db, links: links, messages: phone, region: () async => 'NG', sims: () async => sims, clock: () => now);
  });
  tearDown(() => db.close());

  group('which texts may be shared', () {
    final normalizer = PhoneNormalizer('NG');
    const linked = OrgLink(id: 'l', organizationId: 'org', organizationName: 'Org', confirmed: true);
    final shareable = {
      'org': {'+2348031111111'}
    };
    List<String> forText(String from,
            {List<OrgLink> links = const [linked], int? subId, List<SimSubscription> sims = const []}) =>
        organizationsFor(IncomingText(from: from, body: 'Yes', at: DateTime(2026), subId: subId),
            links: links, shareable: shareable, normalizer: normalizer, sims: sims);

    test('a reply from a number the organisation texted goes, however the phone writes it', () {
      expect(forText('+2348031111111'), ['org']);
      expect(forText('08031111111'), ['org']);
    });

    test('anyone else stays on the phone', () {
      expect(forText('+2348039999999'), isEmpty);
      expect(forText('MTN'), isEmpty);
      expect(forText(''), isEmpty);
    });

    test('a link still waiting for an answer never shares', () {
      expect(forText('+2348031111111', links: const [OrgLink(id: 'l', organizationId: 'org', organizationName: 'Org')]),
          isEmpty);
    });

    test("'only for the organisation' shares texts on its SIM, never the other SIM's", () {
      const all =
          OrgLink(id: 'l', organizationId: 'org', organizationName: 'Org', confirmed: true, shareAll: true, sim: '2');
      const twoSims = [SimSubscription(id: 11, slotIndex: 0), SimSubscription(id: 22, slotIndex: 1)];
      expect(forText('+2348039999999', links: const [all], subId: 22, sims: twoSims), ['org']);
      expect(forText('+2348039999999', links: const [all], subId: 11, sims: twoSims), isEmpty);
      expect(forText('+2348039999999', links: const [all], sims: twoSims), isEmpty, reason: 'SIM unknown');
      expect(
          forText('+2348039999999', links: const [all], sims: const [SimSubscription(id: 22, slotIndex: 1)]), ['org'],
          reason: 'a phone with one SIM');
    });
  });

  test("replies to Contacts++'s own texts from the last 30 days go once, an organisation's never", () async {
    server.links = [
      {'id': 'p', 'organization': {'id': InboundForwarder.platformId, 'name': 'Contacts++'}, 'confirmed': true},
      {'id': 'o', 'organization': {'id': 'org', 'name': 'Org'}, 'confirmed': true},
    ];
    server.shareable = const [
      OrgShareable(organizationId: InboundForwarder.platformId, shareAll: false, numbers: ['+2348031111111']),
      OrgShareable(organizationId: 'org', shareAll: false, numbers: ['+2348032222222']),
    ];
    await links.refresh();
    StoredMessage text(int id, String from, String body, Duration ago) => StoredMessage(
        id: id, address: from, body: body, date: now.subtract(ago), status: StoredStatus.received);
    phone.texts.addAll([
      text(1, '08031111111', 'STOP', const Duration(days: 5)),
      text(2, '08031111111', 'Old', const Duration(days: 40)),
      text(3, '08032222222', 'For the organisation', const Duration(days: 5)),
      text(4, '08039999999', 'Private', const Duration(days: 5)),
    ]);

    // Contacts++ can't be reached: the catch-up waits.
    server.failFetch = const ContactsPlusException('offline');
    expect(await forwarder.share(), 0);
    server.failFetch = null;
    expect(await forwarder.share(), 1);
    expect(server.sent.single['body'], 'STOP');
    expect(server.sent.single['organization_id'], InboundForwarder.platformId);
    expect(await forwarder.share(), 0);
  });

  test('the first look only starts the clock: earlier texts are never shared', () async {
    await addLink('org', numbers: ['+2348031111111']);
    phone.texts.add(StoredMessage(
        id: 1,
        address: '+2348031111111',
        body: 'Old',
        date: now.subtract(const Duration(days: 1)),
        status: StoredStatus.received));
    expect(await forwarder.scan(), 0);
    expect(await db.query('org_inbound_queue'), isEmpty);
  });

  test('only shareable replies are queued and sent; the rest never leave the phone', () async {
    await addLink('org', numbers: ['+2348031111111']);
    await forwarder.scan();
    now = now.add(const Duration(minutes: 5));
    phone.texts.addAll([
      StoredMessage(id: 1, address: '08031111111', body: 'Count me in', date: now, status: StoredStatus.received),
      StoredMessage(id: 2, address: '+2348039999999', body: 'Private', date: now, status: StoredStatus.received),
      StoredMessage(id: 3, address: '+2348031111111', body: 'My own text', date: now, status: StoredStatus.sent),
    ]);
    expect(await forwarder.scan(), 1);
    expect(await forwarder.scan(), 0, reason: 'each text once');
    await forwarder.flush();
    expect(server.sent, [
      {
        'organization_id': 'org',
        'from': '08031111111',
        'body': 'Count me in',
        'received_at': now.toIso8601String(),
        'country_iso': 'NG',
      }
    ]);
    expect(await db.query('org_inbound_queue'), isEmpty);
  });

  test('offline: kept and sent later; refused: dropped', () async {
    await addLink('org', numbers: ['+2348031111111']);
    await forwarder.enqueue([IncomingText(from: '+2348031111111', body: 'Yes', at: now)]);
    server.fail = const ContactsPlusException('offline');
    await forwarder.flush();
    expect(await db.query('org_inbound_queue'), hasLength(1));
    server.fail = null;
    expect(await forwarder.flush(), 1);
    expect(server.sent, hasLength(1));

    await forwarder
        .enqueue([IncomingText(from: '+2348031111111', body: 'Again', at: now.add(const Duration(seconds: 1)))]);
    server.fail = const ContactsPlusException('No longer linked', statusCode: 422);
    await forwarder.flush();
    expect(await db.query('org_inbound_queue'), isEmpty);
  });

  test('a reply to a text sent minutes ago is shared: the numbers are loaded first', () async {
    await addLink('org');
    await forwarder.share();
    expect(server.fetches, 0, reason: 'nothing new arrived');
    server.links = [
      {
        'id': 'link-org',
        'organization': {'id': 'org', 'name': 'org'},
        'confirmed': true
      }
    ];
    server.shareable = [
      const OrgShareable(organizationId: 'org', shareAll: false, numbers: ['+2348031111111'])
    ];
    now = now.add(const Duration(minutes: 1));
    phone.texts.addAll([
      StoredMessage(id: 1, address: '08031111111', body: 'STOP', date: now, status: StoredStatus.received),
      StoredMessage(id: 2, address: '08039999999', body: 'Private', date: now, status: StoredStatus.received),
    ]);

    // Can't be loaded: kept for the next try, not skipped.
    server.failFetch = const ContactsPlusException('offline');
    await forwarder.share();
    expect(server.sent, isEmpty);

    server.failFetch = null;
    await forwarder.share();
    expect(server.sent.map((t) => t['body']), ['STOP']);
    await forwarder.share();
    expect(server.sent, hasLength(1));
  });

  test('nothing is read while Messages++ is not the messaging app', () async {
    await addLink('org', numbers: ['+2348031111111']);
    await forwarder.scan();
    phone.isDefaultApp = false;
    now = now.add(const Duration(minutes: 1));
    phone.texts
        .add(StoredMessage(id: 1, address: '+2348031111111', body: 'Yes', date: now, status: StoredStatus.received));
    expect(await forwarder.scan(), 0);
  });

  test("a local number is read in the SIM's own country, and that country goes with it", () async {
    // A Ghanaian SIM in a phone whose Send settings say Nigeria.
    sims = [const SimSubscription(id: 7, slotIndex: 0, countryIso: 'GH')];
    await addLink('org', numbers: ['+233241234567']);
    await forwarder.enqueue([IncomingText(from: '0241234567', body: 'Yes', at: now, subId: 7)]);
    await forwarder.flush();
    expect(server.sent.single['country_iso'], 'GH');
  });

  test('which country a text is read in', () {
    final t = IncomingText(from: '0241234567', body: '', at: now, subId: 2);
    const gh = SimSubscription(id: 1, slotIndex: 0, countryIso: 'GH');
    const ng = SimSubscription(id: 2, slotIndex: 1, countryIso: 'NG');
    expect(countryFor(t, const [gh, ng], fallback: 'KE'), 'NG', reason: 'the SIM it came in on');
    expect(countryFor(IncomingText(from: '', body: '', at: now), const [gh, ng], fallback: 'KE'), 'KE',
        reason: 'two countries, SIM unknown: Send settings');
    expect(countryFor(IncomingText(from: '', body: '', at: now), const [gh], fallback: 'ke'), 'GH');
    expect(countryFor(t, const [], fallback: 'ng'), 'NG');
  });
}
