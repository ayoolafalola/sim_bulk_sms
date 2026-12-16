import 'package:flutter_test/flutter_test.dart';
import 'package:sim_bulk_sms/features/workspaces/workspace_labels.dart';

void main() {
  test('server times without a zone are UTC', () {
    expect(serverTime('2026-12-16 13:00:00'), DateTime.utc(2026, 12, 16, 13).toLocal());
    expect(serverTime('2026-12-16T13:00:00Z'), DateTime.utc(2026, 12, 16, 13).toLocal());
    expect(serverTime('2026-12-16T14:00:00+01:00'), DateTime.utc(2026, 12, 16, 13).toLocal());
    expect(serverTime(null), isNull);
    expect(serverTime(''), isNull);
  });

  test("each way of reaching someone has its words; never a number", () {
    expect(reachLabel('app_then_text'), 'App, text if missed');
    expect(reachLabel('app_only'), 'App only');
    expect(reachLabel('always_text'), 'Always texted');
    expect(reachLabel('email_too'), 'Email too');
    expect(reachLabel('sms'), 'By text');
    expect(reachLabel('email'), 'By email');
    expect(reachLabel(null), isNull);
  });

  test('a conversation shows the name, the number only when there is no name', () {
    expect(threadTitle({'name': 'Bola', 'phone': null}), 'Bola');
    expect(threadTitle({'name': null, 'phone': '+2348031111111'}), '+2348031111111');
    expect(threadTitle({}), 'Conversation');
    expect(threadTitle(null), 'Conversation');
  });

  test('campaign states', () {
    expect(planStatus({}, {'status': 'paused'}).$1, 'Paused');
    expect(
        planStatus({
          'schedule': {'kind': 'weekly'},
          'enabled': false
        }, null)
            .$1,
        'Off');
    expect(
        planStatus({
          'schedule': {'kind': 'weekly'},
          'enabled': true
        }, null)
            .$1,
        'Scheduled');
    expect(planStatus({'awaiting_approval': true}, {'status': 'sending'}).$1, 'Waiting for approval');
    expect(planStatus({}, {'status': 'sending'}).$1, 'Sending');
    expect(planStatus({}, {'status': 'done', 'failed': 2}).$1, 'Sent, 2 failed');
    expect(planStatus({}, null).$1, 'Draft');
  });
}
