import '../../domain/models/campaign.dart';
import '../../domain/models/schedule.dart';
import '../../domain/models/statuses.dart';
import '../../domain/services/send_limits.dart';
import '../common/ui.dart';

/// User-facing wording. `sent` means handed to the carrier (or to Messages on
/// iOS), never "delivered".
String recipientStatusLabel(RecipientStatus s) => switch (s) {
      RecipientStatus.pending => 'Waiting',
      RecipientStatus.prepared => 'Preparing',
      RecipientStatus.awaitingUserAction => 'Waiting for you',
      RecipientStatus.submitted => 'Sending',
      RecipientStatus.sent => 'Sent',
      RecipientStatus.delivered => 'Delivered',
      RecipientStatus.failed => 'Failed',
      RecipientStatus.cancelled => 'Cancelled',
      RecipientStatus.unknown => 'Unknown',
    };

String campaignStatusLabel(CampaignStatus s) => switch (s) {
      CampaignStatus.draft => 'Draft',
      CampaignStatus.ready => 'Ready to send',
      CampaignStatus.running => 'Sending',
      CampaignStatus.awaitingUserAction => 'Waiting for you',
      CampaignStatus.paused => 'Paused',
      CampaignStatus.completed => 'Completed',
      CampaignStatus.partiallyCompleted => 'Partly completed',
      CampaignStatus.failed => 'Failed',
      CampaignStatus.cancelled => 'Cancelled',
    };

String scheduleOutcomeLabel(ScheduleOutcome o) => switch (o) {
      ScheduleOutcome.started => 'Sent automatically',
      ScheduleOutcome.needsAttention => 'Prepared, needs you to send',
      ScheduleOutcome.missed => 'Skipped: more than 2 hours late',
      ScheduleOutcome.blocked => 'Not sent: missing values in the message',
      ScheduleOutcome.noRecipients => 'Not sent: no one to send to',
      ScheduleOutcome.notReady => 'Not sent: campaign was no longer ready',
      ScheduleOutcome.needsPro => 'Not sent: the free app runs 1 schedule (Pro runs them all)',
    };

String limitLabel(LimitKind k, {bool email = false}) =>
    '${k == LimitKind.hourly ? 'Hourly' : 'Daily'} ${email ? 'email ' : ''}limit';

/// "14:32" today, otherwise "Thu 09:10".
String formatWhen(DateTime t, {DateTime? now}) {
  final n = now ?? DateTime.now();
  final hm = '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
  final sameDay = t.year == n.year && t.month == n.month && t.day == n.day;
  return sameDay ? hm : '${const ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'][t.weekday - 1]} $hm';
}

/// "Today", "Yesterday", "3 Dec", "3 Dec 2025".
String campaignDay(DateTime t, {DateTime? now}) {
  final n = now ?? DateTime.now();
  final days = DateTime.utc(n.year, n.month, n.day).difference(DateTime.utc(t.year, t.month, t.day)).inDays;
  if (days == 0) return 'Today';
  if (days == 1) return 'Yesterday';
  const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  return '${t.day} ${months[t.month - 1]}${t.year == n.year ? '' : ' ${t.year}'}';
}

/// "12 people · 10 sent · 8 delivered · 2 failed".
String countsText(int total, Map<RecipientStatus, int> counts, {String one = 'person', String many = 'people'}) {
  final delivered = counts[RecipientStatus.delivered] ?? 0;
  final ok = (counts[RecipientStatus.sent] ?? 0) + delivered;
  final failed = counts[RecipientStatus.failed] ?? 0;
  return [
    '$total ${total == 1 ? one : many}',
    if (ok > 0) '$ok sent',
    if (delivered > 0) '$delivered delivered',
    if (failed > 0) '$failed failed',
  ].join(' · ');
}

/// Why a paused campaign is paused, for the campaign screen. Null if paused by you.
String? pausedReasonText(Campaign c, {DateTime? now}) {
  if (c.status == CampaignStatus.paused && c.pausedReason == 'interrupted') {
    return c.platform == 'android'
        ? 'Sending stopped when the app was closed. It carries on by itself shortly.'
        : 'Sending stopped when the app was closed. Tap Resume to carry on.';
  }
  if (c.status == CampaignStatus.paused && c.pausedReason == 'organization') {
    return 'Paused with your link to this organisation. Resume the link in Settings › Organisations to carry on.';
  }
  if (c.status != CampaignStatus.paused || c.resumeAt == null) return null;
  final r = c.pausedReason ?? '';
  final which = limitLabel(r.endsWith('hourly_limit') ? LimitKind.hourly : LimitKind.daily, email: r.startsWith('email_'));
  return '$which reached. Resumes automatically at ${formatWhen(c.resumeAt!, now: now)}.';
}

/// Tag colour for a campaign status (the label text always says it too).
Tone campaignTone(CampaignStatus s) => switch (s) {
      CampaignStatus.completed => Tone.success,
      CampaignStatus.running || CampaignStatus.awaitingUserAction || CampaignStatus.paused => Tone.warn,
      CampaignStatus.failed || CampaignStatus.partiallyCompleted => Tone.danger,
      CampaignStatus.ready => Tone.info,
      _ => Tone.neutral,
    };
