import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:phone_numbers_parser/phone_numbers_parser.dart';
import '../../app/providers.dart';
import '../../app/sending_providers.dart';
import '../../app/settings_providers.dart';
import '../../data/repositories/settings_repository.dart';
import '../../domain/models/send_settings.dart';
import '../../platform/contacts_plus/contacts_number_service.dart';
import '../../platform/sms/sms_capability_service.dart';
import '../numbers/number_ui.dart';
import '../campaigns/campaign_labels.dart';
import '../common/page_layout.dart';
import '../sms_sending/sim_health.dart';
import 'send_usage.dart';

/// "NG (+234)" for every country the phone-number library knows, sorted by code.
final List<({String code, String label})> countryOptions = [
  for (final c in IsoCode.values.toList()..sort((a, b) => a.name.compareTo(b.name)))
    (code: c.name, label: '${c.name} (+${PhoneNumber(isoCode: c, nsn: '').countryCode})'),
];

/// "3 s apart · 100 an hour · 300 a day".
String limitsText(SendSettings s) => [
      if (s.delaySeconds > 0) '${s.delaySeconds} s apart',
      s.hourlyLimit > 0 ? '${s.hourlyLimit} an hour' : 'no hourly limit',
      s.dailyLimit > 0 ? '${s.dailyLimit} a day' : 'no daily limit',
      if (keptText(s) case final kept?) kept,
    ].join(' · ');

/// "kept for sign-in codes: 10 an hour, 30 a day"; null when nothing is.
String? keptText(SendSettings s) {
  final o = s.ordinary;
  final kept = [
    if (s.hourlyLimit > o.hourlyLimit) '${s.hourlyLimit - o.hourlyLimit} an hour',
    if (s.dailyLimit > o.dailyLimit) '${s.dailyLimit - o.dailyLimit} a day',
  ];
  return kept.isEmpty ? null : 'kept for sign-in codes: ${kept.join(', ')}';
}

/// Which SIMs may send, each with its delay and limits, the whole phone's
/// limits and the default country. Changes save immediately and apply to the
/// next message (also in the background).
class SendSettingsScreen extends ConsumerStatefulWidget {
  const SendSettingsScreen({super.key});

  @override
  ConsumerState<SendSettingsScreen> createState() => _SendSettingsScreenState();
}

class _SendSettingsScreenState extends ConsumerState<SendSettingsScreen> {
  SendSettings? _s;

  /// Contacts++ sends its sign-in codes from this phone: part of each limit
  /// can be kept for them.
  bool _sendsCodes = false;
  Timer? _saveDebounce;

  /// SIMs in this phone; empty until known (or where they can't be listed).
  List<SimSubscription> _subs = const [];
  Map<int, SimState> _health = const {};

  late final SettingsRepository _repo;
  bool _unsaved = false;

  @override
  void initState() {
    super.initState();
    _repo = ref.read(settingsRepositoryProvider);
    _load();
  }

  @override
  void dispose() {
    _saveDebounce?.cancel();
    if (_unsaved && _s != null) _repo.save(_s!); // flush the last change
    super.dispose();
  }

  Future<void> _load() async {
    final s = await _repo.load();
    var sims = const <SimSubscription>[];
    try {
      final sms = ref.read(smsServiceProvider);
      if ((await sms.getCapabilities()).platform == SmsPlatform.android) {
        sims = [...await sms.getAvailableSubscriptions()]..sort((a, b) => a.slotIndex.compareTo(b.slotIndex));
      }
    } catch (_) {/* no SIM list on this phone: the card explains */}
    final health = SimHealth.read(await _repo.simHealth());
    final sendsCodes = await ref.read(campaignRepositoryProvider).hasPriority();
    if (!mounted) return;
    setState(() {
      _s = s;
      _subs = sims;
      _health = health;
      _sendsCodes = sendsCodes;
    });
  }

  void _update(SendSettings s) {
    setState(() => _s = s);
    _unsaved = true;
    ref.read(defaultRegionProvider.notifier).state = s.defaultRegion;
    _saveDebounce?.cancel();
    _saveDebounce = Timer(const Duration(milliseconds: 400), () async {
      _unsaved = false;
      await _repo.save(s);
      if (mounted) ref.read(dataVersionProvider.notifier).state++;
    });
  }

  /// A paused SIM is tried with one text now instead of at its next time.
  Future<void> _tryNow() async {
    await SimHealth(settings: _repo, attempts: ref.read(attemptRepositoryProvider)).tryNow();
    await ref.read(backgroundSendServiceProvider)?.checkNow();
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('One waiting text is tried now. If it goes, the rest follow.')));
    await _load();
  }

  Future<void> _editSim(SimSubscription sim) => showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        showDragHandle: true,
        builder: (ctx) => SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(20, 0, 20, 20 + MediaQuery.viewInsetsOf(ctx).bottom),
          child: SafeArea(
            top: false,
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(simName(sim), style: Theme.of(ctx).textTheme.titleLarge),
              const SizedBox(height: 12),
              LimitsEditor(
                value: _s!.forSlot(sim.slot),
                keepForCodes: _sendsCodes,
                onChanged: (v) => _update(_s!.withSimRule(sim.slot,
                    delaySeconds: v.delaySeconds,
                    hourlyLimit: v.hourlyLimit,
                    dailyLimit: v.dailyLimit,
                    hourlyKeep: v.hourlyKeep,
                    dailyKeep: v.dailyKeep)),
              ),
              Align(
                alignment: Alignment.centerRight,
                child: FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('Done')),
              ),
            ]),
          ),
        ),
      );

  Widget _simTile(SendSettings s, SimSubscription sim, TextStyle? small) {
    final on = s.isOn(sim.slot);
    final health = _health[sim.slot];
    final scheme = Theme.of(context).colorScheme;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      ListTile(
        contentPadding: const EdgeInsets.only(left: 16, right: 8),
        title: Text(simName(sim)),
        subtitle: Text(on ? limitsText(s.forSlot(sim.slot)) : 'Off: no campaign, web or API text goes from it.',
            style: small),
        onTap: on ? () => _editSim(sim) : null,
        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
          if (on)
            IconButton(
                onPressed: () => _editSim(sim),
                icon: const Icon(Icons.tune),
                tooltip: 'Delay and limits for ${simShortName(sim)}'),
          Switch(
            value: on,
            onChanged: (v) => _update(s.withSimOn(sim.slot, v, known: [for (final x in _subs) x.slot])),
          ),
        ]),
      ),
      if (on)
        Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: UsageLine(slot: sim.slot, settings: s.forSlot(sim.slot))),
      if (on && health != null && health.paused)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 8, 8),
          child: Row(children: [
            Expanded(
              child: Text(
                  'Paused: it refused ${health.refused} texts in a row.'
                  '${health.retryAt == null ? '' : ' One is tried again at ${formatWhen(health.retryAt!)}.'}',
                  style: small?.copyWith(color: scheme.error)),
            ),
            TextButton(onPressed: _tryNow, child: const Text('Try now')),
          ]),
        )
      else if (on && health != null && health.refused > 0)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: Text('It refused the last ${health.refused} texts. Still sending.',
              style: small?.copyWith(color: scheme.error)),
        ),
    ]);
  }

  /// The SIMs that may send, and the member's Contacts++ number. Without a
  /// number, a card says what one is and where to get it.
  Widget _simCard(SendSettings s, TextStyle? small) {
    final titles = Theme.of(context).textTheme.titleSmall;
    final texting = ref.watch(numberTextingProvider);
    final numbers = texting.valueOrNull?.numbers ?? const <ContactsNumber>[];
    final notAllowed = texting.valueOrNull?.allowed == false;
    // The chosen number, kept while offline; gone when Contacts++ no longer lists it.
    final numberGone =
        s.numberId != null && texting.hasValue && !notAllowed && numbers.every((x) => x.id != s.numberId);
    final credit = texting.valueOrNull?.availableCents;
    final on = _subs.where((x) => s.isOn(x.slot)).length;
    // Switched on, but their SIM isn't in the phone now.
    final away = [
      for (final e in s.simRules.entries)
        if (e.value.on && _subs.isNotEmpty && _subs.every((x) => x.slot != e.key)) e.key
    ]..sort();
    return Column(children: [
      if (numbers.isNotEmpty || s.numberId != null) ...[
        Card(
          child: Padding(
            padding: const EdgeInsets.only(top: 12, bottom: 4),
            child: RadioGroup<String>(
              groupValue: s.numberId ?? '',
              onChanged: (v) => _update(s.withNumber((v ?? '').isEmpty ? null : v)),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16), child: Text('Send texts from', style: titles)),
                RadioListTile<String>(
                  value: '',
                  title: const Text('This phone\'s SIMs'),
                  subtitle: Text('The ones that are on below.', style: small),
                ),
                for (final number in numbers)
                  RadioListTile<String>(
                    value: number.id,
                    title: Text(number.label),
                    subtitle: Text(
                        '${number.ready ? '' : 'Getting ready: texts go from it once it\'s live. '}'
                        'Paid from Contacts++ call credit${credit == null ? '' : ' (${formatCents(credit)} left)'}, '
                        'up to ${texting.valueOrNull?.maxPerDay ?? 200} texts a day. Works without a SIM. '
                        'Texts to other countries cost more and may not arrive.',
                        style: small),
                  ),
                if (s.numberId != null && (numberGone || notAllowed || !texting.hasValue))
                  RadioListTile<String>(
                    value: s.numberId!,
                    title: const Text('Your Contacts++ number'),
                    subtitle: Text(
                        numberGone
                            ? 'It\'s no longer yours: campaigns stop before sending until you choose again.'
                            : notAllowed
                                ? 'Allow Messages++ to text from it (below), or choose a SIM.'
                                : 'Couldn\'t reach Contacts++ to check it. Texts go from it when it\'s reachable.',
                        style: small),
                  ),
              ]),
            ),
          ),
        ),
        const SizedBox(height: 8),
      ],
      if (_subs.isEmpty)
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(
                  s.someSimsOff
                      ? 'Messages++ can\'t see this phone\'s SIMs now, so texts wait: only the SIMs you turned on may '
                          'send. Check that a SIM is in and that Messages++ has the Phone permission.'
                      : 'This phone doesn\'t list its SIMs, so texts go from its default SIM.',
                  style: small),
              const SizedBox(height: 8),
              LimitsEditor(value: s, keepForCodes: _sendsCodes, onChanged: _update),
              UsageLine(slot: null, settings: s),
            ]),
          ),
        )
      else
        Card(
          child: Padding(
            padding: const EdgeInsets.only(top: 12, bottom: 4),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('SIMs that may send', style: titles),
                  const SizedBox(height: 4),
                  Text('Campaigns and texts from the web and the API go only from SIMs that are on.', style: small),
                ]),
              ),
              for (final sim in _subs) _simTile(s, sim, small),
              for (final slot in away)
                ListTile(
                  contentPadding: const EdgeInsets.only(left: 16, right: 8),
                  title: Text('SIM $slot'),
                  subtitle: Text('On, but not in the phone now.', style: small),
                  trailing: Switch(
                      value: true,
                      onChanged: (v) => _update(s.withSimOn(slot, v, known: [for (final x in _subs) x.slot]))),
                ),
              if (on == 0)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                  child: Text('No SIM in the phone is on: campaigns and texts from the web wait until one is.',
                      style: small?.copyWith(color: Theme.of(context).colorScheme.error)),
                ),
              if (on > 1) ...[
                const Divider(),
                Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Text('With more than one SIM on', style: titles)),
                RadioGroup<bool>(
                  groupValue: s.useAllSims,
                  onChanged: (v) => _update(s.copyWith(useAllSims: v ?? false)),
                  child: Column(children: [
                    RadioListTile<bool>(
                      value: true,
                      title: const Text('Take turns'),
                      subtitle: Text('More texts go out each minute. If one SIM stops, the others carry on.', style: small),
                    ),
                    RadioListTile<bool>(
                      value: false,
                      title: const Text('Ask each time'),
                      subtitle: Text(
                          'You choose when you send a campaign. Texts from the web and the API go from the '
                          'phone\'s default SIM if it is on, unless a SIM is chosen there.',
                          style: small),
                    ),
                  ]),
                ),
              ],
            ]),
          ),
        ),
      if (texting.hasValue && numbers.isEmpty)
        Padding(
            padding: const EdgeInsets.only(top: 8, bottom: 8),
            child: notAllowed ? const AllowNumberTextsCard() : const GetNumberCard()),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final s = _s;
    if (s == null) {
      return Scaffold(
          appBar: AppBar(title: const Text('Send settings')), body: const Center(child: CircularProgressIndicator()));
    }
    final small = Theme.of(context).textTheme.bodySmall;
    final phone = s.phoneOnly;
    final phoneOff = phone.delaySeconds == 0 && phone.hourlyLimit == 0 && phone.dailyLimit == 0;

    return Scaffold(
      appBar: AppBar(title: const Text('Send settings')),
      body: ListView(padding: pagePadding(context, extra: 24), children: [
        Text(
            'Sending too fast or too much can get a SIM blocked by the carrier. '
            'These settings apply to the next message, including scheduled and background sends.',
            style: small),
        const SizedBox(height: 16),
        _simCard(s, small),
        const SizedBox(height: 8),
        Card(
          clipBehavior: Clip.antiAlias,
          child: ExpansionTile(
            title: const Text('Advanced: whole phone'),
            subtitle: Text(phoneOff ? 'Off: only each SIM\'s own limits' : limitsText(phone), style: small),
            childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            children: [
              Text(
                  'For all SIMs together, on top of each SIM\'s own limits. Whichever is reached first applies.',
                  style: small),
              const SizedBox(height: 8),
              UsageLine(slot: null, settings: phone),
              LimitsEditor(
                value: phone,
                minDelay: 0,
                keepForCodes: _sendsCodes,
                delayTitle: 'Shortest gap between any two texts',
                onChanged: (v) => _update(s.copyWith(
                    phoneDelaySeconds: v.delaySeconds,
                    phoneHourlyLimit: v.hourlyLimit,
                    phoneDailyLimit: v.dailyLimit,
                    phoneHourlyKeep: v.hourlyKeep,
                    phoneDailyKeep: v.dailyKeep)),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 8, 4, 0),
          child: Text(
              'Limits count texts sent in the last 60 minutes and the last 24 hours. '
              'When one is reached, sending pauses and resumes automatically.',
              style: small),
        ),
        const SizedBox(height: 16),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('Default country', style: Theme.of(context).textTheme.titleSmall),
              const SizedBox(height: 4),
              Text('Used for numbers saved or imported without a +country code.', style: small),
              const SizedBox(height: 8),
              DropdownMenu<String>(
                initialSelection: s.defaultRegion,
                enableFilter: true,
                requestFocusOnTap: true,
                expandedInsets: EdgeInsets.zero,
                menuHeight: 320,
                dropdownMenuEntries: [
                  for (final c in countryOptions) DropdownMenuEntry(value: c.code, label: c.label),
                ],
                onSelected: (v) {
                  if (v != null) _update(s.copyWith(defaultRegion: v));
                },
              ),
            ]),
          ),
        ),
      ]),
    );
  }
}

/// The delay between texts and the hourly and daily limits, for one SIM or the
/// whole phone.
class LimitsEditor extends StatefulWidget {
  const LimitsEditor(
      {super.key,
      required this.value,
      required this.onChanged,
      this.minDelay = SendSettings.minDelay,
      this.delayTitle = 'Delay between messages',
      this.keepForCodes = false});
  final SendSettings value;
  final ValueChanged<SendSettings> onChanged;
  final int minDelay;
  final String delayTitle;

  /// Offers to keep part of each limit for sign-in codes.
  final bool keepForCodes;

  @override
  State<LimitsEditor> createState() => _LimitsEditorState();
}

class _LimitsEditorState extends State<LimitsEditor> {
  // Its own copy: in a sheet, the page behind it doesn't rebuild this one.
  late SendSettings _v = widget.value;
  late final _hourly =
      TextEditingController(text: '${_v.hourlyLimit > 0 ? _v.hourlyLimit : SendSettings.defaultHourlyLimit}');
  late final _daily =
      TextEditingController(text: '${_v.dailyLimit > 0 ? _v.dailyLimit : SendSettings.defaultDailyLimit}');
  late final _hourlyKeep = TextEditingController(text: '${_v.hourlyKeep}');
  late final _dailyKeep = TextEditingController(text: '${_v.dailyKeep}');

  @override
  void dispose() {
    _hourly.dispose();
    _daily.dispose();
    _hourlyKeep.dispose();
    _dailyKeep.dispose();
    super.dispose();
  }

  void _set({int? delay, int? hourly, int? daily, int? hourlyKeep, int? dailyKeep}) {
    // On top of the newest settings, which may have changed elsewhere on the page.
    setState(() => _v = widget.value.copyWith(
        delaySeconds: delay ?? _v.delaySeconds,
        hourlyLimit: hourly ?? _v.hourlyLimit,
        dailyLimit: daily ?? _v.dailyLimit,
        hourlyKeep: hourlyKeep ?? _v.hourlyKeep,
        dailyKeep: dailyKeep ?? _v.dailyKeep));
    widget.onChanged(_v);
  }

  static int _parse(TextEditingController c, int fallback) {
    final v = int.tryParse(c.text.trim());
    return v == null || v < 1 ? fallback : v;
  }

  Widget _limit(String title, int value, TextEditingController ctrl, int fallback, ValueChanged<int> set,
          {required int left, required TextEditingController keepCtrl, required ValueChanged<int> keep}) =>
      Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(title),
          value: value > 0,
          onChanged: (on) => set(on ? _parse(ctrl, fallback) : 0),
        ),
        if (value > 0)
          TextField(
            controller: ctrl,
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: const InputDecoration(labelText: 'Messages', isDense: true),
            onChanged: (_) => set(_parse(ctrl, fallback)),
          ),
        if (value > 0 && widget.keepForCodes)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: TextField(
              controller: keepCtrl,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              decoration: InputDecoration(
                labelText: 'Keep for sign-in codes and urgent texts',
                helperText: left == value
                    ? 'Nothing is kept: campaigns may use all $value.'
                    : 'Campaigns stop at $left. The other ${value - left} stay free for codes.',
                helperMaxLines: 2,
                isDense: true,
              ),
              onChanged: (_) => keep(int.tryParse(keepCtrl.text.trim()) ?? 0),
            ),
          ),
      ]);

  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const SizedBox(height: 8),
        Text('${widget.delayTitle}: ${_v.delaySeconds == 0 ? 'off' : '${_v.delaySeconds} s'}',
            style: Theme.of(context).textTheme.titleSmall),
        Slider(
          value: _v.delaySeconds.toDouble(),
          min: widget.minDelay.toDouble(),
          max: SendSettings.maxDelay.toDouble(),
          divisions: SendSettings.maxDelay - widget.minDelay,
          label: '${_v.delaySeconds} s',
          onChanged: (v) => _set(delay: v.round()),
        ),
        _limit('Hourly limit', _v.hourlyLimit, _hourly, SendSettings.defaultHourlyLimit, (v) => _set(hourly: v),
            left: _v.ordinary.hourlyLimit, keepCtrl: _hourlyKeep, keep: (v) => _set(hourlyKeep: v)),
        _limit('Daily limit', _v.dailyLimit, _daily, SendSettings.defaultDailyLimit, (v) => _set(daily: v),
            left: _v.ordinary.dailyLimit, keepCtrl: _dailyKeep, keep: (v) => _set(dailyKeep: v)),
        const SizedBox(height: 12),
      ]);
}
