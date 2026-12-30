import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import 'account_controller.dart';

/// Whether Contacts++ ended this phone's sign-in (nobody tapped Sign out) and
/// nobody has signed in since.
final signInEndedProvider = FutureProvider<bool>((ref) async {
  ref.watch(accountProvider);
  ref.watch(dataVersionProvider);
  return ref.watch(contactsPlusAuthProvider).signInEnded();
});

/// On Campaigns until someone signs in again, or signs out on purpose.
class SignedOutBanner extends StatelessWidget {
  const SignedOutBanner({super.key});

  static const title = 'Signed out of Contacts++';
  static const text = 'Texts from the web, the API and your organisations wait until you sign in again.';

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Card(
      color: scheme.errorContainer,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Icon(Icons.logout, color: scheme.onErrorContainer),
            const SizedBox(width: 8),
            Expanded(
              child: Text(title,
                  style: Theme.of(context).textTheme.titleSmall?.copyWith(color: scheme.onErrorContainer)),
            ),
          ]),
          const SizedBox(height: 8),
          Text(text, style: TextStyle(color: scheme.onErrorContainer)),
          const SizedBox(height: 8),
          FilledButton.icon(
              onPressed: () => context.push('/settings/account'),
              icon: const Icon(Icons.login),
              label: const Text('Sign in again')),
        ]),
      ),
    );
  }
}
