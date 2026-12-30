import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart' show getDatabasesPath;

/// One renewal of the Contacts++ sign-in at a time across the whole app.
///
/// The screen, the background send service and the push handler each run in
/// their own isolate and share nothing but storage, so a file marks whose turn
/// it is. (An operating-system file lock wouldn't do: they are one process,
/// which it doesn't lock against itself.)
class RenewalLock {
  RenewalLock({Future<String> Function()? directory, this.staleAfter = const Duration(seconds: 50)})
      : _directory = directory ?? getDatabasesPath;

  final Future<String> Function() _directory;

  /// Longer than a renewal can take (its request gives up after 40 seconds):
  /// a mark this old belongs to a part of the app that was stopped.
  final Duration staleAfter;

  static const _checkEvery = Duration(milliseconds: 100);

  /// Runs [body] when it is this caller's turn. Where the mark can't be kept
  /// (no storage folder, a full disk) it runs at once: the server copes with
  /// two renewals at the same moment.
  Future<T> run<T>(Future<T> Function() body) async {
    final mark = await _take();
    try {
      return await body();
    } finally {
      try {
        await mark?.delete();
      } catch (_) {/* taken over as stale */}
    }
  }

  Future<File?> _take() async {
    final File file;
    try {
      file = File(p.join(await _directory(), 'contacts_plus_renewal.lock'));
      await file.parent.create(recursive: true);
    } catch (_) {
      return null;
    }
    final giveUp = DateTime.now().add(staleAfter);
    while (true) {
      try {
        return await file.create(exclusive: true);
      } on FileSystemException {
        final since = await _markedAt(file);
        final now = DateTime.now();
        if (since != null && now.difference(since).abs() > staleAfter) {
          try {
            await file.delete();
          } catch (_) {/* someone else did */}
        } else if (now.isAfter(giveUp)) {
          return null;
        }
        await Future<void>.delayed(_checkEvery);
      }
    }
  }

  static Future<DateTime?> _markedAt(File file) async {
    try {
      return await file.lastModified();
    } catch (_) {
      return null; // just released
    }
  }
}
