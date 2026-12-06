import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:go_router/go_router.dart';
import 'package:url_launcher/url_launcher.dart';

enum LinkKind { url, email, phone }

/// A link, email address or phone number found in a message.
class TextLink {
  const TextLink(this.kind, this.start, this.end, this.text);
  final LinkKind kind;
  final int start, end;
  final String text;

  /// What opening it launches: the web page, a new email, or a call.
  Uri get uri => switch (kind) {
        LinkKind.url =>
          Uri.parse(RegExp(r'^[a-z][a-z0-9+.-]*://', caseSensitive: false).hasMatch(text) ? text : 'https://$text'),
        LinkKind.email => Uri(scheme: 'mailto', path: text),
        LinkKind.phone => Uri(scheme: 'tel', path: phoneDigits),
      };

  /// The number as dialled: digits and a leading +.
  String get phoneDigits => text.replaceAll(RegExp(r'[^\d+]'), '');
}

const _tlds = 'com|org|net|ng|io|co|app|dev|me|info|biz|edu|gov|uk|us|ca|gh|ke|za|tv|ly|link|site|online|store|shop';
final _pattern = RegExp(
  // Emails first, so "ada@example.com" isn't read as a web address.
  r'(?<email>[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,})'
  r'|(?<url>(?:https?://|www\.)[^\s<>"]+'
  r'|\b[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.(?:'
  '$_tlds'
  r')\b(?:/[^\s<>"]*)?)'
  r'|(?<phone>(?:\+|\b)\d[\d ().-]{5,}\d\b)',
  caseSensitive: false,
);

/// Finds web links, email addresses and phone numbers (7 to 15 digits; dates
/// like 2026-12-06 and short codes are left alone), in order.
List<TextLink> findLinks(String text) {
  final out = <TextLink>[];
  for (final m in _pattern.allMatches(text)) {
    if (m.namedGroup('email') != null) {
      out.add(TextLink(LinkKind.email, m.start, m.end, m[0]!));
    } else if (m.namedGroup('url') != null) {
      // Trailing punctuation ends the sentence, not the link.
      var s = m[0]!;
      while (s.isNotEmpty && '.,;:!?\'"'.contains(s[s.length - 1]) ||
          s.endsWith(')') && '('.allMatches(s).length < ')'.allMatches(s).length) {
        s = s.substring(0, s.length - 1);
      }
      if (s.isNotEmpty) out.add(TextLink(LinkKind.url, m.start, m.start + s.length, s));
    } else {
      final s = m[0]!;
      final digits = s.replaceAll(RegExp(r'\D'), '').length;
      if (digits < 7 || digits > 15) continue;
      if (RegExp(r'^\d{4}[-./]\d{1,2}[-./]\d{1,2}$|^\d{1,2}[-./]\d{1,2}[-./]\d{2,4}$').hasMatch(s.trim())) continue;
      out.add(TextLink(LinkKind.phone, m.start, m.end, s));
    }
  }
  return out;
}

/// Message text whose links, emails and numbers are highlighted and tappable:
/// a link opens in the browser, an email starts a new email, a number offers
/// Call, Text and Copy. Long-pressing elsewhere still reaches the bubble.
class LinkifiedText extends StatefulWidget {
  const LinkifiedText(this.text, {super.key, this.style, this.linkColor});
  final String text;
  final TextStyle? style;

  /// Defaults to the theme's primary colour; pass the bubble's text colour on
  /// a coloured bubble (links are always underlined, so they still stand out).
  final Color? linkColor;

  @override
  State<LinkifiedText> createState() => _LinkifiedTextState();
}

class _LinkifiedTextState extends State<LinkifiedText> {
  final _recognizers = <TapGestureRecognizer>[];

  void _clear() {
    for (final r in _recognizers) {
      r.dispose();
    }
    _recognizers.clear();
  }

  @override
  void dispose() {
    _clear();
    super.dispose();
  }

  Future<void> _open(TextLink link) async {
    if (link.kind == LinkKind.phone) return _phoneActions(link);
    final ok = await launchUrl(link.uri, mode: LaunchMode.externalApplication).catchError((_) => false);
    if (!ok && mounted) _snack(link.kind == LinkKind.url ? 'No app can open this link.' : 'No email app is set up.');
  }

  void _snack(String m) => ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(m)));

  Future<void> _phoneActions(TextLink link) async {
    final number = link.phoneDigits;
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(title: Text(link.text.trim(), style: Theme.of(ctx).textTheme.titleMedium)),
          const Divider(height: 1),
          ListTile(
              leading: const Icon(Icons.call_outlined),
              title: const Text('Call'),
              onTap: () => Navigator.pop(ctx, 'call')),
          ListTile(
              leading: const Icon(Icons.sms_outlined),
              title: const Text('Send a text'),
              onTap: () => Navigator.pop(ctx, 'text')),
          ListTile(
              leading: const Icon(Icons.copy),
              title: const Text('Copy number'),
              onTap: () => Navigator.pop(ctx, 'copy')),
        ]),
      ),
    );
    if (!mounted) return;
    switch (action) {
      case 'call':
        final ok = await launchUrl(link.uri).catchError((_) => false);
        if (!ok && mounted) _snack('Calls can\'t be made from this device.');
      case 'text':
        GoRouter.maybeOf(context)?.push(Uri(path: '/messages/compose', queryParameters: {'to': number}).toString());
      case 'copy':
        await Clipboard.setData(ClipboardData(text: number));
        if (mounted) _snack('Copied');
    }
  }

  @override
  Widget build(BuildContext context) {
    _clear();
    final text = widget.text;
    final links = findLinks(text);
    if (links.isEmpty) return Text(text, style: widget.style);
    final color = widget.linkColor ?? Theme.of(context).colorScheme.primary;
    final linkStyle = TextStyle(
        color: color, decoration: TextDecoration.underline, decorationColor: color, fontWeight: FontWeight.w600);
    final spans = <InlineSpan>[];
    var at = 0;
    for (final l in links) {
      if (l.start > at) spans.add(TextSpan(text: text.substring(at, l.start)));
      final r = TapGestureRecognizer()..onTap = () => _open(l);
      _recognizers.add(r);
      spans.add(TextSpan(text: l.text, style: linkStyle, recognizer: r, semanticsLabel: l.text));
      at = l.end;
    }
    if (at < text.length) spans.add(TextSpan(text: text.substring(at)));
    return Text.rich(TextSpan(style: widget.style, children: spans));
  }
}
