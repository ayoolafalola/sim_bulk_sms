import 'dart:async';

import 'package:sqflite/sqflite.dart';
// The one place every database call passes through.
// ignore: implementation_imports
import 'package:sqflite/src/sqflite_import.dart';

/// How long one call keeps trying while another connection has the database.
const busyLimit = Duration(seconds: 30);

/// SQLITE_BUSY (5) and SQLITE_LOCKED (6): another connection has it for now.
bool isDatabaseLocked(Object error) {
  if (error is! DatabaseException) return false;
  final text = '$error';
  return text.contains('database is locked') || text.contains('SQLITE_BUSY') || text.contains('SQLITE_LOCKED');
}

final _patient = Expando<DatabaseFactory>();

/// [factory], waiting for a busy database here instead of inside SQLite.
///
/// On Android every connection of the process shares one thread, and a
/// transaction locks the whole file. With a long `busy_timeout`, a connection
/// that waits holds that thread, so the one it waits for can't do its next
/// step: both stand still, and with several waiting it went on for over half
/// an hour (MESSAGES-MOBILE-3 and -4). Trying again from here leaves the
/// thread free in between.
DatabaseFactory patientFactory(DatabaseFactory factory, {Duration limit = busyLimit}) {
  if (factory is! SqfliteDatabaseFactory) return factory; // a stand-in, in tests
  return _patient[factory] ??= buildDatabaseFactory(
    invokeMethod: (method, [arguments]) => _patiently(
        () => factory.wrapDatabaseException<dynamic>(() => factory.invokeMethod<dynamic>(method, arguments)),
        // Opening has its own tries; part of a batch may already be done.
        once: method == 'openDatabase' || method == 'batch',
        limit: limit),
  );
}

/// A refused call has changed nothing, so it can be made again.
Future<dynamic> _patiently(Future<dynamic> Function() call, {required bool once, required Duration limit}) async {
  final waited = Stopwatch()..start();
  for (var wait = 20; ; wait = (wait * 2).clamp(20, 250)) {
    try {
      return await call();
    } catch (error) {
      if (once || !isDatabaseLocked(error) || waited.elapsed >= limit) rethrow;
    }
    await Future<void>.delayed(Duration(milliseconds: wait));
  }
}
