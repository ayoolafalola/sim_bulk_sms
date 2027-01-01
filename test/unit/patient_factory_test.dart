import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sim_bulk_sms/data/database/app_database.dart';
import 'package:sim_bulk_sms/data/database/patient_factory.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// As on Android, the ffi database does every connection's work on one
/// thread, so these show the same jam.
void main() {
  sqfliteFfiInit();
  late Directory dir;
  late String path;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('patient');
    path = p.join(dir.path, 'sim_bulk_sms.db');
    await (await openAppDatabase(databaseFactoryFfi, path, singleInstance: false)).close();
  });
  tearDown(() => dir.delete(recursive: true));

  Future<void> save(DatabaseExecutor db, String key) =>
      db.insert('app_settings', {'key': key, 'value': '1'}, conflictAlgorithm: ConflictAlgorithm.replace);

  /// One connection makes a change of many steps while others save and read.
  /// Returns the errors, and how long the change took.
  Future<({List<Object> errors, Duration took})> busy(Future<Database> Function() open) async {
    final holder = await open();
    final others = [for (var i = 0; i < 3; i++) await open()];
    final errors = <Object>[];
    final took = Stopwatch()..start();
    final started = <Future<void>>[];
    await holder.transaction((txn) async {
      for (var i = 0; i < 20; i++) {
        await save(txn, 'h$i');
        if (i == 0) {
          for (final (n, db) in others.indexed) {
            started.add(save(db, 'o$n').then((_) {}, onError: (Object e) => errors.add(e)));
            started.add(db.query('app_settings').then((_) {}, onError: (Object e) => errors.add(e)));
          }
        }
      }
    }, exclusive: true);
    took.stop();
    await Future.wait(started);
    for (final db in [holder, ...others]) {
      await db.close();
    }
    return (errors: errors, took: took.elapsed);
  }

  test('waiting inside SQLite jams: the waiters hold up the change they wait for, then fail', () async {
    final r = await busy(() => databaseFactoryFfi.openDatabase(path,
        options: OpenDatabaseOptions(
            singleInstance: false, onConfigure: (db) => db.rawQuery('PRAGMA busy_timeout = 400'))));
    expect(r.errors, isNotEmpty);
    expect(r.errors.every(isDatabaseLocked), isTrue);
    expect(r.took, greaterThan(const Duration(milliseconds: 400)));
  });

  test('the app database waits outside it: the change finishes and every save goes in', () async {
    final r = await busy(() => openAppDatabase(databaseFactoryFfi, path, singleInstance: false));
    expect(r.errors, isEmpty);
    final db = await openAppDatabase(databaseFactoryFfi, path, singleInstance: false);
    addTearDown(db.close);
    final n = await db.rawQuery("SELECT COUNT(*) AS n FROM app_settings WHERE key GLOB 'h*' OR key GLOB 'o[0-9]'");
    expect(n.single['n'], 23);
  });

  test('other errors come at once, as database errors', () async {
    final db = await openAppDatabase(databaseFactoryFfi, path, singleInstance: false);
    addTearDown(db.close);
    await expectLater(db.query('no_such_table'), throwsA(isA<DatabaseException>()));
  });
}
