import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import '../features/account/account_screen.dart';
import '../features/backup/backup_screen.dart';
import '../features/campaigns/campaign_detail_screen.dart';
import '../features/chats/chat_screen.dart';
import '../features/chats/new_chat_screen.dart';
import '../features/share/share_target_screen.dart';
import '../features/campaigns/campaign_editor_screen.dart';
import '../features/campaigns/campaign_runs_screen.dart';
import '../features/replies/campaign_replies_screen.dart';
import '../features/birthdays/birthday_wishes_screen.dart';
import '../features/contacts/contact_screen.dart';
import '../features/organizations/organizations_screen.dart';
import '../features/pro/pro_screen.dart';
import '../features/workspaces/workspace_campaign_screen.dart';
import '../features/workspaces/workspace_thread_screen.dart';
import '../features/workspaces/workspaces_screen.dart';
import '../features/settings/email_settings_screen.dart';
import '../features/contacts/contacts_screen.dart';
import '../features/contacts/csv_import_screen.dart';
import '../features/contacts/import_phone_contacts_screen.dart';
import '../features/dashboard/dashboard_screen.dart';
import '../features/groups/group_detail_screen.dart';
import '../features/messages/conversation_screen.dart';
import '../features/messages/messages_screen.dart';
import '../features/messages/new_message_screen.dart';
import '../features/scheduling/schedule_editor_screen.dart';
import '../features/settings/background_setup_screen.dart';
import '../features/settings/send_settings_screen.dart';
import '../features/settings/settings_screen.dart';
import '../features/setup/onboarding_screen.dart';
import 'app_shell.dart';

Widget _withId(GoRouterState s, Widget Function(int id) build) {
  final id = int.tryParse(s.pathParameters['id'] ?? '');
  return id == null ? const Scaffold(body: Center(child: Text('Not found.'))) : build(id);
}

final rootNavigatorKey = GlobalKey<NavigatorState>();

/// Tabs (Messages · Campaigns · Contacts · Settings) live in a shell with a bottom
/// navigation bar and keep their own history. Detail and form screens open
/// full screen above it (no bottom bar), with a back button to the tab.
final appRouter = GoRouter(navigatorKey: rootNavigatorKey, initialLocation: '/messages', routes: [
  GoRoute(path: '/welcome', builder: (c, s) => const OnboardingScreen()),
  StatefulShellRoute.indexedStack(
    builder: (c, s, shell) => AppShell(shell: shell),
    branches: [
      StatefulShellBranch(routes: [
        GoRoute(path: '/messages', builder: (c, s) => const MessagesScreen(), routes: [
          GoRoute(
              path: 'new',
              parentNavigatorKey: rootNavigatorKey,
              builder: (c, s) => NewMessageScreen(initialBody: s.uri.queryParameters['body'])),
          // New Contacts++ chat (iPhone, and Android while another app handles texts).
          GoRoute(path: 'new-chat', parentNavigatorKey: rootNavigatorKey, builder: (c, s) => const NewChatScreen()),
          // Text shared from another app (share sheet): to a person, a group, or a chat.
          GoRoute(
              path: 'share',
              parentNavigatorKey: rootNavigatorKey,
              builder: (c, s) => ShareTargetScreen(text: s.uri.queryParameters['text'] ?? '')),
          // "Chat with Messages++" from the phone's Contacts app: the chat, or a text if they aren't on Contacts++.
          GoRoute(
              path: 'chat-to',
              parentNavigatorKey: rootNavigatorKey,
              builder: (c, s) =>
                  ChatToScreen(phone: s.uri.queryParameters['to'] ?? '', name: s.uri.queryParameters['name'])),
          // A Contacts++ chat (from the Chats list, a notification or Contacts++).
          GoRoute(
              path: 'chat/:cid',
              parentNavigatorKey: rootNavigatorKey,
              builder: (c, s) => ChatScreen(
                  conversationId: s.pathParameters['cid']!,
                  title: s.uri.queryParameters['title'],
                  draft: s.uri.queryParameters['draft'])),
          // An organisation asked to send from this phone (push `organization_link`).
          GoRoute(
              path: 'organizations', parentNavigatorKey: rootNavigatorKey, builder: (c, s) => const OrganizationsScreen()),
          // Shared workspaces of organisations this member manages (apart from their own Messages++).
          GoRoute(
              path: 'workspaces',
              parentNavigatorKey: rootNavigatorKey,
              builder: (c, s) => const WorkspacesScreen(),
              routes: [
                GoRoute(
                    path: ':org',
                    parentNavigatorKey: rootNavigatorKey,
                    builder: (c, s) => WorkspacesScreen(organizationId: s.pathParameters['org']),
                    routes: [
                      GoRoute(
                          path: 'campaign/:key',
                          parentNavigatorKey: rootNavigatorKey,
                          builder: (c, s) => WorkspaceCampaignScreen(
                              organizationId: s.pathParameters['org']!,
                              planKey: s.pathParameters['key'] == 'new' ? null : s.pathParameters['key'])),
                      GoRoute(
                          path: 'inbox/:thread',
                          parentNavigatorKey: rootNavigatorKey,
                          builder: (c, s) => WorkspaceThreadScreen(
                              organizationId: s.pathParameters['org']!, threadId: s.pathParameters['thread']!)),
                    ]),
              ]),
          GoRoute(
              path: 'thread/:id',
              parentNavigatorKey: rootNavigatorKey,
              builder: (c, s) =>
                  _withId(s, (id) => ConversationScreen(threadId: id, chatId: s.uri.queryParameters['chat']))),
          // A text to your Contacts++ number (a notification): that person's conversation.
          GoRoute(
              path: 'number/:nid/:other',
              parentNavigatorKey: rootNavigatorKey,
              builder: (c, s) => ConversationScreen(address: s.pathParameters['other'])),
          // A number to text (from another app or a notification), with an optional draft.
          GoRoute(
              path: 'compose',
              parentNavigatorKey: rootNavigatorKey,
              builder: (c, s) => ConversationScreen(
                  address: s.uri.queryParameters['to'],
                  draft: s.uri.queryParameters['body'],
                  chatId: s.uri.queryParameters['chat'])),
        ]),
      ]),
      StatefulShellBranch(routes: [
        GoRoute(path: '/', builder: (c, s) => const DashboardScreen(), routes: [
          GoRoute(
              path: 'birthdays', parentNavigatorKey: rootNavigatorKey, builder: (c, s) => const BirthdayWishesScreen()),
          GoRoute(
              path: 'campaigns/new',
              parentNavigatorKey: rootNavigatorKey,
              builder: (c, s) =>
                  CampaignEditorScreen(initialTemplate: s.uri.queryParameters['text'], initialContactIds: {
                    for (final v in (s.uri.queryParameters['contacts'] ?? '').split(','))
                      if (int.tryParse(v) != null) int.parse(v)
                  })),
          // Every day's texts of one API kind, and who replied to a campaign.
          GoRoute(
              path: 'campaign-runs/:id',
              parentNavigatorKey: rootNavigatorKey,
              builder: (c, s) => _withId(s, (id) => CampaignRunsScreen(campaignId: id))),
          GoRoute(
              path: 'campaign-replies/:id',
              parentNavigatorKey: rootNavigatorKey,
              builder: (c, s) => _withId(s, (id) => CampaignRepliesScreen(campaignId: id))),
          GoRoute(
              path: 'campaigns/:id',
              parentNavigatorKey: rootNavigatorKey,
              builder: (c, s) => _withId(s, (id) => CampaignDetailScreen(campaignId: id)),
              routes: [
                GoRoute(
                    path: 'edit',
                    parentNavigatorKey: rootNavigatorKey,
                    builder: (c, s) => _withId(s, (id) => CampaignEditorScreen(campaignId: id))),
                GoRoute(
                    path: 'schedule',
                    parentNavigatorKey: rootNavigatorKey,
                    builder: (c, s) => _withId(s, (id) => ScheduleEditorScreen(campaignId: id))),
              ]),
        ]),
      ]),
      StatefulShellBranch(routes: [
        GoRoute(path: '/contacts', builder: (c, s) => const ContactsScreen(), routes: [
          GoRoute(
              path: 'import-csv',
              parentNavigatorKey: rootNavigatorKey,
              builder: (c, s) => s.extra is CsvImportArgs
                  ? CsvImportScreen(args: s.extra! as CsvImportArgs)
                  : const Scaffold(body: Center(child: Text('Pick a CSV file from Contacts to import.')))),
          GoRoute(
              path: 'import',
              parentNavigatorKey: rootNavigatorKey,
              builder: (c, s) =>
                  ImportPhoneContactsScreen(groupId: int.tryParse(s.uri.queryParameters['group'] ?? ''))),
          GoRoute(
              path: 'person/:id',
              parentNavigatorKey: rootNavigatorKey,
              builder: (c, s) => _withId(s, (id) => ContactScreen(contactId: id))),
        ]),
        // The Contacts tab with its Groups view selected.
        GoRoute(path: '/groups', builder: (c, s) => const ContactsScreen(showGroups: true), routes: [
          GoRoute(
              path: ':id',
              parentNavigatorKey: rootNavigatorKey,
              builder: (c, s) => _withId(s, (id) => GroupDetailScreen(groupId: id))),
        ]),
      ]),
      StatefulShellBranch(routes: [
        GoRoute(path: '/settings', builder: (c, s) => const SettingsScreen(), routes: [
          GoRoute(path: 'send', parentNavigatorKey: rootNavigatorKey, builder: (c, s) => const SendSettingsScreen()),
          GoRoute(path: 'email', parentNavigatorKey: rootNavigatorKey, builder: (c, s) => const EmailSettingsScreen()),
          GoRoute(path: 'pro', parentNavigatorKey: rootNavigatorKey, builder: (c, s) => const ProScreen()),
          GoRoute(path: 'setup', parentNavigatorKey: rootNavigatorKey, builder: (c, s) => const AppSetupScreen()),
          GoRoute(path: 'account', parentNavigatorKey: rootNavigatorKey, builder: (c, s) => const AccountScreen()),
          GoRoute(path: 'backup', parentNavigatorKey: rootNavigatorKey, builder: (c, s) => const BackupScreen()),
          GoRoute(
              path: 'organizations', parentNavigatorKey: rootNavigatorKey, builder: (c, s) => const OrganizationsScreen()),
          // Older links.
          GoRoute(path: 'background', parentNavigatorKey: rootNavigatorKey, builder: (c, s) => const AppSetupScreen()),
        ]),
      ]),
    ],
  ),
]);

/// Opens a `messagesplus://` link (from Contacts++, Events++, the web app or
/// a notification) at the exact screen. `messagesplus://messages/thread/12`
/// → `/messages/thread/12`; unknown links open the Messages tab.
void openAppLink(Uri uri) {
  final path = '/${uri.host}${uri.path}'.replaceAll(RegExp(r'/+$'), '');
  const known = ['/messages', '/campaigns', '/contacts', '/groups', '/settings', '/birthdays'];
  // Campaign screens live under the dashboard branch ('/campaigns/:id').
  final target = known.any((k) => path == k || path.startsWith('$k/')) ? path : '/messages';
  appRouter.go(Uri(path: target, queryParameters: uri.queryParameters.isEmpty ? null : uri.queryParameters).toString());
}
