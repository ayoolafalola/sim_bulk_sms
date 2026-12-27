import 'dart:convert';

/// One SIM's own sending rules. A null number means "as the settings for any SIM".
class SimRule {
  const SimRule({this.on = true, this.delaySeconds, this.hourlyLimit, this.dailyLimit});

  /// Whether Messages++ may send campaigns, web and API texts from it.
  final bool on;
  final int? delaySeconds, hourlyLimit, dailyLimit;

  SimRule copyWith({bool? on, int? delaySeconds, int? hourlyLimit, int? dailyLimit}) => SimRule(
        on: on ?? this.on,
        delaySeconds: delaySeconds ?? this.delaySeconds,
        hourlyLimit: hourlyLimit ?? this.hourlyLimit,
        dailyLimit: dailyLimit ?? this.dailyLimit,
      );

  Map<String, Object?> toMap() => {
        'on': on,
        if (delaySeconds != null) 'delay': delaySeconds,
        if (hourlyLimit != null) 'hourly': hourlyLimit,
        if (dailyLimit != null) 'daily': dailyLimit,
      };

  static SimRule fromMap(Map<dynamic, dynamic> m) => SimRule(
        on: m['on'] != false,
        delaySeconds: (m['delay'] as num?)?.toInt().clamp(SendSettings.minDelay, SendSettings.maxDelay),
        hourlyLimit: (m['hourly'] as num?)?.toInt().clamp(0, 100000),
        dailyLimit: (m['daily'] as num?)?.toInt().clamp(0, 100000),
      );
}

/// User-adjustable sending safety settings. A limit of 0 means "off".
///
/// Slots count from 1, as the phone names them ("SIM 1").
class SendSettings {
  const SendSettings({
    this.delaySeconds = defaultDelaySeconds,
    this.hourlyLimit = defaultHourlyLimit,
    this.dailyLimit = defaultDailyLimit,
    this.phoneDelaySeconds = 0,
    this.phoneHourlyLimit = 0,
    this.phoneDailyLimit = 0,
    this.defaultRegion = defaultRegionCode,
    this.useAllSims = false,
    this.simRules = const {},
    this.otherSimsOn = true,
    this.numberId,
    this.combinedDelay,
  });
  static const defaultDelaySeconds = 3;
  static const defaultHourlyLimit = 100;
  static const defaultDailyLimit = 300;
  static const defaultRegionCode = 'NG';
  static const minDelay = 1, maxDelay = 30;

  /// Pause between two messages from one SIM (Android direct sending), for
  /// SIMs without their own number in [simRules].
  final int delaySeconds;

  /// Messages sent from one SIM in any rolling 60 minutes / 24 hours, for
  /// SIMs without their own number in [simRules].
  final int hourlyLimit, dailyLimit;

  /// The whole phone, all its SIMs together: the shortest gap between any two
  /// texts, and the most in 60 minutes / 24 hours. 0 = off.
  final int phoneDelaySeconds, phoneHourlyLimit, phoneDailyLimit;

  /// ISO country used for numbers typed without +country code.
  final String defaultRegion;

  /// With more than one SIM on: take turns, instead of asking when you send
  /// (texts from the web then go from the phone's default SIM, if it is on).
  final bool useAllSims;

  /// What was set for each SIM slot.
  final Map<int, SimRule> simRules;

  /// Whether a SIM in a slot nothing was set for may send.
  final bool otherSimsOn;

  /// The member's Contacts++ number texts go from instead of a SIM (paid
  /// from call credit), or null for the SIMs. Wins over the SIM choices.
  final String? numberId;

  /// Set by [together]: the average pause between texts from several SIMs.
  final Duration? combinedDelay;

  /// Whether texts may go from the SIM in this slot.
  bool isOn(int slot) => simRules[slot]?.on ?? otherSimsOn;

  /// Whether any SIM is off, so sending from "whichever SIM" isn't allowed.
  bool get someSimsOff => !otherSimsOn || simRules.values.any((r) => !r.on);

  /// The only SIM that may send, when it's down to one.
  int? get simSlot {
    if (otherSimsOn) return null;
    final on = [
      for (final e in simRules.entries)
        if (e.value.on) e.key
    ];
    return on.length == 1 ? on.single : null;
  }

  /// The slots turned on; `[null]` when nothing was set (any SIM).
  List<int?> get slotsOn {
    final on = [
      for (final e in simRules.entries)
        if (e.value.on) e.key
    ];
    return on.isEmpty ? const [null] : on;
  }

  /// What the phone sends as it is set, all its SIMs together.
  SendSettings get overall => useAllSims ? together(slotsOn) : together([slotsOn.firstOrNull]);

  /// The choice as campaigns and the web give it: "number:<id>", "all", a
  /// slot ("2"), or null.
  String? get simChoice => numberId != null
      ? 'number:$numberId'
      : useAllSims
          ? 'all'
          : simSlot?.toString();

  /// The settings for the SIM in [slot] (null: the phone didn't say which).
  SendSettings forSlot(int? slot) {
    final r = simRules[slot];
    return r == null
        ? this
        : copyWith(delaySeconds: r.delaySeconds, hourlyLimit: r.hourlyLimit, dailyLimit: r.dailyLimit);
  }

  /// The whole phone's limits, in the form [checkLimits] takes.
  SendSettings get phoneOnly =>
      SendSettings(delaySeconds: phoneDelaySeconds, hourlyLimit: phoneHourlyLimit, dailyLimit: phoneDailyLimit);

  /// These SIMs sending in turn, as one: for "takes about 20 min" and the
  /// usage line. The sender itself keeps to each SIM's own numbers.
  SendSettings together(List<int?> slots) {
    final sims = [for (final s in slots.isEmpty ? const [null] : slots) forSlot(s)];
    var perSecond = 0.0, hourly = 0, daily = 0;
    var noHourly = false, noDaily = false;
    for (final s in sims) {
      perSecond += 1 / s.delaySeconds;
      hourly += s.hourlyLimit;
      daily += s.dailyLimit;
      noHourly |= s.hourlyLimit <= 0;
      noDaily |= s.dailyLimit <= 0;
    }
    int cap(int sum, bool none, int phone) => none ? phone : (phone > 0 && phone < sum ? phone : sum);
    final ms = (1000 / perSecond).round();
    return copyWith(
      hourlyLimit: cap(hourly, noHourly, phoneHourlyLimit),
      dailyLimit: cap(daily, noDaily, phoneDailyLimit),
      combinedDelay: Duration(milliseconds: ms < phoneDelaySeconds * 1000 ? phoneDelaySeconds * 1000 : ms),
    );
  }

  /// The pause between two messages.
  Duration get delay => combinedDelay ?? Duration(seconds: delaySeconds);

  /// Turns the SIM in [slot] on or off. [known] are the slots with a SIM now:
  /// their state is written down, so a SIM put in another slot later stays off
  /// until you turn it on.
  SendSettings withSimOn(int slot, bool on, {Iterable<int> known = const []}) => copyWith(
        simRules: {
          ...simRules,
          for (final s in known) s: (simRules[s] ?? const SimRule()).copyWith(on: isOn(s)),
          slot: (simRules[slot] ?? const SimRule()).copyWith(on: on),
        },
        otherSimsOn: false,
      );

  /// Changes one SIM's own numbers.
  SendSettings withSimRule(int slot, {int? delaySeconds, int? hourlyLimit, int? dailyLimit}) => copyWith(simRules: {
        ...simRules,
        slot: (simRules[slot] ?? SimRule(on: isOn(slot)))
            .copyWith(delaySeconds: delaySeconds, hourlyLimit: hourlyLimit, dailyLimit: dailyLimit),
      });

  /// Sends from the Contacts++ number [id], or from the SIMs (null).
  SendSettings withNumber(String? id) => SendSettings(
        delaySeconds: delaySeconds,
        hourlyLimit: hourlyLimit,
        dailyLimit: dailyLimit,
        phoneDelaySeconds: phoneDelaySeconds,
        phoneHourlyLimit: phoneHourlyLimit,
        phoneDailyLimit: phoneDailyLimit,
        defaultRegion: defaultRegion,
        useAllSims: useAllSims,
        simRules: simRules,
        otherSimsOn: otherSimsOn,
        numberId: id,
      );

  SendSettings copyWith({
    int? delaySeconds,
    int? hourlyLimit,
    int? dailyLimit,
    int? phoneDelaySeconds,
    int? phoneHourlyLimit,
    int? phoneDailyLimit,
    String? defaultRegion,
    bool? useAllSims,
    Map<int, SimRule>? simRules,
    bool? otherSimsOn,
    Duration? combinedDelay,
  }) =>
      SendSettings(
        delaySeconds: delaySeconds ?? this.delaySeconds,
        hourlyLimit: hourlyLimit ?? this.hourlyLimit,
        dailyLimit: dailyLimit ?? this.dailyLimit,
        phoneDelaySeconds: phoneDelaySeconds ?? this.phoneDelaySeconds,
        phoneHourlyLimit: phoneHourlyLimit ?? this.phoneHourlyLimit,
        phoneDailyLimit: phoneDailyLimit ?? this.phoneDailyLimit,
        defaultRegion: defaultRegion ?? this.defaultRegion,
        useAllSims: useAllSims ?? this.useAllSims,
        simRules: simRules ?? this.simRules,
        otherSimsOn: otherSimsOn ?? this.otherSimsOn,
        numberId: numberId,
        combinedDelay: combinedDelay ?? this.combinedDelay,
      );

  /// The SIM switches and numbers, as saved.
  String simRulesJson() => jsonEncode({
        'others': otherSimsOn,
        'sims': {for (final e in simRules.entries) '${e.key}': e.value.toMap()},
      });

  /// Reads [simRulesJson]. Before there were switches, one SIM was chosen
  /// ([legacySlot]: the only one on) or none (all of them on).
  static ({Map<int, SimRule> rules, bool others}) readSimRules(String? json, {int? legacySlot}) {
    try {
      if (json != null && json.isNotEmpty) {
        final m = jsonDecode(json) as Map;
        return (
          rules: {
            for (final e in (m['sims'] as Map).entries) int.parse('${e.key}'): SimRule.fromMap(e.value as Map),
          },
          others: m['others'] == true,
        );
      }
    } catch (_) {
      // Unreadable: no SIM is assumed to be allowed beyond the one chosen before.
      return (rules: {if (legacySlot != null) legacySlot: const SimRule()}, others: legacySlot == null);
    }
    return (rules: {if (legacySlot != null) legacySlot: const SimRule()}, others: legacySlot == null);
  }
}
