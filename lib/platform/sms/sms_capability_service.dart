import '../../domain/models/statuses.dart';

enum SmsPlatform { android, ios }
enum DirectSendBlocker {
  none, permissionDenied, permissionPermanentlyDenied, noTelephony, noSim, playPolicyUnresolved,
  /// Android: SMS permissions may only be used while this is the default messaging app (Play policy).
  notDefaultApp,
}

class SmsCapabilities {
  const SmsCapabilities({
    required this.platform,
    required this.canSendDirectly,
    required this.usesComposerHandoff,
    required this.canSelectSim,
    required this.blocker,
    this.messageForUser,
  });
  final SmsPlatform platform;
  final bool canSendDirectly;      // Android only; never true on iOS
  final bool usesComposerHandoff;  // iOS (and Android fallback)
  final bool canSelectSim;
  final DirectSendBlocker blocker;
  final String? messageForUser;
}

class SimSubscription {
  const SimSubscription({required this.id, required this.slotIndex, this.label, this.carrier, this.countryIso});
  final int id;          // device-specific; NOT a permanent SIM identity
  final int slotIndex;
  final String? label;
  final String? carrier; // no phone number is inferred
  /// The SIM's country ("NG"), when the phone says.
  final String? countryIso;
}

/// "SIM 2 · Airtel": how a SIM is named in the app and on the web.
String simName(SimSubscription s) {
  final carrier = (s.carrier ?? '').trim();
  final label = (s.label ?? '').trim();
  return [
    'SIM ${s.slotIndex + 1}',
    if (carrier.isNotEmpty) carrier,
    // The name given in the phone's settings, when it says more.
    if (label.isNotEmpty && label.toLowerCase() != carrier.toLowerCase() &&
        !RegExp(r'^sim ?\d*$', caseSensitive: false).hasMatch(label)) label,
  ].join(' · ');
}

/// "SIM 2 · Airtel", without the name given in the phone's settings: for tight places.
String simShortName(SimSubscription s) =>
    ['SIM ${s.slotIndex + 1}', if (s.carrier?.isNotEmpty ?? false) s.carrier!].join(' · ');

/// Which SIM a text went from, on phones with more than one; null when there's nothing worth saying.
String? sentFromSim(int? subId, List<SimSubscription> sims) =>
    subId == null || sims.length < 2 ? null : sims.where((s) => s.id == subId).map(simShortName).firstOrNull;

/// The SIMs texts go from, in turn, for a SIM choice: "all" (every SIM, when
/// there are two or more), a slot ("2", counted from 1), or null. `[null]`
/// means the phone's default SIM: also used when the chosen SIM isn't in the
/// phone now, so the texts still go.
List<int?> simsFor(String? choice, List<SimSubscription> subs) {
  if (choice == 'all') return subs.length > 1 ? [for (final s in subs) s.id] : [null];
  final slot = int.tryParse(choice ?? '');
  final sub = slot == null ? null : subs.where((s) => s.slotIndex == slot - 1).firstOrNull;
  return [sub?.id];
}

class SmsSendRequest {
  const SmsSendRequest({
    required this.campaignRecipientId, required this.attemptId,
    required this.phoneE164, required this.body, this.subscriptionId,
  });
  final int campaignRecipientId;
  final int attemptId;
  final String phoneE164;
  final String body;
  final int? subscriptionId;
}

/// Event from the native layer. Always carries both ids (spec §8.1).
class SmsEvent {
  const SmsEvent({required this.type, required this.campaignRecipientId, required this.attemptId, this.errorCode, this.errorMessage});
  final String type; // sendStarted | sendSucceeded | sendFailed | deliveryReported | deliveryFailed | composerResult
  final int campaignRecipientId;
  final int attemptId;
  final String? errorCode;
  final String? errorMessage;
}

/// Android: `submitted` now, final result arrives via [events].
/// iOS: `awaitingUserAction` now; composer result arrives via [events].
class SmsOperationResult {
  const SmsOperationResult(this.status, {this.errorCode, this.errorMessage, this.storedMessageId, this.sim});
  final RecipientStatus status;
  final String? errorCode;
  final String? errorMessage;
  /// Android default messaging app: the text's row in the phone's message store.
  final int? storedMessageId;
  /// The SIM it went from, e.g. "SIM 1 · MTN NG" (Android; null when unknown).
  final String? sim;
}

abstract class SmsCapabilityService {
  Future<SmsCapabilities> getCapabilities();
  Future<bool> requestRequiredPermissions();
  /// Empty on iOS. Never fabricates SIM details.
  Future<List<SimSubscription>> getAvailableSubscriptions();
  Future<SmsOperationResult> sendMessage(SmsSendRequest request);
  Stream<SmsEvent> get events;
}
