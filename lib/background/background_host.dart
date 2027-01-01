import 'package:flutter/services.dart';

/// A request queued with the service: send one campaign, or just check schedules.
class BackgroundJobRequest {
  const BackgroundJobRequest.send(int this.campaignId, {this.subscriptionId});
  const BackgroundJobRequest.check() : campaignId = null, subscriptionId = null;
  final int? campaignId;
  final int? subscriptionId;
}

/// Service-side link to the Android foreground service hosting this engine.
abstract class BackgroundHost {
  /// Next queued request, or null when the queue is empty.
  Future<BackgroundJobRequest?> takeJob();
  /// How many checks have been asked for so far (a push or wake-up during a
  /// send): when it grows, there may be new texts to claim.
  Future<int> checksAsked();
  /// [campaignId]: set while that campaign's texts are going out, so the
  /// notification offers Pause.
  Future<void> progress({required String title, String? text, int done = 0, int total = 0, int? campaignId});
  /// [resumeCampaignId]: you paused that campaign, so the notification offers Resume.
  Future<void> notifyResult(String title, String text, {int? resumeCampaignId});
  /// Called when Pause is tapped on the sending notification.
  set onPause(Future<void> Function(int campaignId)? handler);
  Future<bool> scheduleWake(DateTime? at);
  /// Stops the service if nothing new was queued; returns false otherwise.
  /// After true it waits a moment for [stopped].
  Future<bool> finish();
  /// The database is closed: the service may end this engine now.
  Future<void> stopped();
  /// The work can't be done now: the service stops and starts again in a few
  /// minutes, keeping the sends it was asked for, and says so once in a while.
  Future<void> failed();
}

class NativeBackgroundHost implements BackgroundHost {
  NativeBackgroundHost() {
    _ch.setMethodCallHandler((call) async {
      if (call.method != 'pause') throw MissingPluginException(call.method);
      final id = (call.arguments as Map)['campaignId'] as int?;
      if (id != null) await _onPause?.call(id);
    });
  }

  static const _ch = MethodChannel('app.sim_bulk_sms/background_service');
  Future<void> Function(int campaignId)? _onPause;

  @override
  set onPause(Future<void> Function(int campaignId)? handler) => _onPause = handler;

  @override
  Future<BackgroundJobRequest?> takeJob() async {
    final m = await _ch.invokeMethod<Map<dynamic, dynamic>>('takeJob');
    if (m == null) return null;
    final id = m['campaignId'] as int?;
    return id == null
        ? const BackgroundJobRequest.check()
        : BackgroundJobRequest.send(id, subscriptionId: m['subscriptionId'] as int?);
  }

  @override
  Future<int> checksAsked() async => await _ch.invokeMethod<int>('checksAsked') ?? 0;

  @override
  Future<void> progress({required String title, String? text, int done = 0, int total = 0, int? campaignId}) =>
      _ch.invokeMethod(
          'progress', {'title': title, 'text': text, 'done': done, 'total': total, 'campaignId': campaignId});

  @override
  Future<void> notifyResult(String title, String text, {int? resumeCampaignId}) =>
      _ch.invokeMethod('notifyResult', {'title': title, 'text': text, 'resumeCampaignId': resumeCampaignId});

  @override
  Future<bool> scheduleWake(DateTime? at) async =>
      await _ch.invokeMethod<bool>('scheduleWake', {'at': at?.millisecondsSinceEpoch}) ?? false;

  @override
  Future<bool> finish() async => await _ch.invokeMethod<bool>('finish') ?? true;

  @override
  Future<void> stopped() => _ch.invokeMethod('stopped');

  @override
  Future<void> failed() => _ch.invokeMethod('failed');
}
