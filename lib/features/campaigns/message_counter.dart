import 'package:flutter/material.dart';
import '../../core/sms/sms_segment_estimator.dart';
import '../../domain/models/channels.dart';
import '../../domain/models/pro.dart';
import '../../domain/services/campaign_planner.dart';

/// The message to count: the longest real message once recipients are known
/// (placeholders filled in), otherwise the template text itself.
/// With a [signature], it is counted too (it's added to every campaign text).
({String text, String? forName}) messageToCount(String template, SnapshotPlan? plan, {String? signature}) {
  final texts = plan?.recipients.where((r) => r.channel == MessageChannel.sms).toList() ?? const [];
  if (texts.isEmpty) return (text: withSignature(template, signature), forName: null);
  SnapshotRecipient longest = texts.first;
  var best = SmsSegmentEstimator.estimate(withSignature(longest.renderedMessage, signature));
  for (final r in texts.skip(1)) {
    final e = SmsSegmentEstimator.estimate(withSignature(r.renderedMessage, signature));
    if (e.segments > best.segments || (e.segments == best.segments && e.units > best.units)) {
      longest = r;
      best = e;
    }
  }
  return (text: withSignature(longest.renderedMessage, signature), forName: texts.length > 1 ? longest.name : null);
}

/// Puts [plain] in [controller], keeping the cursor where it was.
void replaceKeepingCursor(TextEditingController controller, String plain) {
  final cursor = controller.selection;
  controller.value = TextEditingValue(
    text: plain,
    selection: TextSelection.collapsed(offset: cursor.isValid ? cursor.end.clamp(0, plain.length) : plain.length),
  );
}

String _specialLabel(String c) => c == '\u00A0' || c == '\u202F' ? 'non-breaking space' : c;

/// Live "112 characters · 1 SMS" under the message box, with a warning and a
/// one-tap fix when special characters force the shorter Unicode SMS.
class MessageCounter extends StatelessWidget {
  const MessageCounter({super.key, required this.template, this.plan, this.onUsePlain, this.signature, this.sample});
  final String template;
  /// [template] with example names filled in, counted (as "About") while the
  /// real recipients aren't known.
  final String? sample;
  final SnapshotPlan? plan;
  /// The campaign signature, counted in (null = none).
  final String? signature;
  /// Called with the template rewritten using plain look-alike characters.
  final ValueChanged<String>? onUsePlain;

  @override
  Widget build(BuildContext context) {
    if (template.trim().isEmpty) return const SizedBox.shrink();
    final m = messageToCount(plan == null ? sample ?? template : template, plan, signature: signature);
    final about = plan == null && sample != null && sample != template.trim();
    final e = SmsSegmentEstimator.estimate(m.text);
    final left = e.perSegmentLimit * e.segments - e.units;
    final scheme = Theme.of(context).colorScheme;
    final small = Theme.of(context).textTheme.bodySmall;
    final special = e.encoding == SmsEncoding.ucs2 ? SmsSegmentEstimator.nonGsmCharacters(m.text) : const <String>[];
    final plain = SmsSegmentEstimator.toPlainCharacters(template);
    final fixable = special.isNotEmpty && plain != template;

    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(
          [
            if (m.forName != null) 'Longest message (${m.forName}):',
            '${about ? 'About ' : ''}${e.units} characters · ${e.segments} SMS',
            if (e.segments > 0) '$left left in this SMS',
            if (signature != null) 'signature included',
          ].join(' · ').replaceFirst(': ·', ':'),
          style: small,
        ),
        if (special.isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(
            'Special characters (${special.map(_specialLabel).join(' ')}) '
            'limit each SMS to 70 characters instead of 160.',
            style: small?.copyWith(color: scheme.tertiary),
          ),
          if (fixable && onUsePlain != null)
            TextButton.icon(
              style: TextButton.styleFrom(padding: EdgeInsets.zero, visualDensity: VisualDensity.compact),
              onPressed: () => onUsePlain!(plain),
              icon: const Icon(Icons.auto_fix_high, size: 18),
              label: const Text('Use plain characters'),
            ),
        ],
      ]),
    );
  }
}

/// The short line under a reply box, once something is typed:
/// "45 characters · 1 SMS · 115 left", or for several people
/// "172 characters · 2 SMS each · 5 people = 10 SMS". An estimate: the phone
/// does the real split when sending.
class ReplyCounter extends StatelessWidget {
  const ReplyCounter({super.key, required this.controller, this.people = 1, this.maxLength});
  final TextEditingController controller;

  /// How many people each get their own text.
  final int people;

  /// The box's own limit, mentioned when it's near.
  final int? maxLength;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<TextEditingValue>(
        valueListenable: controller,
        builder: (context, value, _) {
          final text = value.text.trim(); // sent without the spaces around it
          if (text.isEmpty) return const SizedBox.shrink();
          final e = SmsSegmentEstimator.estimate(text);
          final left = e.perSegmentLimit * e.segments - e.units;
          final special =
              e.encoding == SmsEncoding.ucs2 ? SmsSegmentEstimator.nonGsmCharacters(text) : const <String>[];
          final plain = SmsSegmentEstimator.toPlainCharacters(value.text);
          final scheme = Theme.of(context).colorScheme;
          final small = Theme.of(context).textTheme.bodySmall;
          final max = maxLength;
          final typed = value.text.characters.length;
          return Padding(
            padding: const EdgeInsets.only(top: 4, left: 12, right: 12),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(
                [
                  '${e.units} ${e.units == 1 ? 'character' : 'characters'}',
                  if (people > 1) ...[
                    '${e.segments} SMS each',
                    '$people people = ${e.segments * people} SMS',
                  ] else ...[
                    '${e.segments} SMS',
                    '$left left',
                  ],
                ].join(' · '),
                style: small,
              ),
              if (max != null && typed >= max * 0.9)
                Text('$typed of $max characters allowed', style: small?.copyWith(color: scheme.error)),
              if (special.isNotEmpty)
                Wrap(spacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
                  Text(
                    '${special.take(3).map(_specialLabel).join(' ')}${special.length > 3 ? ' …' : ''} '
                    '${special.length == 1 ? 'makes' : 'make'} this ${e.perSegmentLimit} per SMS',
                    style: small?.copyWith(color: scheme.tertiary),
                  ),
                  if (plain != value.text)
                    TextButton(
                      style: TextButton.styleFrom(padding: EdgeInsets.zero, visualDensity: VisualDensity.compact),
                      onPressed: () => replaceKeepingCursor(controller, plain),
                      child: const Text('Use plain characters'),
                    ),
                ]),
            ]),
          );
        },
      );
}
