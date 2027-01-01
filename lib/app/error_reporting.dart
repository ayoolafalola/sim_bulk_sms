import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

import '../platform/contacts_plus/contacts_plus_api.dart';
import 'app_info.dart';

/// Sentry project messages-mobile; set by config/production.json in release builds.
const _dsn = String.fromEnvironment('SENTRY_DSN');

/// Sends crashes to Sentry so they get fixed. Off in debug builds and when
/// no DSN was given.
///
/// Private by design: no person, no request and no breadcrumbs (they could
/// hold numbers or message text), and phone numbers and emails are blanked
/// out of error messages. Lost connections aren't reported: they aren't faults.
Future<void> startErrorReporting() async {
  if (_dsn.isEmpty || kDebugMode) return;
  await SentryFlutter.init((options) {
    options.dsn = _dsn;
    options.environment = 'production';
    options.sendDefaultPii = false;
    options.tracesSampleRate = 0;
    options.maxBreadcrumbs = 0;
    options.beforeSend = privateReport;
  });
}

Future<void>? _background;
final _reported = <String>{};

/// Reports a fault in work done without the app screen: the send service and
/// push handlers. Each runs in an isolate of its own, which
/// [startErrorReporting] on the screen doesn't cover. Starts reporting on the
/// first fault; the same one is sent once per run. Never throws.
Future<void> reportBackgroundFault(String step, Object error, StackTrace stack) async {
  debugPrint('Messages++ background "$step" failed: ${error.runtimeType}');
  if (_dsn.isEmpty || kDebugMode || !worthReporting(error) || !_reported.add('$step ${error.runtimeType}')) return;
  try {
    // The Dart part only: the phone's crash handler is already on.
    await (_background ??= Sentry.init((options) {
      options.dsn = _dsn;
      options.environment = 'production';
      options.release = 'com.comeriver.messages@$appVersion';
      options.sendDefaultPii = false;
      options.maxBreadcrumbs = 0;
      options.beforeSend = privateReport;
    }));
    await Sentry.captureException(error, stackTrace: stack, withScope: (scope) => scope.setTag('background_step', step));
  } catch (_) {/* reporting never stops the work */}
}

/// Errors nobody caught in the send service's isolate.
void reportUncaughtBackgroundFaults() {
  PlatformDispatcher.instance.onError = (error, stack) {
    unawaited(reportBackgroundFault('uncaught', error, stack));
    return true;
  };
}

/// Not a lost connection, nor Contacts++ being away or asking for a sign-in.
@visibleForTesting
bool worthReporting(Object error) {
  if (error is ContactsPlusException) {
    final status = error.statusCode;
    return status != null && status != 401 && status != 429 && status < 500;
  }
  return !isConnectivityError(error);
}

/// The report as sent: null drops it.
@visibleForTesting
SentryEvent? privateReport(SentryEvent event, Hint hint) {
  if (isConnectivityError(event.throwable)) return null;
  event.user = null;
  event.request = null;
  event.breadcrumbs = null;
  // ignore: deprecated_member_use
  event.extra = null;
  for (final exception in event.exceptions ?? const <SentryException>[]) {
    final value = exception.value;
    if (value != null) exception.value = scrubPrivate(value);
  }
  final message = event.message;
  if (message != null) {
    event.message = SentryMessage(scrubPrivate(message.formatted));
  }
  return event;
}

final _email = RegExp(r'[^\s@]+@[^\s@]+\.[a-zA-Z]{2,}');
final _number = RegExp(r'\+?\d[\d\s().-]{6,}\d');

/// What a database error says was being stored: names and message texts.
final _sqlValues = RegExp(r'\bargs \[.*', dotAll: true);

/// [text] with emails, phone numbers and stored values blanked out.
@visibleForTesting
String scrubPrivate(String text) => text
    .replaceAll(_sqlValues, 'args [removed]')
    .replaceAll(_email, '[email]').replaceAll(_number, '[number]');

/// Whether [error] only means the phone lost its connection (no network, a
/// dropped or reset connection, a timeout).
@visibleForTesting
bool isConnectivityError(Object? error) {
  if (error == null) return false;
  // Uncaught errors reach error reporting wrapped in how they were caught.
  if (error is ThrowableMechanism) return isConnectivityError(error.throwable);
  if (error is TimeoutException) return true;
  // By name, so this also builds where dart:io isn't available.
  const names = {
    'SocketException',
    'HandshakeException',
    'TlsException',
    'HttpException',
    'ClientException',
    'WebSocketChannelException',
  };
  if (names.contains(error.runtimeType.toString())) return true;
  final text = '$error';
  return text.contains('Connection reset by peer') ||
      text.contains('Connection closed before full header') ||
      text.contains('No address associated with hostname') ||
      text.contains('Failed host lookup') ||
      text.contains('Network is unreachable') ||
      text.contains('connection timed out') ||
      text.contains('Connection refused') ||
      text.contains('Software caused connection abort');
}
