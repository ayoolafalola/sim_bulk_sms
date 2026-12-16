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

const currentSchemaVersion = 14; // v4 was never used

/// Opens the app database with foreign keys enforced. Pass a [DatabaseFactory]
/// so tests can use an in-memory sqflite_common_ffi database.
///
/// On Android, sqflite shares one native connection per file across the whole
/// process (the app screen, the send service and push handlers). Code that
/// opens the database only for a moment and then closes it must pass
/// [singleInstance] false: closing the shared connection would close it under
/// the app screen ("Could not load your campaigns") and the send service.
Future<Database> openAppDatabase(DatabaseFactory factory, String path, {bool singleInstance = true}) {
  return factory.openDatabase(
    path,
    options: OpenDatabaseOptions(
      version: currentSchemaVersion,
      singleInstance: singleInstance,
      onConfigure: (db) async {
        await db.execute('PRAGMA foreign_keys = ON');
        // The app screen and the background send service each hold a connection:
        // wait for a lock instead of failing with "database is locked".
        await db.rawQuery('PRAGMA busy_timeout = 5000');
      },
      onCreate: (db, v) async {
        final batch = db.batch();
        for (final s in [...schemaV1, ...schemaV2, ...schemaV3, ...schemaV5, ...schemaV6, ...schemaV7, ...schemaV8, ...schemaV9, ...schemaV10, ...schemaV11, ...schemaV12, ...schemaV13, ...schemaV14]) { batch.execute(s); }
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
      },
    ),
  );
}
