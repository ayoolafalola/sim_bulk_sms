import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:sim_bulk_sms/app/capability_providers.dart';
import 'package:sim_bulk_sms/app/providers.dart';
import 'package:sim_bulk_sms/app/sending_providers.dart';
import 'package:sim_bulk_sms/app/theme.dart';
import 'package:sim_bulk_sms/domain/models/campaign.dart';
import 'package:sim_bulk_sms/domain/models/statuses.dart';
import 'package:sim_bulk_sms/features/campaigns/campaign_runs_screen.dart';
import 'package:sim_bulk_sms/features/dashboard/dashboard_screen.dart';
import 'package:sim_bulk_sms/features/replies/campaign_replies.dart';
import 'package:sim_bulk_sms/features/replies/campaign_replies_screen.dart';
import 'package:sim_bulk_sms/features/replies/reply_providers.dart';
import 'package:sim_bulk_sms/platform/messages/messages_service.dart';

import '../support/fakes.dart';
import 'dashboard_test.dart' show androidOk;

Campaign _campaign(int id, int n) => Campaign(
    id: id, name: 'API · Outreach', messageTemplate: 'Hi', status: CampaignStatus.completed, platform: 'android',
    recipientCount: n, createdAt: DateTime.now().subtract(Duration(days: 9 - id)));

CampaignReply _person(int thread, String name, String body, {bool stopped = false, int unread = 0}) => CampaignReply(
    threadId: thread, name: name, phone: '+234803111111$thread', sent: 'We help churches', sentAt: DateTime.now(),
    unread: unread, stopped: stopped,
    replies: [
      StoredMessage(id: thread, address: '', body: body, date: DateTime.now(), status: StoredStatus.received)
    ]);

Future<void> _pump(WidgetTester t, {bool isDefault = true, List<RepliedCampaign>? replies}) async {
  final phone = FakeMessagesService(isDefaultApp: isDefault);
  final all = [_campaign(9, 3), _campaign(8, 4)];
  await t.pumpWidget(ProviderScope(
    overrides: [
      messagesServiceProvider.overrideWithValue(phone),
      isDefaultSmsProvider.overrideWith((ref) async => isDefault),
      capabilitiesProvider.overrideWith((ref) async => androidOk),
      setupStatusProvider.overrideWith((ref) async => null),
      dashboardStatsProvider.overrideWith((ref) async => DashboardStats(
          contacts: 1, groups: 0, drafts: 0, totalCampaigns: 1,
          recent: [_campaign(9, 7)],
          progress: const {9: {RecipientStatus.sent: 6, RecipientStatus.failed: 1}},
          together: const {9: [9, 8]})),
      campaignGroupProvider.overrideWith((ref, id) async => all),
      campaignCountsProvider.overrideWith((ref, id) async => const {RecipientStatus.sent: 3}),
      campaignRepliesProvider.overrideWith((ref) async => replies ??
          [
            RepliedCampaign(key: 'api:API · Outreach', campaignId: 8, name: 'API · Outreach', people: [
              _person(1, 'Grace Assembly', 'Tell me more', unread: 1),
              _person(2, 'Hope Chapel', 'STOP', stopped: true),
            ])
          ]),
    ],
    child: MaterialApp.router(
      theme: buildTheme(Brightness.light),
      routerConfig: GoRouter(routes: [
        GoRoute(path: '/', builder: (c, s) => const DashboardScreen()),
        GoRoute(path: '/campaign-runs/:id', builder: (c, s) => const CampaignRunsScreen(campaignId: 9)),
        GoRoute(path: '/campaign-replies/:id', builder: (c, s) => const CampaignRepliesScreen(campaignId: 8)),
        GoRoute(path: '/campaigns/:id', builder: (c, s) => Text('campaign ${s.pathParameters['id']}')),
        GoRoute(path: '/messages/thread/:id', builder: (c, s) => Text('thread ${s.pathParameters['id']}')),
      ]),
    ),
  ));
  await t.pumpAndSettle();
}

void main() {
  testWidgets('one row for an API kind opens its days, and a day its campaign', (t) async {
    await _pump(t);
    expect(find.text('7 texts · 6 sent · 1 failed · 2 replied · last sent today'), findsOneWidget);
    await t.tap(find.text('API · Outreach'));
    await t.pumpAndSettle();
    expect(find.text('Today'), findsOneWidget);
    expect(find.text('4 texts · 3 sent'), findsOneWidget);
    await t.tap(find.text('Yesterday'));
    await t.pumpAndSettle();
    expect(find.text('campaign 8'), findsOneWidget);
  });

  testWidgets('Replies lists answered campaigns, then the people, then the conversation', (t) async {
    await _pump(t);
    await t.tap(find.text('Replies · 1'));
    await t.pumpAndSettle();
    expect(find.text('2 people replied'), findsOneWidget);
    expect(find.text('1 new'), findsOneWidget);
    await t.tap(find.text('API · Outreach'));
    await t.pumpAndSettle();
    expect(find.text('You: We help churches'), findsNWidgets(2));
    expect(find.text('STOP'), findsNWidgets(2)); // the tag and what they wrote
    await t.enterText(find.byType(TextField), 'grace');
    await t.pumpAndSettle();
    expect(find.text('Hope Chapel'), findsNothing);
    await t.tap(find.text('Tell me more'));
    await t.pumpAndSettle();
    expect(find.text('thread 1'), findsOneWidget);
  });

  testWidgets('no replies yet, and Messages++ not the messaging app, are explained', (t) async {
    await _pump(t, replies: const []);
    await t.tap(find.text('Replies'));
    await t.pumpAndSettle();
    expect(find.text('No replies yet'), findsOneWidget);

    await t.pumpWidget(const SizedBox());
    await _pump(t, isDefault: false, replies: const []);
    await t.tap(find.text('Replies'));
    await t.pumpAndSettle();
    expect(find.text('Make default'), findsOneWidget);
  });
}
