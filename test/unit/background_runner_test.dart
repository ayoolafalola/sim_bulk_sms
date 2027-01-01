import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sim_bulk_sms/background/background_host.dart';
import 'package:sim_bulk_sms/background/background_runner.dart';
import 'package:sim_bulk_sms/data/database/app_database.dart';
import 'package:sim_bulk_sms/data/database/own_database.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Host implements BackgroundHost {
  final calls = <String>[];
  @override
  Future<void> stopped() async => calls.add('stopped');
  @override
  Future<void> failed() async => calls.add('failed');
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  sqfliteFfiInit();
  late _Host host;
  late List<String> faults;
  late Directory dir;
  late String path;

  setUp(() async {
    host = _Host();
    faults = [];
    dir = await Directory.systemTemp.createTemp('runner');
    path = p.join(dir.path, 'sim_bulk_sms.db');
  });
  tearDown(() => dir.delete(recursive: true));

  Future<Database> own() => openOwnDatabase(factory: databaseFactoryFfi, path: path);
  Future<void> run({required Future<Database> Function() open, required Future<void> Function(Database) work, Duration openLimit = const Duration(seconds: 30)}) =>
      runBackground(
          host: host,
          open: open,
          work: work,
          onFault: (step, e, _) async => faults.add('$step: ${e.runtimeType}'),
          retryAfter: Duration.zero,
          openLimit: openLimit);

  Future<void> set(DatabaseExecutor db, String key) => db.insert('app_settings', {'key': key, 'value': '1'});
  Future<List<Object?>> keys(Database db) async =>
      [for (final r in await db.query('app_settings', where: "key LIKE 't_%'", orderBy: 'key')) r['key']];

  test('the database is closed before the service is told it may stop', () async {
    Database? used;
    await run(open: own, work: (db) async => used = db);
    expect(used!.isOpen, isFalse);
    expect(host.calls, ['stopped']);
    expect(faults, isEmpty);
  });

  test('a fault while starting is tried again with the jobs still waiting', () async {
    var works = 0;
    await run(open: own, work: (_) async => ++works < 2 ? throw StateError('database') : null);
    expect(works, 2);
    expect(host.calls, ['stopped']);
    expect(faults, ['start: StateError']);
  });

  test('one that lasts tells the service, instead of leaving it preparing to send', () async {
    final opened = <Database>[];
    await run(
        open: () async {
          final db = await own();
          opened.add(db);
          return db;
        },
        work: (_) async => throw StateError('database'));
    expect(host.calls, ['failed']);
    expect(faults, ['start: StateError', 'start: StateError', 'start (gave up): StateError']);
    expect(opened.where((db) => db.isOpen), isEmpty);
  });

  test('a database that never opens counts as a fault', () async {
    await run(open: () => Completer<Database>().future, work: (_) async {}, openLimit: const Duration(milliseconds: 50));
    expect(host.calls, ['failed']);
    expect(faults.last, 'start (gave up): StepTimedOut');
  });

  test('starting in the middle of a change the app is making leaves it whole', () async {
    final app = await openAppDatabase(databaseFactoryFfi, path);
    addTearDown(app.close);
    final half = Completer<void>(), go = Completer<void>();
    final saving = app.transaction((txn) async {
      await set(txn, 't_1');
      half.complete();
      await go.future;
      await set(txn, 't_2');
    });
    await half.future;
    final sender = await own();
    expect(await keys(sender), isEmpty, reason: 'not finished yet');
    go.complete();
    await saving;
    await set(sender, 't_3');
    await sender.close();
    expect(await keys(app), ['t_1', 't_2', 't_3']);
  });
}
