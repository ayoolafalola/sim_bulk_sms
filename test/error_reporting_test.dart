import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:sim_bulk_sms/app/error_reporting.dart';

void main() {
  test('blanks out phone numbers and emails', () {
    expect(scrubPrivate('Send to +234 805 444 9535 failed for ada@example.com'),
        'Send to [number] failed for [email]');
    expect(scrubPrivate('index 3 out of range'), 'index 3 out of range');
  });

  test('reports carry no person, breadcrumbs or private text', () {
    final event = SentryEvent(
      user: SentryUser(id: '1', email: 'ada@example.com'),
      breadcrumbs: [Breadcrumb(message: 'typed 08054449535')],
      exceptions: [SentryException(type: 'StateError', value: 'No reply from 08054449535')],
    );
    final sent = privateReport(event, Hint())!;
    expect(sent.user, isNull);
    expect(sent.breadcrumbs, isNull);
    expect(sent.exceptions!.single.value, 'No reply from [number]');
  });

  test('lost connections are not reported', () {
    expect(privateReport(SentryEvent(throwable: const SocketException('down')), Hint()), isNull);
    expect(privateReport(SentryEvent(throwable: TimeoutException('slow')), Hint()), isNull);
    expect(privateReport(SentryEvent(throwable: StateError('bug')), Hint()), isNotNull);
  });
}
