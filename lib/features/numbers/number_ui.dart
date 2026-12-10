import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app/sending_providers.dart';
import '../../app/theme.dart';
import '../../platform/contacts_plus/contacts_plus_api.dart';
import '../../platform/contacts_plus/contacts_number_service.dart';
import '../account/account_controller.dart';

/// A country's name for the countries Messages++ members text most, else its code.
String countryLabel(String iso) => switch (iso.toUpperCase()) {
      'NG' => 'Nigeria',
      'GH' => 'Ghana',
      'KE' => 'Kenya',
      'ZA' => 'South Africa',
      'US' => 'the United States',
      'CA' => 'Canada',
      'GB' => 'the United Kingdom',
      'IE' => 'Ireland',
      'DE' => 'Germany',
      'FR' => 'France',
      'AE' => 'the United Arab Emirates',
      'IN' => 'India',
      _ => iso.toUpperCase(),
    };

/// Opens Contacts++ to get a number or add call credit, and re-reads the
/// numbers and credit when Messages++ comes back.
///
/// On iPhone and Android this opens the Contacts++ app, which sells them
/// through the App Store or Google Play; without it, Contacts++'s store page.
/// The app never links to a web checkout (App Store 3.1.1, Play Payments
/// policy). The website is used only on the web.
Future<void> openContactsNumbers(WidgetRef ref, Uri link) async {
  final version = ref.read(numberTextingVersionProvider.notifier);
  late final AppLifecycleListener back;
  back = AppLifecycleListener(onResume: () {
    version.state++;
    back.dispose();
  });
  final opened = kIsWeb || !(Platform.isIOS || Platform.isAndroid)
      ? await launchUrl(link, mode: LaunchMode.externalApplication)
      : await _openInContactsApp(link);
  if (!opened) back.dispose();
}

Future<bool> _openInContactsApp(Uri link) async {
  final app = link == ContactsNumberService.addCreditUrl
      ? ContactsNumberService.addCreditAppUrl
      : ContactsNumberService.getNumberAppUrl;
  try {
    if (await launchUrl(app, mode: LaunchMode.externalNonBrowserApplication)) return true;
  } catch (_) {
    // Not installed.
  }
  final store = Platform.isIOS ? ContactsNumberService.contactsAppStoreUrl : ContactsNumberService.contactsPlayStoreUrl;
  return launchUrl(store, mode: LaunchMode.externalApplication);
}

/// The warning for texts that leave the number's country: dearer, and
/// carriers may not deliver them. Null when none do.
String? abroadWarning(List<CountryCost> foreign, {String from = 'your Contacts++ number'}) {
  if (foreign.isEmpty) return null;
  final names = foreign.map((c) => countryLabel(c.countryIso)).toSet().toList();
  final where = names.length == 1 ? names.single : '${names.sublist(0, names.length - 1).join(', ')} and ${names.last}';
  return 'Texts to $where cost more from $from, and carriers there may not deliver them. Your SIM is usually cheaper and surer.';
}

/// Asks before a campaign goes from the Contacts++ number: the cost against
/// the call credit, texts abroad, numbers that can't get texts and today's
/// limit. Returns 'send', 'credit' (add call credit first) or null.
Future<String?> confirmNumberSend(BuildContext context, NumberEstimate e, {int emails = 0}) {
  final skipped = e.invalid + e.unavailable + e.optedOut;
  final short = e.totalCents - e.availableCents;
  final abroad = abroadWarning(e.foreign);
  final lines = <String>[
    'Send ${e.canSend} ${e.canSend == 1 ? 'text' : 'texts'} from ${e.number}'
        '${emails > 0 ? ' and $emails ${emails == 1 ? 'email' : 'emails'}' : ''}. '
        'The texts cost ${formatCents(e.totalCents)} of your ${formatCents(e.availableCents)} call credit.',
    if (abroad != null) abroad,
    if (skipped > 0)
      '$skipped ${skipped == 1 ? 'number can’t' : 'numbers can’t'} get texts from this number and won’t be sent.',
    if (!e.withinToday)
      'Your number can send ${e.remainingToday} more texts today. Sending pauses there; resume it tomorrow.',
    if (!e.enoughCredit) 'Add ${formatCents(short)} of call credit in Contacts++ to send them all.',
  ];
  return showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Send from your Contacts++ number?'),
      content: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          for (final l in lines) Padding(padding: const EdgeInsets.only(bottom: 10), child: Text(l)),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
        if (!e.enoughCredit)
          FilledButton(onPressed: () => Navigator.pop(ctx, 'credit'), child: const Text('Add in Contacts++'))
        else
          FilledButton(onPressed: e.canSend == 0 ? null : () => Navigator.pop(ctx, 'send'), child: const Text('Send')),
      ],
    ),
  );
}

/// Shown where you choose what texts go from, when you have no Contacts++
/// number: what it is, and where to get one.
class GetNumberCard extends ConsumerWidget {
  const GetNumberCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final signedIn = ref.watch(accountProvider).valueOrNull != null;
    final c = AppColors.of(context);
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Row(children: [
            Icon(Icons.dialpad_outlined),
            SizedBox(width: 10),
            Expanded(child: Text('Text from a Contacts++ number', style: TextStyle(fontWeight: FontWeight.w600))),
          ]),
          const SizedBox(height: 6),
          Text(
            'A second number for calls and texts that keeps your SIM number private. '
            'Texts from it are paid from Contacts++ call credit and send from any phone, even without a SIM.'
            '${signedIn ? '' : ' Sign in to Contacts++ in Settings › Account first.'}',
            style: TextStyle(color: c.muted),
          ),
          const SizedBox(height: 10),
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              onPressed: () => openContactsNumbers(ref, ContactsNumberService.getNumberUrl),
              icon: const Icon(Icons.open_in_new, size: 18),
              label: const Text('Get a Contacts++ number'),
            ),
          ),
        ]),
      ),
    );
  }
}

/// Asks Contacts++ to let Messages++ text from the member's number (its own
/// permission, since it spends call credit). An older Contacts++ app that
/// can't approve it does nothing: back here with no answer, the website is
/// offered instead.
Future<void> allowNumberTexts(BuildContext context, WidgetRef ref) async {
  final messenger = ScaffoldMessenger.of(context);
  final version = ref.read(numberTextingVersionProvider.notifier);
  final auth = ref.read(contactsPlusAuthProvider);
  final Uri asked;
  try {
    asked = await ref.read(accountProvider.notifier).allowNumberTexts();
  } on ContactsPlusException catch (e) {
    messenger.showSnackBar(SnackBar(content: Text(e.message)));
    return;
  }
  late final AppLifecycleListener back;
  back = AppLifecycleListener(onResume: () {
    back.dispose();
    // The answer comes through the sign-in link; give it a moment.
    Future<void>.delayed(const Duration(seconds: 2), () async {
      version.state++;
      if (await auth.canTextFromNumber() == true) return;
      messenger.showSnackBar(SnackBar(
        duration: const Duration(seconds: 10),
        content: const Text('Contacts++ didn’t answer. Update the Contacts++ app, or allow it in your browser.'),
        action: SnackBarAction(
          label: 'Use browser',
          onPressed: () => launchUrl(asked.replace(path: '/connect'), mode: LaunchMode.externalApplication),
        ),
      ));
    });
  });
}

/// Shown where you choose what texts go from, before Messages++ may text
/// from a Contacts++ number: what it is, and the one tap that allows it.
class AllowNumberTextsCard extends ConsumerWidget {
  const AllowNumberTextsCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = AppColors.of(context);
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Row(children: [
            Icon(Icons.dialpad_outlined),
            SizedBox(width: 10),
            Expanded(child: Text('Text from your Contacts++ number', style: TextStyle(fontWeight: FontWeight.w600))),
          ]),
          const SizedBox(height: 6),
          Text(
            'Have a Contacts++ number? Messages++ can send texts from it, from any phone and even without a SIM, '
            'paid from your Contacts++ call credit. You always see the cost first.',
            style: TextStyle(color: c.muted),
          ),
          const SizedBox(height: 10),
          Wrap(spacing: 8, runSpacing: 8, children: [
            FilledButton.icon(
              onPressed: () => allowNumberTexts(context, ref),
              icon: const Icon(Icons.check, size: 18),
              label: const Text('Allow'),
            ),
            TextButton.icon(
              onPressed: () => openContactsNumbers(ref, ContactsNumberService.getNumberUrl),
              icon: const Icon(Icons.open_in_new, size: 18),
              label: const Text('Get a number'),
            ),
          ]),
        ]),
      ),
    );
  }
}
