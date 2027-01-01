import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';

import 'background_host.dart';

/// Told of a fault in background work: which [step], and what went wrong.
typedef FaultReporter = Future<void> Function(String step, Object error, StackTrace stack);

/// A step of background work that gave no answer in time. Not a
/// TimeoutException: those mean a lost connection and aren't reported.
class StepTimedOut implements Exception {
  const StepTimedOut(this.step, this.limit);
  final String step;
  final Duration limit;
  @override
  String toString() => 'Background step "$step" took longer than ${limit.inSeconds} s';
}

extension StepLimit<T> on Future<T> {
  /// Gives up waiting after [limit]. The step itself may still finish later.
  Future<T> within(Duration limit, String step) =>
      timeout(limit, onTimeout: () => throw StepTimedOut(step, limit));
}

/// Runs the send service's Dart side from opening the database to closing it.
///
/// A fault (the database busy or refusing) is tried again a few times here,
/// with the service's jobs still waiting. If it lasts, the service is told
/// ([BackgroundHost.failed]), so it stops and starts again later. Only
/// [BackgroundHost.finish] can't do that: it refuses while a job waits, which
/// left the service on "Preparing to send…" with nobody working.
Future<void> runBackground({
  required BackgroundHost host,
  required Future<Database> Function() open,
  required Future<void> Function(Database db) work,
  FaultReporter? onFault,
  int tries = 3,
  Duration retryAfter = const Duration(seconds: 5),
  Duration openLimit = const Duration(seconds: 60),
  Duration closeLimit = const Duration(seconds: 5),
}) async {
  for (var n = 1; ; n++) {
    Database? db;
    try {
      db = await _openWithin(open, openLimit);
      await work(db);
      await _close(db, closeLimit);
      await host.stopped();
      return;
    } catch (e, st) {
      debugPrint('Background sending failed (try $n of $tries): ${e.runtimeType}');
      await _close(db, closeLimit);
      try {
        await onFault?.call(n < tries ? 'start' : 'start (gave up)', e, st).timeout(closeLimit);
      } catch (_) {/* reporting never stops sending */}
      if (n >= tries) {
        await host.failed();
        return;
      }
      await Future<void>.delayed(retryAfter);
    }
  }
}

Future<Database> _openWithin(Future<Database> Function() open, Duration limit) async {
  final opening = open();
  try {
    return await opening.within(limit, 'open database');
  } on StepTimedOut {
    // Opened after all, too late: not left open.
    unawaited(opening.then((db) => db.close(), onError: (_) {}));
    rethrow;
  }
}

/// Waits for what the database is still doing, so a change isn't cut off.
Future<void> _close(Database? db, Duration limit) async {
  try {
    await db?.close().timeout(limit);
  } catch (_) {/* the connection goes with the process */}
}
