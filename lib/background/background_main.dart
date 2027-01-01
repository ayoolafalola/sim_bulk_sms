import 'dart:async';
import 'package:flutter/widgets.dart';
import 'package:sqflite/sqflite.dart';
import '../app/error_reporting.dart';
import '../data/database/own_database.dart';
import '../data/repositories/attempt_repository.dart';
import '../data/repositories/campaign_repository.dart';
import '../data/repositories/contact_repository.dart';
import '../data/repositories/group_repository.dart';
import '../data/repositories/schedule_repository.dart';
import '../data/repositories/settings_repository.dart';
import '../features/birthdays/birthday_runner.dart';
import '../features/campaigns/campaign_composer.dart';
import '../features/campaigns/campaign_labels.dart';
import '../features/organizations/inbound_forwarder.dart';
import '../features/organizations/organization_links.dart';
import '../features/scheduling/schedule_runner.dart';
import '../features/relay/relay_runner.dart';
import '../features/replies/campaign_replies.dart';
import '../features/sms_sending/send_orchestrator.dart';
import '../features/sms_sending/sim_health.dart';
import '../platform/contacts_plus/contacts_chat_service.dart';
import '../platform/contacts_plus/contacts_number_service.dart';
import '../platform/contacts_plus/contacts_plus_auth.dart';
import '../platform/contacts_plus/installation.dart';
import '../platform/email/email_senders.dart';
import '../platform/email/google_gmail_auth.dart';
import '../platform/messages/messages_service.dart';
import '../platform/sms/android_sms_service.dart';
import 'background_host.dart';
import 'background_job.dart';
import 'background_runner.dart';

/// Entry point of the headless engine started by the Android `SendService`.
/// No UI: it works through the service's queue and then asks it to stop.
@pragma('vm:entry-point')
Future<void> backgroundMain() async {
  WidgetsFlutterBinding.ensureInitialized();
  reportUncaughtBackgroundFaults();
  final host = NativeBackgroundHost();
  await runBackground(
    host: host,
    open: openOwnDatabase,
    work: (db) => _work(host, db),
    onFault: reportBackgroundFault,
  );
}

Future<void> _work(BackgroundHost host, Database db) async {
  SendOrchestrator? sender;
  try {
    final attempts = AttemptRepository(db);
    // The service is the only Android sender and has just started, so anything
    // still in flight belongs to a process that died: mark it unknown. The
    // campaigns it cut off are carried on by the job below.
    await attempts.recoverInterrupted();
    final campaigns = CampaignRepository(db);
    final schedules = ScheduleRepository(db);
    final sms = AndroidSmsService();
    final settings = SettingsRepository(db);
    final gmail = GoogleGmailAuth();
    final installation = Installation(db);
    RelayRunner relay() {
      final auth = ContactsPlusAuth();
      return RelayRunner(
          db: db,
          transport: ContactsRelayTransport(auth, installationId: installation.id),
          campaigns: campaigns,
          signInId: auth.signInId);
    }

    Future<void> reportSims() async {
      try {
        await relay().reportSims(await sms.getAvailableSubscriptions(),
            cfg: await settings.load(), health: SimHealth.read(await settings.simHealth()));
      } catch (_) {/* offline or signed out: told on the next change or wake-up */}
    }
    final orchestrator = sender = SendOrchestrator(
      sms: sms, attempts: attempts, campaigns: campaigns, settings: settings,
      emailSender: () async => emailSenderFor(await settings.loadEmail(), gmail: gmail),
      // Scheduled runs chat with Contacts++ members too (when signed in).
      chats: ContactsChatSender(ContactsChatService(ContactsPlusAuth())),
      chatFirstEnabled: settings.chatFirst,
      // Campaigns sent from the Contacts++ number (Send settings or the campaign).
      numbers: ContactsNumberSender(ContactsNumberService(ContactsPlusAuth())),
      onSimChange: (change, state) async {
        if (simChangeText(change, state) case final n?) await host.notifyResult(n.title, n.text);
        // Contacts++ tells the owner by email. Never holds up sending.
        unawaited(reportSims());
      },
    )..start();
    final composer = CampaignComposer(
        contacts: ContactRepository(db),
        groups: GroupRepository(db),
        campaigns: campaigns,
        proStatus: settings.loadPro,
        sharedValues: () => contactsPlusSharedValues(ContactsPlusAuth()));
    final replies = InboundForwarder(
      db: db,
      links: OrganizationLinks(db: db, transport: ContactsOrgLinksTransport(ContactsPlusAuth())),
      messages: NativeMessagesService(),
      region: () async => (await settings.load()).defaultRegion,
      sims: () async {
        try {
          return await sms.getAvailableSubscriptions();
        } catch (_) {
          return const [];
        }
      },
    );
    final stops = ReplyStops(
        db: db,
        campaigns: campaigns,
        messages: NativeMessagesService(),
        region: () async => (await settings.load()).defaultRegion);
    await BackgroundJob(
      host: host,
      sms: sms,
      orchestrator: orchestrator,
      campaigns: campaigns,
      schedules: schedules,
      runner:
          ScheduleRunner(schedules: schedules, campaigns: campaigns, composer: composer, proStatus: settings.loadPro),
      birthdays: BirthdayRunner(
          db: db,
          settings: settings,
          contacts: ContactRepository(db),
          groups: GroupRepository(db),
          campaigns: campaigns),
      shareReplies: () async {
        // Before more goes out: a STOP counts at once, signed in or not.
        try {
          await stops.apply();
        } catch (_) {/* the phone's messages can't be read now: next time */}
        await replies.share();
      },
      reportRelay: () => relay().reportResults(),
      claimRelay: () async {
        await reportSims(); // before claiming: it may name only the SIMs that are on
        final r = relay();
        return {...await r.claim(), ...await r.unstarted()}.toList();
      },
      claimPriority: () => relay().claim(priorityOnly: true),
      signInEnded: () => ContactsPlusAuth().takeSignInEndedNotice(),
      onFault: reportBackgroundFault,
    ).run();
  } finally {
    await sender?.flushEvents();
    await sender?.dispose();
  }
}
