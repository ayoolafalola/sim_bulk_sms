import 'dart:math';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:sqflite/sqflite.dart';

/// Names this installation to Contacts++, so signing in again on the same
/// phone carries on with the texts it was sending.
///
/// It vouches for the record of the texts this phone holds (`relay_links`),
/// so it is kept in the same database, and in the phone's own secure storage.
/// When the two differ (the app was reinstalled or reset, or its data was
/// restored on another phone) that record can't be relied on, and this counts
/// as a new installation: texts are not handed over, so none goes twice.
class Installation {
  Installation(this._db, {FlutterSecureStorage? storage}) : _storage = storage ?? const FlutterSecureStorage();

  final Database _db;
  final FlutterSecureStorage _storage;
  static const _key = 'contacts_installation_id';
  static const _secureKey = 'cpp_installation_id';

  /// Null when it can't be read now (the phone's key store is locked).
  Future<String?> id() async {
    try {
      final secure = await _storage.read(key: _secureKey);
      final rows = await _db.query('app_settings', where: 'key = ?', whereArgs: [_key]);
      final kept = rows.firstOrNull?['value'] as String?;
      if (kept != null && kept == secure) return kept;
      final fresh = _uuid();
      await _storage.write(key: _secureKey, value: fresh);
      await _db.insert('app_settings', {'key': _key, 'value': fresh}, conflictAlgorithm: ConflictAlgorithm.replace);
      return fresh;
    } catch (_) {
      return null;
    }
  }

  static String _uuid() {
    final random = Random.secure();
    final b = List<int>.generate(16, (_) => random.nextInt(256));
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    final h = b.map((v) => v.toRadixString(16).padLeft(2, '0')).join();
    return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
  }
}
