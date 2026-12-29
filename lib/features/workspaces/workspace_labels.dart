import 'package:flutter/material.dart';

import '../common/ui.dart';

/// What a role may do, in a few words.
String accessLabel(String access) => switch (access) {
      'admin' => 'Admin',
      'communications' => 'Communications',
      'membership' => 'Membership',
      'lead' => 'Unit lead',
      _ => access,
    };

/// How a person is reached, as the server says: a member's notice choice,
/// or "sms" / "email" for people on the list. Never their number.
String? reachLabel(String? channel) => switch (channel) {
      'app_then_text' => 'App, text if missed',
      'app_only' => 'App only',
      'always_text' => 'Always texted',
      'email_too' => 'Email too',
      'sms' => 'By text',
      'email' => 'By email',
      _ => null,
    };

/// A server time ("2026-12-16 13:00:00", UTC with no zone written, or an
/// ISO time with one), in this phone's time.
DateTime? serverTime(Object? value) {
  final raw = '${value ?? ''}'.trim();
  if (raw.isEmpty || raw == 'null') return null;
  final iso = raw.contains('T') ? raw : raw.replaceFirst(' ', 'T');
  final zoned = RegExp(r'(Z|[+-]\d\d:?\d\d)$').hasMatch(iso) ? iso : '${iso}Z';
  return DateTime.tryParse(zoned)?.toLocal();
}

/// Who a conversation is with: the name, else the number (sent only when
/// there is no name), else a plain word.
String threadTitle(Map<String, dynamic>? t) {
  for (final k in ['name', 'phone']) {
    final v = '${t?[k] ?? ''}'.trim();
    if (v.isNotEmpty && v != 'null') return v;
  }
  return 'Conversation';
}

/// A campaign's state, from its plan and its latest run.
(String, Tone) planStatus(Map<String, dynamic> plan, Map<String, dynamic>? status) {
  if (plan['awaiting_approval'] == true) return ('Waiting for approval', Tone.warn);
  if (status?['status'] == 'sending') return ('Sending', Tone.warn);
  if (status?['status'] == 'paused') return ('Paused', Tone.warn);
  if (plan['schedule'] is Map) return plan['enabled'] == true ? ('Scheduled', Tone.info) : ('Off', Tone.neutral);
  if (status?['status'] == 'done') {
    final failed = (status?['failed'] as num?)?.toInt() ?? 0;
    return failed > 0 ? ('Sent, $failed failed', Tone.danger) : ('Sent', Tone.success);
  }
  return ('Draft', Tone.neutral);
}

/// A template's message (the web may call it "template" or "text").
String templateBody(Map<String, dynamic> data) => '${data['body'] ?? data['template'] ?? data['text'] ?? ''}';

IconData activityIcon(String kind) => switch (kind) {
      'campaign_plan' => Icons.campaign_outlined,
      'group' => Icons.group_outlined,
      'template' => Icons.text_snippet_outlined,
      'conversation' => Icons.chat_bubble_outline,
      _ => Icons.settings_outlined,
    };

/// "Ada sent the campaign Sunday reminder".
String activityText(Map<String, dynamic> r) {
  final what = switch ('${r['kind']}') {
    'campaign_plan' => 'the campaign',
    'group' => 'the group',
    'template' => 'the template',
    'conversation' => 'a reply to',
    'setting' => 'the settings',
    _ => '',
  };
  final action = switch ('${r['action']}') {
    'created' => 'created',
    'edited' => 'changed',
    'deleted' => 'deleted',
    'sent' => 'sent',
    'approved' => 'approved',
    'replied' => 'sent',
    final a => a,
  };
  final name = '${r['name'] ?? ''}'.trim();
  return [r['by'] ?? 'Someone', action, what, if (name.isNotEmpty && r['kind'] != 'setting') name].join(' ');
}

/// [template] with an example member's name filled in, to count its length.
String sampleText(String template, String organization) => template
    .replaceAll('{first_name}', 'Ada')
    .replaceAll('{name}', 'Ada Okafor')
    .replaceAll('{organization}', organization)
    .trim();

/// {first_name}, {name}, {organization}: tapping one puts it where the cursor is.
class PlaceholderChips extends StatelessWidget {
  const PlaceholderChips({super.key, required this.controller, this.onChanged});
  final TextEditingController controller;
  final VoidCallback? onChanged;

  static const placeholders = {'{first_name}': 'First name', '{name}': 'Full name', '{organization}': 'Organisation'};

  void _insert(String token) {
    final text = controller.text;
    final sel = controller.selection;
    final start = sel.isValid ? sel.start : text.length;
    final end = sel.isValid ? sel.end : text.length;
    controller.value = TextEditingValue(
      text: text.replaceRange(start, end, token),
      selection: TextSelection.collapsed(offset: start + token.length),
    );
    onChanged?.call();
  }

  @override
  Widget build(BuildContext context) => Wrap(spacing: 8, runSpacing: 4, children: [
        for (final e in placeholders.entries)
          ActionChip(avatar: const Icon(Icons.add, size: 16), label: Text(e.value), onPressed: () => _insert(e.key)),
      ]);
}
