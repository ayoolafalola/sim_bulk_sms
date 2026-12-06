import 'package:flutter_test/flutter_test.dart';
import 'package:sim_bulk_sms/features/common/linkified_text.dart';

void main() {
  List<(LinkKind, String)> found(String s) => [for (final l in findLinks(s)) (l.kind, l.text)];

  test('finds links, emails and numbers in order', () {
    expect(found('Visit https://comeriver.com/events, mail ada@example.com or call +234 803 123 4567.'), [
      (LinkKind.url, 'https://comeriver.com/events'),
      (LinkKind.email, 'ada@example.com'),
      (LinkKind.phone, '+234 803 123 4567'),
    ]);
  });

  test('bare domains and www links open as https; trailing punctuation is left out', () {
    final links = findLinks('Try www.example.org! Or (see example.com/a).');
    expect([for (final l in links) l.text], ['www.example.org', 'example.com/a']);
    expect(links.first.uri.toString(), 'https://www.example.org');
  });

  test('dates, short codes and amounts are not numbers', () {
    expect(found('Your code is 482913. Meeting on 2026-12-06, pay 5000 by 12/06/2026.'), isEmpty);
  });

  test('a phone link dials digits only', () {
    final l = findLinks('Call 0803-123-4567').single;
    expect(l.uri.toString(), 'tel:08031234567');
  });
}
