import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:sim_bulk_sms/app/error_reporting.dart';
import 'package:sim_bulk_sms/background/background_runner.dart';
import 'package:sim_bulk_sms/platform/contacts_plus/contacts_plus_api.dart';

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

  test('what a database error was storing is not sent', () {
    expect(scrubPrivate("DatabaseException(database is locked (code 5)) sql 'INSERT INTO t (a) VALUES (?)' args [Ada, Dear Ada,\nhello]"),
        "DatabaseException(database is locked (code 5)) sql 'INSERT INTO t (a) VALUES (?)' args [removed]");
  });

  test('background: a stuck step and a refused request are reported, being offline or signed out is not', () {
    expect(worthReporting(const StepTimedOut('replies', Duration(seconds: 30))), isTrue);
    expect(privateReport(SentryEvent(throwable: const StepTimedOut('replies', Duration(seconds: 30))), Hint()), isNotNull);
    expect(worthReporting(const ContactsPlusException('bad', statusCode: 422)), isTrue);
    expect(worthReporting(const ContactsPlusException('offline')), isFalse);
    expect(worthReporting(const ContactsPlusException('signed out', statusCode: 401)), isFalse);
    expect(worthReporting(const ContactsPlusException('down', statusCode: 503)), isFalse);
    expect(worthReporting(const SocketException('down')), isFalse);
  });
}
