import 'package:flutter_test/flutter_test.dart';
import 'package:sim_bulk_sms/data/database/app_database.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Refused implements DatabaseException {
  _Refused(this.message);
  final String message;
  @override
  String toString() => 'DatabaseException($message)';
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Refuses to open the database [times] times, then opens a real one.
class _Factory implements DatabaseFactory {
  _Factory(this.message, {required this.times});
  final String message;
  final int times;
  int asked = 0;
  @override
  Future<Database> openDatabase(String path, {OpenDatabaseOptions? options}) async {
    if (++asked <= times) throw _Refused(message);
    return databaseFactoryFfi.openDatabase(path, options: options);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _locked = 'database is locked (code 5 SQLITE_BUSY[5]): , while compiling: PRAGMA journal_mode';

void main() {
  sqfliteFfiInit();

  test('a database locked by the background sender is opened once it is free', () async {
    final factory = _Factory(_locked, times: 2);
    final db = await openAppDatabase(factory, inMemoryDatabasePath, singleInstance: false);
    addTearDown(db.close);
    expect(factory.asked, 3);
    expect(await db.getVersion(), currentSchemaVersion);
  });

  test('a database that stays locked is given up on', () async {
    final factory = _Factory(_locked, times: 1000);
    await expectLater(openAppDatabase(factory, inMemoryDatabasePath), throwsA(isA<DatabaseException>()));
    expect(factory.asked, openTries);
  });

  test('any other fault is not tried again', () async {
    final factory = _Factory('file is not a database (code 26)', times: 1000);
    await expectLater(openAppDatabase(factory, inMemoryDatabasePath), throwsA(isA<DatabaseException>()));
    expect(factory.asked, 1);
  });
}
