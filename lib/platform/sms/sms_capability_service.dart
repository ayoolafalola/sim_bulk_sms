import '../../domain/models/send_settings.dart';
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
  const SimSubscription({required this.id, required this.slotIndex, this.label, this.carrier, this.countryIso, this.isDefault = false});
  final int id;          // device-specific; NOT a permanent SIM identity
  final int slotIndex;
  /// The slot as people know it ("SIM 1"), and as Send settings and the web give it.
  int get slot => slotIndex + 1;
  /// The phone's default SIM for texts.
  final bool isDefault;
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

/// "SIM 1 · MTN NG" → 1; null when the name doesn't say.
int? slotOf(String? simName) => int.tryParse(RegExp(r'^SIM (\d+)').firstMatch(simName ?? '')?.group(1) ?? '');

/// The SIMs texts go from, in turn. Only SIMs that are on in Send settings
/// ([cfg]) are ever given, whoever asks: the app, the web or the server.
///
/// - [picked]: the SIM you chose when sending (its subscription id).
/// - [choice]: the campaign's own, from the web: "all" or a slot ("2"). One
///   that is off or not in the phone leaves it to Send settings.
/// - Otherwise Send settings: every SIM that is on, in turn; or, when set to
///   ask, the phone's default SIM if it is on.
///
/// `[null]`: whichever SIM the phone uses (it doesn't list them, or doesn't
/// say which is the default, and none is off). Empty: no SIM may send now.
List<SimSubscription?> simsFor(String? choice, List<SimSubscription> subs, SendSettings cfg, {int? picked}) {
  if (subs.isEmpty) return cfg.someSimsOff || picked != null ? const [] : const [null];
  final on = [
    for (final s in [...subs]..sort((a, b) => a.slotIndex.compareTo(b.slotIndex)))
      if (cfg.isOn(s.slot)) s
  ];
  if (on.isEmpty) return const [];
  if (picked != null) {
    if (subs.every((s) => s.id != picked)) return const []; // taken out: wait, don't switch
    final sim = on.where((s) => s.id == picked).firstOrNull;
    if (sim != null) return [sim];
  }
  if (choice == 'all') return on;
  final slot = int.tryParse(choice ?? '');
  final named = on.where((s) => s.slot == slot).firstOrNull;
  if (named != null) return [named];
  if (cfg.useAllSims || on.length == 1) return on;
  final usual = on.where((s) => s.isDefault).firstOrNull;
  if (usual != null) return [usual];
  return cfg.someSimsOff || subs.any((s) => s.isDefault) ? [on.first] : const [null];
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
