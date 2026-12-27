import 'package:sqflite/sqflite.dart';
import '../../domain/models/campaign.dart';
import '../../domain/models/channels.dart';
import '../../domain/models/statuses.dart';
import '../../domain/services/campaign_outcome.dart';
import '../../domain/services/recipient_state_machine.dart';
import '../../domain/services/sim_refusal.dart';
import '../../platform/sms/sms_capability_service.dart';
import 'campaign_repository.dart';

String _now() => DateTime.now().toUtc().toIso8601String();

class AttemptRefusedException implements Exception {
  AttemptRefusedException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Persistent send queue. Every attempt row is written BEFORE the native send is
/// invoked, so a crash can only produce an `unknown` outcome, never a silent
/// duplicate. All status changes go through [RecipientStateMachine].
class AttemptRepository {
  AttemptRepository(this._db);
  final Database _db;

  static const _inFlight = "('prepared','submitted','awaiting_user_action')";

  /// The next pending row, optionally only on one [channel].
  Future<CampaignRecipient?> nextPending(int campaignId, {MessageChannel? channel}) async {
    final rows = await _db.query('campaign_recipients',
        where: "campaign_id = ? AND status = 'pending'${channel == null ? '' : ' AND channel = ?'}",
        whereArgs: [campaignId, if (channel != null) channel == MessageChannel.email ? 'email' : 'sms'],
        orderBy: 'id', limit: 1);
    return rows.isEmpty ? null : recipientFromRow(rows.first);
  }

  /// Records the exact text an attempt sends (message plus signature).
  Future<void> setSentBody(int attemptId, String body) =>
      _db.update('send_attempts', {'sent_body': body}, where: 'id = ?', whereArgs: [attemptId]);

  /// The SIM a text went from, on the attempt and on its recipient.
  Future<void> setSim(int attemptId, String sim) => _db.transaction((txn) async {
        await txn.update('send_attempts', {'sim': sim}, where: 'id = ?', whereArgs: [attemptId]);
        await txn.rawUpdate(
            'UPDATE campaign_recipients SET last_sim = ? WHERE id = '
            '(SELECT campaign_recipient_id FROM send_attempts WHERE id = ?)',
            [sim, attemptId]);
      });

  /// Stores the provider's id for a sent email (e.g. Mailgun's message id).
  Future<void> setOperationId(int attemptId, String id) =>
      _db.update('send_attempts', {'native_operation_id': id}, where: 'id = ?', whereArgs: [attemptId]);

  /// When emails were handed to the email provider since [since] (for the email limits).
  Future<List<DateTime>> emailSendTimesSince(DateTime since) async {
    final rows = await _db.query('send_attempts', columns: ['initiated_at'],
        where: "platform = 'email' AND status <> 'prepared' AND initiated_at >= ?",
        whereArgs: [since.subtract(const Duration(minutes: 1)).toUtc().toIso8601String()], orderBy: 'initiated_at');
    return [
      for (final r in rows)
        if (!DateTime.parse(r['initiated_at'] as String).isBefore(since))
          DateTime.parse(r['initiated_at'] as String).toLocal(),
    ];
  }

  /// Creates attempt N for a `pending` recipient and moves it to `prepared`.
  /// Refuses anything else, so a recipient that may already have been sent can't be re-sent.
  Future<int> beginAttempt(int recipientId, String platform) => _db.transaction((txn) async {
        final rows = await txn.query('campaign_recipients', where: 'id = ?', whereArgs: [recipientId]);
        if (rows.isEmpty) throw AttemptRefusedException('Recipient not found.');
        final st = recipientStatusFromDb(rows.first['status'] as String);
        if (st != RecipientStatus.pending) {
          throw AttemptRefusedException('Recipient is ${st.name}; refusing to start another attempt.');
        }
        final n = (rows.first['attempt_count'] as int) + 1;
        final now = _now();
        final id = await txn.insert('send_attempts', {
          'campaign_recipient_id': recipientId, 'attempt_number': n, 'platform': platform,
          'status': 'prepared', 'initiated_at': now,
        });
        await txn.update('campaign_recipients', {'status': 'prepared', 'attempt_count': n, 'updated_at': now},
            where: 'id = ?', whereArgs: [recipientId]);
        return id;
      });

  /// Applies a status change to an attempt (and to its recipient if it is the
  /// latest attempt). Returns the campaign id if applied, or null if the change
  /// was invalid/duplicate/late and therefore ignored (idempotent).
  Future<int?> applyResult(int attemptId, RecipientStatus next, {String? errorCode, String? errorMessage}) =>
      _db.transaction((txn) async {
        final a = await txn.query('send_attempts', where: 'id = ?', whereArgs: [attemptId]);
        if (a.isEmpty) return null;
        final cur = recipientStatusFromDb(a.first['status'] as String);
        if (!RecipientStateMachine.canTransition(cur, next)) return null;
        final now = _now();
        final settled = next != RecipientStatus.prepared && next != RecipientStatus.submitted &&
            next != RecipientStatus.awaitingUserAction;
        await txn.update('send_attempts', {
          'status': recipientStatusToDb(next),
          if (errorCode != null) 'error_code': errorCode,
          if (errorMessage != null) 'error_description': errorMessage,
          'result_at': settled ? now : null,
        }, where: 'id = ?', whereArgs: [attemptId]);

        final rid = a.first['campaign_recipient_id'] as int;
        final r = (await txn.query('campaign_recipients', where: 'id = ?', whereArgs: [rid])).first;
        if (r['attempt_count'] == a.first['attempt_number']) {
          final rcur = recipientStatusFromDb(r['status'] as String);
          if (RecipientStateMachine.canTransition(rcur, next)) {
            await txn.update('campaign_recipients', {
              'status': recipientStatusToDb(next),
              if (errorCode != null) 'last_error_code': errorCode,
              if (errorMessage != null) 'last_error_message': errorMessage,
              'updated_at': now,
            }, where: 'id = ?', whereArgs: [rid]);
          }
        }
        return r['campaign_id'] as int;
      });

  /// Run at app start. Anything in flight has an uncertain outcome -> `unknown`
  /// (never auto-retried). Campaigns that were sending are paused as
  /// `interrupted`: on Android the send service carries on with their
  /// untouched (`pending`) recipients by itself. Campaigns that were waiting
  /// for you are paused so you decide.
  /// Returns the number of recipients moved to `unknown`.
  Future<int> recoverInterrupted() => _db.transaction((txn) async {
        final now = _now();
        await txn.rawUpdate(
            "UPDATE send_attempts SET status='unknown', result_at=?, error_code=COALESCE(error_code,'interrupted') "
            "WHERE status IN $_inFlight", [now]);
        final n = await txn.rawUpdate(
            "UPDATE campaign_recipients SET status='unknown', last_error_code='interrupted', updated_at=? "
            "WHERE status IN $_inFlight", [now]);
        await txn.rawUpdate(
            "UPDATE campaigns SET status='paused', paused_reason='interrupted', resume_at=NULL, updated_at=? "
            "WHERE status = 'running'",
            [now]);
        await txn.rawUpdate(
            "UPDATE campaigns SET status='paused', updated_at=? WHERE status = 'awaiting_user_action'", [now]);
        return n;
      });

  /// Manually settle an `unknown` recipient (e.g. the user checked the sent folder).
  Future<int?> resolveUnknown(int recipientId, RecipientStatus resolved) async {
    final a = await _db.query('send_attempts', where: 'campaign_recipient_id = ?',
        whereArgs: [recipientId], orderBy: 'attempt_number DESC', limit: 1);
    if (a.isEmpty) return null;
    return applyResult(a.first['id'] as int, resolved, errorCode: 'manually_resolved');
  }

  /// User-initiated retry. `failed`/`cancelled` can be re-queued directly; `unknown`
  /// may already have been delivered, so it needs explicit acknowledgement.
  Future<void> requeue(int recipientId, {bool acknowledgeDuplicateRisk = false}) =>
      _db.transaction((txn) async {
        final rows = await txn.query('campaign_recipients', where: 'id = ?', whereArgs: [recipientId]);
        if (rows.isEmpty) throw AttemptRefusedException('Recipient not found.');
        final st = recipientStatusFromDb(rows.first['status'] as String);
        if (st == RecipientStatus.unknown) {
          if (!acknowledgeDuplicateRisk) {
            throw AttemptRefusedException('This message may already have been sent. Confirm to risk a duplicate.');
          }
        } else if (!RecipientStateMachine.canTransition(st, RecipientStatus.pending)) {
          throw AttemptRefusedException('A ${st.name} message cannot be re-queued.');
        }
        await txn.update('campaign_recipients', {'status': 'pending', 'updated_at': _now()},
            where: 'id = ?', whereArgs: [recipientId]);
        await txn.rawUpdate(
            "UPDATE campaigns SET status='paused', updated_at=? WHERE id=? "
            "AND status IN ('completed','partially_completed','failed','cancelled')",
            [_now(), rows.first['campaign_id']]);
      });

  Future<void> markRunning(int campaignId) => _db.rawUpdate(
      "UPDATE campaigns SET status='running', started_at=COALESCE(started_at, ?), paused_reason=NULL, resume_at=NULL, "
      "updated_at=? WHERE id=?",
      [_now(), _now(), campaignId]);

  /// Remembers that the attempt's text is row [smsId] in the phone's message store.
  Future<void> linkStoredMessage(int attemptId, int smsId) async {
    final a = await _db.query('send_attempts', columns: ['campaign_recipient_id'], where: 'id = ?', whereArgs: [attemptId]);
    if (a.isEmpty) return;
    await _db.insert('stored_messages', {
      'sms_id': smsId, 'campaign_recipient_id': a.first['campaign_recipient_id'], 'created_at': _now(),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// Attempt outcomes since [since] (all channels), for the weekly summary.
  Future<Map<RecipientStatus, int>> statusCountsSince(DateTime since) async {
    final rows = await _db.rawQuery(
        'SELECT status, COUNT(*) AS n FROM send_attempts WHERE initiated_at >= ? GROUP BY status',
        [since.toUtc().toIso8601String()]);
    return {for (final r in rows) recipientStatusFromDb(r['status'] as String): r['n'] as int};
  }

  /// When this phone handed messages to the carrier since [since] (Android
  /// attempts that got past `prepared`). Used for the hourly/daily limits.
  /// With [slot], only the texts from the SIM in that slot, and those the
  /// phone didn't name a SIM for. Texts from a Contacts++ number aren't the
  /// phone's: they don't count.
  Future<List<DateTime>> sendTimesSince(DateTime since, {int? slot}) async {
    // Text comparison narrows the rows; the exact cut is done on parsed times
    // (stored timestamps don't all have the same sub-second precision).
    final rows = await _db.query('send_attempts', columns: ['initiated_at', 'sim'],
        where: "platform = 'android' AND status <> 'prepared' AND initiated_at >= ? "
            "AND (sim IS NULL OR sim <> '$contactsNumberSim')",
        whereArgs: [since.subtract(const Duration(minutes: 1)).toUtc().toIso8601String()], orderBy: 'initiated_at');
    return [
      for (final r in rows)
        if (slot == null || (slotOf(r['sim'] as String?) ?? slot) == slot)
          if (!DateTime.parse(r['initiated_at'] as String).isBefore(since))
            DateTime.parse(r['initiated_at'] as String).toLocal(),
    ];
  }

  /// What a text from the member's Contacts++ number says instead of a SIM.
  static const contactsNumberSim = 'Contacts++ number';

  /// The SIM an attempt went from, as named then.
  Future<({String? label, bool fromNumber})> simOf(int attemptId) async {
    final rows = await _db.query('send_attempts', columns: ['sim', 'platform'], where: 'id = ?', whereArgs: [attemptId]);
    final sim = rows.firstOrNull?['sim'] as String?;
    return (label: sim, fromNumber: sim == contactsNumberSim || rows.firstOrNull?['platform'] != 'android');
  }

  /// The texts the SIM in [slot] refused since the last one it sent, newest
  /// first, within a day. Texts still on their way, and those that failed for
  /// another reason, don't count either way.
  Future<List<({int attemptId, String phone, String? reason})>> refusalsInARow(int? slot, {DateTime? now}) async {
    final since = (now ?? DateTime.now()).subtract(const Duration(hours: 24)).toUtc().toIso8601String();
    final rows = await _db.rawQuery('''
      SELECT a.id, a.sim, a.status, a.error_code, a.error_description, r.phone_number_snapshot AS phone
      FROM send_attempts a JOIN campaign_recipients r ON r.id = a.campaign_recipient_id
      WHERE a.platform = 'android' AND a.status IN ('sent', 'delivered', 'failed') AND a.initiated_at >= ?
        AND (a.sim IS NULL OR a.sim <> '$contactsNumberSim')
      ORDER BY a.id DESC LIMIT 200''', [since]);
    final out = <({int attemptId, String phone, String? reason})>[];
    for (final r in rows) {
      if (slotOf(r['sim'] as String?) != slot) continue;
      final code = r['error_code'] as String?;
      if (r['status'] != 'failed' || code == 'partly_sent' || (code ?? '').startsWith('not_delivered')) break;
      if (!simRefused(code)) continue;
      out.add((attemptId: r['id'] as int, phone: '${r['phone']}', reason: r['error_description'] as String?));
    }
    return out;
  }

  /// Texts a SIM refused wait for it to work again instead of staying failed.
  /// Left as they are: sign-in codes (no use later), texts tried 3 times
  /// already, and those Contacts++ was told of (it decides about them).
  /// A campaign that had finished without them waits until [until].
  Future<void> holdRefused(List<int> attemptIds, {required DateTime until}) => _db.transaction((txn) async {
        final campaigns = <int>{};
        for (final id in attemptIds) {
          final rows = await txn.rawQuery('''
            SELECT r.id, r.campaign_id FROM send_attempts a JOIN campaign_recipients r ON r.id = a.campaign_recipient_id
            JOIN campaigns c ON c.id = r.campaign_id
            WHERE a.id = ? AND a.attempt_number = r.attempt_count AND r.status = 'failed' AND r.attempt_count < 3
              AND c.status <> 'cancelled'
              AND NOT (c.signature_off = 1 AND c.name IN (${urgentCampaigns.map((n) => "'$n'").join(', ')}))
              AND NOT EXISTS (SELECT 1 FROM relay_links l WHERE l.campaign_recipient_id = r.id AND l.reported <> 'claimed')''',
              [id]);
          if (rows.isEmpty) continue;
          await txn.update('campaign_recipients', {'status': 'pending', 'updated_at': _now()},
              where: 'id = ?', whereArgs: [rows.first['id']]);
          campaigns.add(rows.first['campaign_id'] as int);
        }
        for (final id in campaigns) {
          await txn.rawUpdate(
              "UPDATE campaigns SET status = 'paused', paused_reason = 'sim_refusing', resume_at = ?, updated_at = ? "
              "WHERE id = ? AND status IN ('completed', 'partially_completed', 'failed')",
              [DateTime.fromMillisecondsSinceEpoch(until.millisecondsSinceEpoch, isUtc: true).toIso8601String(), _now(), id]);
        }
      });

  /// Campaigns waiting for a SIM may go on now.
  Future<void> releaseHeld(DateTime now) => _db.rawUpdate(
      "UPDATE campaigns SET resume_at = ?, updated_at = ? WHERE status = 'paused' AND paused_reason = 'sim_refusing'",
      [DateTime.fromMillisecondsSinceEpoch(now.millisecondsSinceEpoch, isUtc: true).toIso8601String(), _now()]);

  /// Contacts++'s own sign-in codes: they can't wait for a SIM or a limit.
  static const urgentCampaigns = {'API · Sign-in codes', 'API · Support sign-in codes'};

  /// Gives up on a campaign's waiting texts, saying why, so whoever asked for
  /// them can use another way at once.
  Future<void> failPending(int campaignId, String errorCode, String why) async {
    while (true) {
      final r = await nextPending(campaignId, channel: MessageChannel.sms);
      if (r == null) return;
      final id = await beginAttempt(r.id, 'not_sent');
      await applyResult(id, RecipientStatus.failed, errorCode: errorCode, errorMessage: why);
    }
  }

  Future<int> cancelPending(int campaignId) => _db.update('campaign_recipients',
      {'status': 'cancelled', 'updated_at': _now()},
      where: "campaign_id = ? AND status = 'pending'", whereArgs: [campaignId]);

  /// Recomputes campaign status from recipient statuses. Never overrides
  /// draft/ready/paused/cancelled. Returns the outcome if one is known.
  Future<CampaignStatus?> finalizeCampaign(int campaignId) async {
    final rows = await _db.query('campaigns', columns: ['status'], where: 'id = ?', whereArgs: [campaignId]);
    if (rows.isEmpty) return null;
    final cur = campaignStatusFromDb(rows.first['status'] as String);
    const finalizable = {CampaignStatus.running, CampaignStatus.awaitingUserAction,
        CampaignStatus.completed, CampaignStatus.partiallyCompleted, CampaignStatus.failed};
    if (!finalizable.contains(cur)) return null;
    final out = computeCampaignOutcome(await _counts(campaignId));
    if (out == null || out == cur) return out;
    final now = _now();
    // Only if nothing changed it meanwhile: one just cancelled or paused stays so.
    await _db.rawUpdate("UPDATE campaigns SET status=?, completed_at=?, updated_at=? WHERE id=? AND status=?", [
      out == CampaignStatus.partiallyCompleted ? 'partially_completed' : out.name, now, now, campaignId, //
      rows.first['status'],
    ]);
    return out;
  }

  Future<Map<RecipientStatus, int>> _counts(int id) async {
    final rows = await _db.rawQuery(
        'SELECT status, COUNT(*) AS n FROM campaign_recipients WHERE campaign_id = ? GROUP BY status', [id]);
    return {for (final r in rows) recipientStatusFromDb(r['status'] as String): r['n'] as int};
  }
}
