import 'dart:io' show Platform;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../app/sending_providers.dart';
import '../account/account_controller.dart';
import '../../platform/contacts_plus/installation.dart';
import '../../platform/sms/sms_capability_service.dart';
import '../sms_sending/sim_health.dart';
import 'relay_runner.dart';

final relayRunnerProvider = Provider((ref) => RelayRunner(
      db: ref.watch(databaseProvider),
      transport: ContactsRelayTransport(ref.watch(contactsPlusAuthProvider),
          installationId: Installation(ref.watch(databaseProvider)).id),
      signInId: ref.watch(contactsPlusAuthProvider).signInId,
      campaigns: ref.watch(campaignRepositoryProvider),
      platform: () => Platform.isIOS ? 'ios' : 'android',
    ));

/// Campaigns made from web texts that wait for the member's taps (iPhone, or
/// Android without direct sending). The Messages tab offers to open them.
final relayWaitingProvider = StateProvider<List<int>>((ref) => const []);

/// Runs the phone relay: claim, send, report.
final relayControllerProvider = Provider((ref) => RelayController(ref));

class RelayController {
  RelayController(this._ref);
  final Ref _ref;
  bool _busy = false;

  Future<void> run() async {
    if (_busy || _ref.read(accountProvider).valueOrNull == null) return;
    _busy = true;
    try {
      // The background sender found the sign-in ended: the screens say so too.
      if (await _ref.read(contactsPlusAuthProvider).signInEnded()) {
        _ref.invalidate(accountProvider);
        return;
      }
      final runner = _ref.read(relayRunnerProvider);
      await _reportSims(runner);
      final fresh = await runner.claim();
      if (fresh.isNotEmpty) _ref.read(dataVersionProvider.notifier).state++;
      // Also texts claimed earlier that never started (e.g. the app stopped).
      final ids = {...fresh, ...await runner.unstarted()};
      final waiting = <int>[];
      for (final id in ids) {
        if (!await _sendAutomatically(id)) waiting.add(id);
      }
      if (waiting.isNotEmpty) {
        final shown = _ref.read(relayWaitingProvider);
        _ref.read(relayWaitingProvider.notifier).state = [...shown, ...waiting.where((id) => !shown.contains(id))];
      }
      await runner.reportResults();
    } catch (_) {
      // Tried again on the next push, return to the app or minute.
    } finally {
      _busy = false;
    }
  }

  /// So the web can offer the SIMs that may send, and no others.
  Future<void> _reportSims(RelayRunner runner) async {
    try {
      final sms = _ref.read(smsServiceProvider);
      if ((await sms.getCapabilities()).platform != SmsPlatform.android) return;
      final settings = _ref.read(settingsRepositoryProvider);
      await runner.reportSims(await sms.getAvailableSubscriptions(),
          cfg: await settings.load(), health: SimHealth.read(await settings.simHealth()));
    } catch (_) {/* tried again on the next run */}
  }

    /// Android with direct sending: the background service sends it (chats
  /// first, then the SIM). Elsewhere: chats and emails go now; texts wait.
  Future<bool> _sendAutomatically(int campaignId) async {
    final bg = _ref.read(backgroundSendServiceProvider);
    final caps = await _ref.read(smsServiceProvider).getCapabilities();
    if (bg != null && caps.canSendDirectly) return bg.startSend(campaignId);
    final orchestrator = _ref.read(sendOrchestratorProvider);
    await orchestrator.runEmails(campaignId); // runs the Contacts++ chats too
    final pending = await _ref.read(campaignRepositoryProvider).pendingByChannel(campaignId);
    return pending.sms == 0;
  }

  Future<void> reportResults() async {
    try {
      await _ref.read(relayRunnerProvider).reportResults();
    } catch (_) {}
  }
}
