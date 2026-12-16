import 'package:flutter/services.dart';

/// The phone's IANA time zone ("Africa/Lagos"), as the Messages++ website
/// sends with weekly schedules; null when the phone can't say.
Future<String?> deviceTimeZone() async {
  try {
    final zone = await const MethodChannel('app.sim_bulk_sms/sms_methods').invokeMethod<String>('timeZone');
    return zone == null || zone.isEmpty ? null : zone;
  } catch (_) {
    return null;
  }
}
