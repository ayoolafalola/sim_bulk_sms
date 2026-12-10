import 'contacts_plus_api.dart';
import 'contacts_plus_auth.dart';
import 'contacts_plus_config.dart';

/// A member's own Contacts++ number they can text from.
class ContactsNumber {
  const ContactsNumber({required this.id, required this.number, this.countryIso, this.ready = true});
  final String id, number;
  final String? countryIso;

  /// Bought but not live yet: shown, but texts wait until it is.
  final bool ready;

  /// "Contacts++ number · +1 320 313 1447" style label (the number as stored).
  String get label => 'Contacts++ number · $number';

  static ContactsNumber fromJson(Map<dynamic, dynamic> j) => ContactsNumber(
        id: '${j['id']}',
        number: '${j['number']}',
        countryIso: j['country_iso'] as String?,
        ready: j['ready'] != false,
      );
}

/// What the member has to text from: their numbers, call credit and today's texts.
class NumberTexting {
  const NumberTexting(
      {this.numbers = const [],
      this.availableCents = 0,
      this.sentToday = 0,
      this.maxPerDay = 200,
      this.allowed = true});

  /// Signed in, but Messages++ hasn't been allowed to text from the
  /// member's Contacts++ number yet (it's asked for separately).
  const NumberTexting.notAllowed() : this(allowed: false);

  final List<ContactsNumber> numbers;
  final int availableCents, sentToday, maxPerDay;
  final bool allowed;

  int get remainingToday => (maxPerDay - sentToday).clamp(0, maxPerDay);

  ContactsNumber? byId(String? id) => id == null ? null : numbers.where((n) => n.id == id).firstOrNull;

  static NumberTexting fromJson(Map<dynamic, dynamic> j) => NumberTexting(
        numbers: [for (final n in (j['numbers'] as List? ?? const []).cast<Map>()) ContactsNumber.fromJson(n)],
        availableCents: (j['available_cents'] as num?)?.toInt() ?? 0,
        sentToday: (j['sent_today'] as num?)?.toInt() ?? 0,
        maxPerDay: (j['max_per_day'] as num?)?.toInt() ?? 200,
      );
}

/// The price of one text to one number, before it goes.
class NumberQuote {
  const NumberQuote(
      {required this.countryIso,
      required this.centsPerSegment,
      this.optedOut = false,
      this.foreign = false,
      this.availableCents = 0});
  final String countryIso;
  final double centsPerSegment;
  final bool optedOut, foreign;
  final int availableCents;

  static NumberQuote fromJson(Map<dynamic, dynamic> j) => NumberQuote(
        countryIso: '${j['country_iso']}',
        centsPerSegment: (j['cents_per_segment'] as num?)?.toDouble() ?? 0,
        optedOut: j['opted_out'] == true,
        foreign: j['foreign'] == true,
        availableCents: (j['available_cents'] as num?)?.toInt() ?? 0,
      );
}

/// Texts to one destination country in an [NumberEstimate].
class CountryCost {
  const CountryCost(
      {required this.countryIso,
      required this.texts,
      required this.cents,
      required this.centsPerSegment,
      this.foreign = false});
  final String countryIso;
  final int texts, cents;
  final double centsPerSegment;
  final bool foreign;
}

/// What a set of texts from the number would cost, before any is sent.
class NumberEstimate {
  const NumberEstimate({
    required this.number,
    required this.total,
    required this.canSend,
    required this.totalCents,
    required this.availableCents,
    required this.remainingToday,
    this.invalid = 0,
    this.unavailable = 0,
    this.optedOut = 0,
    this.countries = const [],
  });
  final String number;
  final int total, canSend, totalCents, availableCents, remainingToday, invalid, unavailable, optedOut;
  final List<CountryCost> countries;

  bool get enoughCredit => totalCents <= availableCents;
  bool get withinToday => canSend <= remainingToday;
  List<CountryCost> get foreign => [
        for (final c in countries)
          if (c.foreign) c
      ];

  static NumberEstimate fromJson(Map<dynamic, dynamic> j) => NumberEstimate(
        number: '${j['number']}',
        total: (j['total'] as num?)?.toInt() ?? 0,
        canSend: (j['can_send'] as num?)?.toInt() ?? 0,
        totalCents: (j['total_cents'] as num?)?.toInt() ?? 0,
        availableCents: (j['available_cents'] as num?)?.toInt() ?? 0,
        remainingToday: (j['remaining_today'] as num?)?.toInt() ?? 0,
        invalid: (j['invalid'] as num?)?.toInt() ?? 0,
        unavailable: (j['unavailable'] as num?)?.toInt() ?? 0,
        optedOut: (j['opted_out'] as num?)?.toInt() ?? 0,
        countries: [
          for (final c in (j['countries'] as List? ?? const []).cast<Map>())
            CountryCost(
              countryIso: '${c['country_iso']}',
              texts: (c['texts'] as num?)?.toInt() ?? 0,
              cents: (c['cents'] as num?)?.toInt() ?? 0,
              centsPerSegment: (c['cents_per_segment'] as num?)?.toDouble() ?? 0,
              foreign: c['foreign'] == true,
            ),
        ],
      );
}

/// A conversation on the member's Contacts++ number.
class NumberThread {
  const NumberThread(
      {required this.numberId,
      required this.number,
      required this.other,
      this.last,
      this.lastAt,
      this.lastIncoming = false,
      this.unread = 0});
  final String numberId, number, other;
  final String? last;
  final DateTime? lastAt;
  final bool lastIncoming;
  final int unread;

  static NumberThread fromJson(Map<dynamic, dynamic> j) => NumberThread(
        numberId: '${j['number_id']}',
        number: '${j['number']}',
        other: '${j['other']}',
        last: j['last'] as String?,
        lastAt: DateTime.tryParse('${j['last_at'] ?? ''}')?.toLocal(),
        lastIncoming: j['last_direction'] == 'in',
        unread: (j['unread'] as num?)?.toInt() ?? 0,
      );
}

/// One text to or from the member's Contacts++ number.
class NumberText {
  const NumberText(
      {required this.id,
      required this.incoming,
      required this.text,
      required this.at,
      this.status,
      this.hasMedia = false});
  final String id;
  final bool incoming, hasMedia;
  final String text;
  final String? status;
  final DateTime at;

  bool get failed => status == 'failed';

  static NumberText fromJson(Map<dynamic, dynamic> j) => NumberText(
        id: '${j['id']}',
        incoming: j['direction'] == 'in',
        text: '${j['text'] ?? ''}',
        status: j['status'] as String?,
        hasMedia: (j['media'] as List?)?.isNotEmpty ?? false,
        at: DateTime.tryParse('${j['created_at'] ?? ''}')?.toLocal() ?? DateTime.now(),
      );
}

/// Result of sending one text from the number.
enum NumberSendOutcome {
  /// The provider took it; it's paid from call credit.
  sent,

  /// Refused before it went (credit, today's limit, a blocked country, an
  /// opt-out): nothing was sent or charged.
  refused,

  /// No answer: it may have gone. Never retried automatically.
  uncertain,
}

/// Texts from the member's own Contacts++ number, paid from their call
/// credit: the numbers, prices before sending, sending, and conversations.
class ContactsNumberService {
  ContactsNumberService(this._auth);
  final ContactsPlusAuth _auth;

  /// Where to get a number (Contacts++ opens it when installed; the website otherwise).
  static final getNumberUrl = Uri.parse('${ContactsPlusConfig.contactsWeb}/app/numbers');

  /// Where to add call credit.
  static final addCreditUrl = Uri.parse('${ContactsPlusConfig.contactsWeb}/app/numbers/credit');

  /// The same places inside the Contacts++ app. On phones, numbers and call
  /// credit are bought only there (App Store / Google Play billing), never on
  /// the website from inside Messages++ (App Store 3.1.1, Play Payments policy).
  static final getNumberAppUrl = Uri.parse('contacts://numbers');
  static final addCreditAppUrl = Uri.parse('contacts://numbers/credit');

  /// Contacts++ in the store, when it isn't installed.
  static final contactsAppStoreUrl = Uri.parse('https://apps.apple.com/app/id6830572753');
  static final contactsPlayStoreUrl =
      Uri.parse('https://play.google.com/store/apps/details?id=com.comeriver.contacts');

  Future<String?> _token() => _auth.accessToken();

  /// Null when signed out; [NumberTexting.notAllowed] until Messages++ may
  /// text from the member's number.
  Future<NumberTexting?> overview() async {
    final token = await _token();
    if (token == null) return null;
    if (await _auth.canTextFromNumber() == false) return const NumberTexting.notAllowed();
    try {
      return NumberTexting.fromJson((await _auth.api.get('/phone-numbers/texting', token: token))['data'] as Map);
    } on ContactsPlusException catch (e) {
      if (e.code == 'insufficient_scope') return const NumberTexting.notAllowed();
      rethrow;
    }
  }

  Future<NumberQuote> quote(String numberId, String to) async {
    final token = await _token();
    if (token == null) {
      throw const ContactsPlusException('Sign in to Contacts++ to text from your number.', statusCode: 401);
    }
    final data = (await _auth.api
        .get('/phone-numbers/$numberId/texts/quote?to=${Uri.encodeQueryComponent(to)}', token: token))['data'] as Map;
    return NumberQuote.fromJson(data['quote'] as Map);
  }

  Future<NumberEstimate> estimate(String numberId, List<({String to, String body})> texts) async {
    final token = await _token();
    if (token == null) {
      throw const ContactsPlusException('Sign in to Contacts++ to text from your number.', statusCode: 401);
    }
    final data = (await _auth.api.post(
        '/phone-numbers/$numberId/texts/estimate',
        {
          'texts': [
            for (final t in texts) {'to': t.to, 'body': t.body}
          ],
        },
        token: token))['data'] as Map;
    return NumberEstimate.fromJson(data['estimate'] as Map);
  }

  Future<({NumberSendOutcome outcome, String? error, String? errorCode})> send(
      String numberId, String to, String body) async {
    final token = await _token();
    if (token == null) {
      return (
        outcome: NumberSendOutcome.refused,
        error: 'Sign in to Contacts++ to text from your number.',
        errorCode: 'signed_out'
      );
    }
    try {
      await _auth.api.post('/phone-numbers/$numberId/texts', {'to': to, 'text': body}, token: token);
      return (outcome: NumberSendOutcome.sent, error: null, errorCode: null);
    } on ContactsPlusException catch (e) {
      if (e.offline) return (outcome: NumberSendOutcome.uncertain, error: e.message, errorCode: 'no_answer');
      if (e.code == 'insufficient_scope') {
        return (
          outcome: NumberSendOutcome.refused,
          error: 'Allow Messages++ to text from your Contacts++ number in Settings › Send settings.',
          errorCode: 'not_allowed'
        );
      }
      final code = switch (e.statusCode) {
        402 => 'no_credit',
        429 => 'daily_limit',
        // The provider didn't take it: it may be worth a retry later, not automatically.
        502 => 'not_sent',
        _ => 'refused',
      };
      return (outcome: NumberSendOutcome.refused, error: e.message, errorCode: code);
    }
  }

  /// Conversations on the member's own numbers, newest first.
  Future<List<NumberThread>> threads() async {
    final token = await _token();
    if (token == null) return const [];
    final data = (await _auth.api.get('/phone-numbers/texts?owner=own', token: token))['data'] as Map;
    return [for (final t in (data['threads'] as List? ?? const []).cast<Map>()) NumberThread.fromJson(t)];
  }

  /// One conversation's latest texts, oldest first (marks it read).
  Future<List<NumberText>> thread(String numberId, String other) async {
    final token = await _token();
    if (token == null) return const [];
    final data = (await _auth.api
        .get('/phone-numbers/$numberId/texts?with=${Uri.encodeQueryComponent(other)}', token: token))['data'] as Map;
    return [for (final m in (data['messages'] as List? ?? const []).cast<Map>()) NumberText.fromJson(m)];
  }
}

/// "2¢" or "$1.23", from US cents (call credit is kept in US cents).
String formatCents(num cents) => cents < 100
    ? '${cents == cents.roundToDouble() ? cents.toInt() : cents.toStringAsFixed(1)}¢'
    : '\$${(cents / 100).toStringAsFixed(2)}';

/// "number:<id>" choices: texts from a Contacts++ number instead of a SIM.
const numberChoicePrefix = 'number:';

String? numberIdOf(String? choice) =>
    choice != null && choice.startsWith(numberChoicePrefix) ? choice.substring(numberChoicePrefix.length) : null;
