import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sim_bulk_sms/features/campaigns/message_counter.dart';

void main() {
  Future<String?> show(WidgetTester t, String text) async {
    String? fixed;
    await t.pumpWidget(MaterialApp(
        home: Scaffold(body: MessageCounter(template: text, onUsePlain: (v) => fixed = v))));
    if (find.text('Use plain characters').evaluate().isNotEmpty) {
      await t.tap(find.text('Use plain characters'));
    }
    return fixed;
  }

  testWidgets('plain message: characters, SMS count, room left', (t) async {
    expect(await show(t, 'Hello church family'), isNull);
    expect(find.text('19 characters · 1 SMS · 141 left in this SMS'), findsOneWidget);
    expect(find.textContaining('Special characters'), findsNothing);
  });

  testWidgets('smart quotes: warns, names them, and offers the fix', (t) async {
    final fixed = await show(t, 'It’s “Sunday”');
    expect(find.text('13 characters · 1 SMS · 57 left in this SMS'), findsOneWidget);
    expect(find.textContaining('Special characters (’ “ ”)'), findsOneWidget);
    expect(fixed, 'It\'s "Sunday"');
  });

  testWidgets('emoji only: warns but there is nothing to fix', (t) async {
    expect(await show(t, 'Happy Sunday 🎉'), isNull);
    expect(find.textContaining('Special characters (🎉)'), findsOneWidget);
    expect(find.text('Use plain characters'), findsNothing);
  });

  testWidgets('long message shows two SMS', (t) async {
    await show(t, 'a' * 161);
    expect(find.text('161 characters · 2 SMS · 145 left in this SMS'), findsOneWidget);
  });

  testWidgets('example names filled in: the count says About, signature included', (t) async {
    await t.pumpWidget(const MaterialApp(
        home: Scaffold(body: MessageCounter(template: 'Hi {first_name}', sample: 'Hi Ada', signature: 'Grace'))));
    expect(find.text('About 12 characters · 1 SMS · 148 left in this SMS · signature included'), findsOneWidget);
  });

  group('reply counter', () {
    Future<TextEditingController> reply(WidgetTester t, String text, {int people = 1, int? maxLength}) async {
      final c = TextEditingController(text: text);
      addTearDown(c.dispose);
      await t.pumpWidget(MaterialApp(
          home: Scaffold(body: ReplyCounter(controller: c, people: people, maxLength: maxLength))));
      return c;
    }

    testWidgets('appears while typing and goes when the box is cleared', (t) async {
      final c = await reply(t, '');
      expect(find.byType(Text), findsNothing);
      c.text = 'a' * 45;
      await t.pump();
      expect(find.text('45 characters · 1 SMS · 115 left'), findsOneWidget);
      c.text = 'a' * 172;
      await t.pump();
      expect(find.text('172 characters · 2 SMS · 134 left'), findsOneWidget);
      c.clear();
      await t.pump();
      expect(find.byType(Text), findsNothing);
    });

    testWidgets('several people: each and in all', (t) async {
      await reply(t, 'a' * 172, people: 5);
      expect(find.text('172 characters · 2 SMS each · 5 people = 10 SMS'), findsOneWidget);
    });

    testWidgets('curly quotes: says why, and one tap fixes the box', (t) async {
      final c = await reply(t, 'It’s here');
      expect(find.text('’ makes this 70 per SMS'), findsOneWidget);
      await t.tap(find.text('Use plain characters'));
      await t.pump();
      expect(c.text, "It's here");
      expect(find.text('9 characters · 1 SMS · 151 left'), findsOneWidget);
    });

    testWidgets('emoji: says why, nothing to fix', (t) async {
      await reply(t, 'Hi 🎉');
      expect(find.text('🎉 makes this 70 per SMS'), findsOneWidget);
      expect(find.text('Use plain characters'), findsNothing);
    });

    testWidgets('near the box\'s limit it says so', (t) async {
      final c = await reply(t, 'a' * 899, maxLength: 1000);
      expect(find.textContaining('allowed'), findsNothing);
      c.text = 'a' * 950;
      await t.pump();
      expect(find.text('950 of 1000 characters allowed'), findsOneWidget);
    });
  });
}
