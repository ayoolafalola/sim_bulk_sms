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
import '../common/page_layout.dart';

/// "NG (+234)" for every country the phone-number library knows, sorted by code.
final List<({String code, String label})> countryOptions = [
  for (final c in IsoCode.values.toList()..sort((a, b) => a.name.compareTo(b.name)))
    (code: c.name, label: '${c.name} (+${PhoneNumber(isoCode: c, nsn: '').countryCode})'),
];

/// Delay between messages, hourly/daily limits and default country. Changes
/// save immediately and apply to the next message (also in the background).
class SendSettingsScreen extends ConsumerStatefulWidget {
  const SendSettingsScreen({super.key});

  @override
  ConsumerState<SendSettingsScreen> createState() => _SendSettingsScreenState();
}

class _SendSettingsScreenState extends ConsumerState<SendSettingsScreen> {
  SendSettings? _s;
  final _hourly = TextEditingController();
  final _daily = TextEditingController();
  Timer? _saveDebounce;
  ({int hour, int day})? _usage;

  /// SIMs in this phone; null until known (or where SIMs can't be listed).
  List<SimSubscription>? _subs;
  int? get _simCount => _subs?.length;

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
    _hourly.dispose();
    _daily.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final s = await _repo.load();
    final now = DateTime.now();
    final sent = await ref.read(attemptRepositoryProvider).sendTimesSince(now.subtract(const Duration(hours: 24)));
    List<SimSubscription>? sims;
    try {
      final sms = ref.read(smsServiceProvider);
      if ((await sms.getCapabilities()).canSelectSim) {
        sims = [...await sms.getAvailableSubscriptions()]..sort((a, b) => a.slotIndex.compareTo(b.slotIndex));
      }
    } catch (_) {/* no SIM list on this phone: the switch explains */}
    if (!mounted) return;
    setState(() {
      _s = s;
      _subs = sims;
      _hourly.text = '${s.hourlyLimit > 0 ? s.hourlyLimit : SendSettings.defaultHourlyLimit}';
      _daily.text = '${s.dailyLimit > 0 ? s.dailyLimit : SendSettings.defaultDailyLimit}';
      _usage = (hour: sent.where((t) => now.difference(t) < const Duration(hours: 1)).length, day: sent.length);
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

  /// What texts go from: ask each time, one SIM, every SIM in turn, or the
  /// member's Contacts++ number. Where the phone can't list its SIMs and
  /// there's no number, only the all-SIMs switch (explained). Without a
  /// number, a card says what one is and where to get it.
  Widget _simCard(SendSettings s, TextStyle? small) {
    final subs = _subs ?? const <SimSubscription>[];
    final texting = ref.watch(numberTextingProvider);
    final numbers = texting.valueOrNull?.numbers ?? const <ContactsNumber>[];
    final notAllowed = texting.valueOrNull?.allowed == false;
    final getNumber = texting.hasValue && numbers.isEmpty
        ? Padding(
            padding: const EdgeInsets.only(top: 8, bottom: 8),
            child: notAllowed ? const AllowNumberTextsCard() : const GetNumberCard())
        : const SizedBox.shrink();
    if (subs.isEmpty && numbers.isEmpty && s.numberId == null) {
      return Column(children: [
        Card(
          child: SwitchListTile(
            title: const Text('Send from all SIMs'),
            subtitle: Text(
                'Texts take turns across every SIM in the phone, so more go out each minute. '
                'This phone can\'t choose a SIM, so texts go from its default SIM.',
                style: small),
            value: s.useAllSims,
            onChanged: (on) => _update(s.copyWith(useAllSims: on)),
          ),
        ),
        getNumber,
      ]);
    }
    final n = subs.length;
    final missing = subs.isNotEmpty &&
        s.numberId == null &&
        s.simSlot != null &&
        !s.useAllSims &&
        subs.every((x) => x.slotIndex != s.simSlot! - 1);
    // The chosen number, kept while offline; gone when Contacts++ no longer lists it.
    final numberGone =
        s.numberId != null && texting.hasValue && !notAllowed && numbers.every((x) => x.id != s.numberId);
    final credit = texting.valueOrNull?.availableCents;
    // 'ask', 'all', the slot ("2") or "number:<id>".
    final value = s.simChoice ?? 'ask';
    return Column(children: [
      Card(
        child: Padding(
          padding: const EdgeInsets.only(top: 12, bottom: 4),
          child: RadioGroup<String>(
            groupValue: value,
            onChanged: (v) => _update(switch (v) {
              'all' => s.withSims(all: true),
              'ask' || null => s.withSims(),
              final other when numberIdOf(other) != null => s.withSims(number: numberIdOf(other)),
              final slot => s.withSims(slot: int.parse(slot)),
            }),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Text('Send texts from', style: Theme.of(context).textTheme.titleSmall),
              ),
              RadioListTile<String>(
                value: 'ask',
                title: Text(n > 1 ? 'Ask each time' : 'This phone\'s SIM'),
                subtitle: Text(
                    n > 1
                        ? 'You choose when you send a campaign. Texts from the web and the API go from the '
                            'phone\'s default SIM, unless a SIM is chosen there.'
                        : 'Texts go from the SIM in the phone.',
                    style: small),
              ),
              if (n > 1)
                for (final sub in subs)
                  RadioListTile<String>(
                    value: '${sub.slotIndex + 1}',
                    title: Text(simName(sub)),
                    subtitle: Text('Every text goes from this SIM, without asking.', style: small),
                  ),
              if (missing)
                RadioListTile<String>(
                  value: '${s.simSlot}',
                  title: Text('SIM ${s.simSlot}'),
                  subtitle: Text('Not in the phone now: texts go from the default SIM until it is back.', style: small),
                ),
              if (n > 0)
                RadioListTile<String>(
                  value: 'all',
                  title: const Text('All SIMs in turn'),
                  subtitle: Text(
                      n > 1
                          ? 'Texts take turns across all $n SIMs, so about $n times as many go out each minute.'
                          : 'Texts take turns across every SIM, so more go out each minute. '
                              'This phone has one SIM now; it starts when you add another.',
                      style: small),
                ),
              for (final number in numbers)
                RadioListTile<String>(
                  value: '$numberChoicePrefix${number.id}',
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
                  value: s.simChoice!,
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
      getNumber,
    ]);
  }

  int _parse(TextEditingController c, int fallback) {
    final v = int.tryParse(c.text.trim());
    return v == null || v < 1 ? fallback : v;
  }

  @override
  Widget build(BuildContext context) {
    final s = _s;
    if (s == null) {
      return Scaffold(
          appBar: AppBar(title: const Text('Send settings')), body: const Center(child: CircularProgressIndicator()));
    }
    final small = Theme.of(context).textTheme.bodySmall;
    // What the whole phone may send: each SIM's limits, times the SIMs taking turns.
    final phone = s.useAllSims ? s.forSims(_simCount ?? 1) : s;
    Widget limit({
      required String title,
      required int value,
      required TextEditingController ctrl,
      required int fallback,
      required SendSettings Function(int) set,
    }) =>
        Card(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(title),
                value: value > 0,
                onChanged: (on) => _update(set(on ? _parse(ctrl, fallback) : 0)),
              ),
              if (value > 0)
                TextField(
                  controller: ctrl,
                  keyboardType: TextInputType.number,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  decoration: const InputDecoration(labelText: 'Messages', isDense: true),
                  onChanged: (_) => _update(set(_parse(ctrl, fallback))),
                ),
            ]),
          ),
        );

    return Scaffold(
      appBar: AppBar(title: const Text('Send settings')),
      body: ListView(padding: pagePadding(context, extra: 24), children: [
        Text(
            'Sending too fast or too much can get a SIM blocked by the carrier. '
            'These settings apply to the next message, including scheduled and background sends.',
            style: small),
        const SizedBox(height: 16),
        Card(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('Delay between messages: ${s.delaySeconds} s', style: Theme.of(context).textTheme.titleSmall),
              Slider(
                value: s.delaySeconds.toDouble(),
                min: SendSettings.minDelay.toDouble(),
                max: SendSettings.maxDelay.toDouble(),
                divisions: SendSettings.maxDelay - SendSettings.minDelay,
                label: '${s.delaySeconds} s',
                onChanged: (v) => _update(s.copyWith(delaySeconds: v.round())),
              ),
            ]),
          ),
        ),
        _simCard(s, small),
        const SizedBox(height: 8),
        limit(
            title: 'Hourly limit',
            value: s.hourlyLimit,
            ctrl: _hourly,
            fallback: SendSettings.defaultHourlyLimit,
            set: (v) => s.copyWith(hourlyLimit: v)),
        limit(
            title: 'Daily limit',
            value: s.dailyLimit,
            ctrl: _daily,
            fallback: SendSettings.defaultDailyLimit,
            set: (v) => s.copyWith(dailyLimit: v)),
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 4, 4, 0),
          child: Text(
            '${s.useAllSims ? 'The delay and limits are for each SIM. ' : ''}'
            'Limits count messages sent in the last 60 minutes and the last 24 hours. '
            'When one is reached, sending pauses and resumes automatically.'
            '${_usage == null ? '' : '\nSent in the last hour: ${_usage!.hour}'
                '${phone.hourlyLimit > 0 ? ' / ${phone.hourlyLimit}' : ''} · last 24 h: ${_usage!.day}'
                '${phone.dailyLimit > 0 ? ' / ${phone.dailyLimit}' : ''}'}',
            style: small,
          ),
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
