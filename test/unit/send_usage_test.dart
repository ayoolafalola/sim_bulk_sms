import 'package:flutter_test/flutter_test.dart';
import 'package:sim_bulk_sms/domain/models/send_settings.dart';
import 'package:sim_bulk_sms/domain/services/send_limits.dart';
import 'package:sim_bulk_sms/features/campaigns/campaign_labels.dart';

void main() {
  final now = DateTime(2026, 12, 27, 12);
  List<DateTime> ago(int n, Duration d) => List.filled(n, now.subtract(d));

  test('usage shows what is used of each limit, and the fuller one', () {
    const s = SendSettings(hourlyLimit: 100, dailyLimit: 300);
    final u = SendUsage.of(
        sent: [...ago(42, const Duration(minutes: 5)), ...ago(198, const Duration(hours: 3)), ...ago(9, const Duration(hours: 25))],
        settings: s, now: now);
    expect(u.text, 'Last hour 42 of 100 · last 24 hours 240 of 300');
    expect(u.shortText, '240 of 300 in 24 hours');
    expect(u.share, 0.8);
    expect(u.hit, isNull);
  });

  test('a limit reached says when sending starts again; no limits means no bar', () {
    final u = SendUsage.of(
        sent: ago(10, const Duration(minutes: 20)), settings: const SendSettings(hourlyLimit: 10, dailyLimit: 0), now: now);
    expect((u.hit!.kind, u.hit!.resumeAt), (LimitKind.hourly, now.add(const Duration(minutes: 40))));
    expect(u.shortText, '10 of 10 in an hour');
    final none = SendUsage.of(sent: const [], settings: const SendSettings(hourlyLimit: 0, dailyLimit: 0), now: now);
    expect((none.share, none.text), (null, 'Last hour 0 · last 24 hours 0'));
  });

  test('why a text was not sent again', () {
    expect(notSentAgainText(['already']), contains('wasn\'t sent twice'));
    expect(notSentAgainText(['already', 'code'], going: 3), endsWith('The other 3 are ready to go again.'));
  });
}
