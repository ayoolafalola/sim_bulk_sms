import 'package:sqflite/sqflite.dart';
import 'schema_v1.dart';
import 'schema_v2.dart';
import 'schema_v3.dart';
import 'schema_v5.dart';
import 'schema_v6.dart';
import 'schema_v7.dart';
import 'schema_v8.dart';
import 'schema_v9.dart';
import 'schema_v10.dart';
import 'schema_v11.dart';
import 'schema_v12.dart';
import 'schema_v13.dart';
import 'schema_v14.dart';
import 'schema_v15.dart';

const currentSchemaVersion = 15; // v4 was never used

/// Opens the app database with foreign keys enforced. Pass a [DatabaseFactory]
/// so tests can use an in-memory sqflite_common_ffi database.
///
/// On Android, sqflite shares one native connection per file across the whole
/// process, and the engines using it can hurt each other: opening it again
/// rolls back a change another one is making, closing it closes it for all,
/// and an engine that ends in the middle of a change leaves the rest waiting.
/// So only the app screen uses the shared connection. The send service and
/// push handlers pass [singleInstance] false for one of their own, and close it.
///
/// Android sets the file up while opening it, before busy_timeout applies, and
/// refuses at once when another connection is writing (MESSAGES-MOBILE-2: the
/// app didn't start). So a locked database is tried again for about 5 seconds.
Future<Database> openAppDatabase(DatabaseFactory factory, String path, {bool singleInstance = true}) async {
  for (var tries = 1; ; tries++) {
    try {
      return await _open(factory, path, singleInstance: singleInstance);
    } on DatabaseException catch (error) {
      if (tries >= openTries || !_isLocked(error)) rethrow;
      await Future<void>.delayed(openRetryDelay);
    }
  }
}

const openTries = 20;
const openRetryDelay = Duration(milliseconds: 250);

/// SQLITE_BUSY (5) and SQLITE_LOCKED (6): another connection has it for now.
bool _isLocked(DatabaseException error) {
  final text = '$error';
  return text.contains('database is locked') || text.contains('SQLITE_BUSY') || text.contains('SQLITE_LOCKED');
}

Future<Database> _open(DatabaseFactory factory, String path, {required bool singleInstance}) {
  return factory.openDatabase(
    path,
    options: OpenDatabaseOptions(
      version: currentSchemaVersion,
      singleInstance: singleInstance,
      onConfigure: (db) async {
        await db.execute('PRAGMA foreign_keys = ON');
        // The app screen and the background send service each hold a connection:
        // wait for a lock instead of failing with "database is locked".
        await db.rawQuery('PRAGMA busy_timeout = 15000');
      },
      onCreate: (db, v) async {
        final batch = db.batch();
        for (final s in [...schemaV1, ...schemaV2, ...schemaV3, ...schemaV5, ...schemaV6, ...schemaV7, ...schemaV8, ...schemaV9, ...schemaV10, ...schemaV11, ...schemaV12, ...schemaV13, ...schemaV14, ...schemaV15]) { batch.execute(s); }
        await batch.commit(noResult: true);
      },
      // Each step runs in sqflite's upgrade transaction: all or nothing.
      onUpgrade: (db, from, to) async {
        if (from < 2) {
          for (final s in schemaV2) { await db.execute(s); }
        }
        if (from < 3) {
          for (final s in schemaV3) { await db.execute(s); }
        }
        if (from < 5) {
          for (final s in schemaV5) { await db.execute(s); }
        }
        if (from < 6) {
          for (final s in schemaV6) { await db.execute(s); }
        }
        if (from < 7) {
          for (final s in schemaV7) { await db.execute(s); }
        }
        if (from < 8) {
          for (final s in schemaV8) { await db.execute(s); }
        }
        if (from < 9) {
          for (final s in schemaV9) { await db.execute(s); }
        }
        if (from < 10) {
          for (final s in schemaV10) { await db.execute(s); }
        }
        if (from < 11) {
          for (final s in schemaV11) { await db.execute(s); }
        }
        if (from < 12) {
          for (final s in schemaV12) { await db.execute(s); }
        }
        if (from < 13) {
          for (final s in schemaV13) { await db.execute(s); }
        }
        if (from < 14) {
          for (final s in schemaV14) { await db.execute(s); }
        }
        if (from < 15) {
          for (final s in schemaV15) { await db.execute(s); }
        }
      },
    ),
  );
}
