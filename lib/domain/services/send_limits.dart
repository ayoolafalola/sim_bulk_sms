import '../models/send_settings.dart';

/// Why sending waits: a send limit, a SIM that keeps refusing texts, or no SIM
/// in the phone that may send.
enum LimitKind { hourly, daily, simRefusing, noSim }

/// Sending must wait: why, and when the next message may go.
class LimitHit {
  const LimitHit(this.kind, this.resumeAt, {this.email = false});
  final LimitKind kind;
  final DateTime resumeAt;
  /// An email limit (otherwise the SMS limits).
  final bool email;
}

const _hour = Duration(hours: 1), _day = Duration(hours: 24);

/// Whether one more message may be sent at [now], given the send times of the
/// last 24 hours ([sent], any order). Rolling windows: a limit of L means at
/// most L messages in any 60 minutes / 24 hours. Returns null when allowed.
LimitHit? checkLimits({required List<DateTime> sent, required DateTime now, required SendSettings settings}) {
  final sorted = [...sent]..sort();
  LimitHit? hit;
  for (final (kind, limit, window) in [
    (LimitKind.daily, settings.dailyLimit, _day),
    (LimitKind.hourly, settings.hourlyLimit, _hour),
  ]) {
    if (limit <= 0) continue;
    final inWindow = sorted.where((t) => now.difference(t) < window).toList();
    if (inWindow.length < limit) continue;
    // The send that must leave the window before there's room for one more.
    final resumeAt = inWindow[inWindow.length - limit].add(window);
    if (hit == null || resumeAt.isAfter(hit.resumeAt)) hit = LimitHit(kind, resumeAt);
  }
  return hit;
}

/// When sending [messages] more would finish if started at [now], honoring the
/// delay and both limits. Simulates the sender; [sent] as in [checkLimits].
DateTime estimateFinish({
  required int messages, required SendSettings settings, required List<DateTime> sent, required DateTime now,
}) {
  final times = [...sent]..sort();
  var t = now;
  for (var i = 0; i < messages; i++) {
    // Keep only what can still matter (last 24 h relative to t).
    while (times.isNotEmpty && t.difference(times.first) >= _day) {
      times.removeAt(0);
    }
    final hit = checkLimits(sent: times, now: t, settings: settings);
    if (hit != null) {
      t = hit.resumeAt;
      i--; // retry this message at the resume time
      continue;
    }
    times.add(t);
    if (i < messages - 1) t = t.add(settings.delay);
  }
  return t;
}

/// How much of a SIM's (or the whole phone's) limits is used at [now].
class SendUsage {
  const SendUsage({required this.hour, required this.day, required this.hourlyLimit, required this.dailyLimit, this.hit});

  factory SendUsage.of({required List<DateTime> sent, required SendSettings settings, required DateTime now}) => SendUsage(
        hour: sent.where((t) => now.difference(t) < _hour).length,
        day: sent.where((t) => now.difference(t) < _day).length,
        hourlyLimit: settings.hourlyLimit,
        dailyLimit: settings.dailyLimit,
        hit: checkLimits(sent: sent, now: now, settings: settings),
      );

  final int hour, day, hourlyLimit, dailyLimit;

  /// The limit reached, and when sending starts again.
  final LimitHit? hit;

  double get _hourShare => hourlyLimit > 0 ? hour / hourlyLimit : 0;
  double get _dayShare => dailyLimit > 0 ? day / dailyLimit : 0;

  /// The fuller of the two limits, 0–1; null when neither is set.
  double? get share => hourlyLimit <= 0 && dailyLimit <= 0
      ? null
      : (_hourShare > _dayShare ? _hourShare : _dayShare).clamp(0, 1).toDouble();

  /// "Last hour 42 of 100 · last 24 hours 180 of 300"
  String get text => 'Last hour $hour${hourlyLimit > 0 ? ' of $hourlyLimit' : ''} · '
      'last 24 hours $day${dailyLimit > 0 ? ' of $dailyLimit' : ''}';

  /// The limit closest to being reached: "180 of 300 in 24 hours".
  String get shortText => hourlyLimit > 0 && _hourShare > _dayShare
      ? '$hour of $hourlyLimit in an hour'
      : '$day${dailyLimit > 0 ? ' of $dailyLimit' : ''} in 24 hours';
}

String formatDuration(Duration d) {
  if (d.inMinutes < 1) return 'less than a minute';
  if (d.inHours < 1) return '${d.inMinutes} min';
  final h = d.inHours, m = d.inMinutes % 60;
  return m == 0 ? '$h h' : '$h h $m min';
}
