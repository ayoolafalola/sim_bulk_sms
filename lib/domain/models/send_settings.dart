/// User-adjustable sending safety settings. A limit of 0 means "off".
class SendSettings {
  const SendSettings({
    this.delaySeconds = defaultDelaySeconds,
    this.hourlyLimit = defaultHourlyLimit,
    this.dailyLimit = defaultDailyLimit,
    this.defaultRegion = defaultRegionCode,
    this.useAllSims = false,
    this.simSlot,
    this.numberId,
    this.sims = 1,
  });
  static const defaultDelaySeconds = 3;
  static const defaultHourlyLimit = 100;
  static const defaultDailyLimit = 300;
  static const defaultRegionCode = 'NG';
  static const minDelay = 1, maxDelay = 30;

  /// Pause between two messages from one SIM (Android direct sending).
  final int delaySeconds;

  /// Messages sent from one SIM in any rolling 60 minutes / 24 hours.
  final int hourlyLimit, dailyLimit;

  /// ISO country used for numbers typed without +country code.
  final String defaultRegion;

  /// Send from every SIM in the phone in turn (more texts a minute), instead
  /// of one. Ignored when a campaign was given a SIM, or there's one SIM.
  final bool useAllSims;

  /// The SIM texts go from without asking (1 = the first slot), or null to
  /// ask when you send (texts from the web then go from the phone's default
  /// SIM). Not used while [useAllSims] is on.
  final int? simSlot;

  /// The member's Contacts++ number texts go from instead of a SIM (paid
  /// from call credit), or null for the SIMs. Wins over the SIM choices.
  final String? numberId;

  /// The choice as campaigns and the web give it: "number:<id>", "all", a
  /// slot ("2"), or null.
  String? get simChoice => numberId != null
      ? 'number:$numberId'
      : useAllSims
          ? 'all'
          : simSlot?.toString();

  /// Ask each time ([slot] and [all] unset), one SIM, every SIM in turn, or
  /// the Contacts++ number [number].
  SendSettings withSims({int? slot, bool all = false, String? number}) => SendSettings(
        delaySeconds: delaySeconds,
        hourlyLimit: hourlyLimit,
        dailyLimit: dailyLimit,
        defaultRegion: defaultRegion,
        useAllSims: number == null && all,
        simSlot: number != null || all ? null : slot,
        numberId: number,
        sims: sims,
      );

  /// How many SIMs share the sending (not saved; see [forSims]).
  final int sims;

  /// The pause between two messages from the phone: each SIM keeps
  /// [delaySeconds] between its own messages.
  Duration get delay => Duration(milliseconds: delaySeconds * 1000 ~/ sims);

  /// These settings for sending from [count] SIMs in turn: each SIM keeps the
  /// delay and limits, so the phone sends [count] times as many.
  SendSettings forSims(int count) => count <= 1
      ? this
      : SendSettings(
          delaySeconds: delaySeconds,
          hourlyLimit: hourlyLimit * count,
          dailyLimit: dailyLimit * count,
          defaultRegion: defaultRegion,
          useAllSims: useAllSims,
          simSlot: simSlot,
          numberId: numberId,
          sims: count,
        );

  SendSettings copyWith(
          {int? delaySeconds, int? hourlyLimit, int? dailyLimit, String? defaultRegion, bool? useAllSims}) =>
      SendSettings(
        delaySeconds: delaySeconds ?? this.delaySeconds,
        hourlyLimit: hourlyLimit ?? this.hourlyLimit,
        dailyLimit: dailyLimit ?? this.dailyLimit,
        defaultRegion: defaultRegion ?? this.defaultRegion,
        useAllSims: useAllSims ?? this.useAllSims,
        simSlot: simSlot,
        numberId: numberId,
        sims: sims,
      );
}
