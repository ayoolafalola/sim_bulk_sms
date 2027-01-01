import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import 'app_database.dart';

/// A connection of its own for work outside the app screen (the send service,
/// push handlers): neither can undo, close or hold up the other's changes.
/// Close it when done.
Future<Database> openOwnDatabase({DatabaseFactory? factory, String? path}) async => openAppDatabase(
    factory ?? databaseFactory, path ?? p.join(await getDatabasesPath(), 'sim_bulk_sms.db'),
    singleInstance: false);
