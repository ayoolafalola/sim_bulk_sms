import 'dart:convert';

import '../../data/repositories/attempt_repository.dart';
import '../../data/repositories/settings_repository.dart';
import '../../platform/sms/sms_capability_service.dart';

/// What changed about a SIM, to tell people.
enum SimChange { refusing, paused, stillPaused, recovered }

class SimState {
  const SimState({this.label, this.refused = 0, this.reason, this.pausedAt, this.retryAt, this.tries = 0, this.trying});
  final String? label;

  /// Refusals in a row, once there are enough to mention.
  final int refused;
  final String? reason;

  /// Set while no text goes from it, apart from one now and then to see
  /// whether it works again: the next at [retryAt].
  final DateTime? pausedAt, retryAt;
  final int tries;

  /// The attempt sent to see whether it works again, until its result.
  final int? trying;

  bool get paused => pausedAt != null;

  /// As the server knows it.
  String get name => paused
      ? 'paused'
      : refused > 0
          ? 'refusing'
          : 'ok';

  Map<String, Object?> toMap() => {
        'label': label,
        'refused': refused,
        'reason': reason,
        'paused_at': pausedAt?.toUtc().toIso8601String(),
        'retry_at': retryAt?.toUtc().toIso8601String(),
        'tries': tries,
        'trying': trying,
      };

  static SimState fromMap(Map<dynamic, dynamic> m) {
    DateTime? at(String k) => DateTime.tryParse('${m[k] ?? ''}')?.toLocal();
    return SimState(
      label: m['label'] as String?,
      refused: (m['refused'] as num?)?.toInt() ?? 0,
      reason: m['reason'] as String?,
      pausedAt: at('paused_at'),
      retryAt: at('retry_at'),
      tries: (m['tries'] as num?)?.toInt() ?? 0,
      trying: (m['trying'] as num?)?.toInt(),
    );
  }
}

/// Notices when a SIM stops sending.
///
/// - [warnAfter] refusals in a row: said once, and sending goes on.
/// - [pauseAfter] in a row, to that many different people: that SIM is paused.
///   The texts it just refused wait with the rest instead of staying failed.
/// - One waiting text is then tried after 5 minutes, 15 and every hour; the
///   first that goes ends the pause.
///
/// Kept in the database, so it survives the app and the phone restarting.
class SimHealth {
  SimHealth({required this.settings, required this.attempts, DateTime Function()? clock, this.onChange})
      : _clock = clock ?? DateTime.now;
  final SettingsRepository settings;
  final AttemptRepository attempts;
  final DateTime Function() _clock;

  /// Told of each change worth a notice.
  final Future<void> Function(SimChange change, SimState state)? onChange;

  static const warnAfter = 2, pauseAfter = 5;
  static const retryWaits = [Duration(minutes: 5), Duration(minutes: 15), Duration(hours: 1)];

  static Duration _wait(int tries) => retryWaits[tries.clamp(0, retryWaits.length - 1)];

  /// By slot; 0 where the phone doesn't say which SIM a text went from.
  static Map<int, SimState> read(String? json) {
    try {
      return {
        for (final e in ((jsonDecode(json ?? '{}')) as Map).entries)
          int.parse('${e.key}'): SimState.fromMap(e.value as Map),
      };
    } catch (_) {
      return {};
    }
  }

  Future<Map<int, SimState>> load() async => read(await settings.simHealth());

  Future<SimState> of(int? slot) async => (await load())[slot ?? 0] ?? const SimState();

  Future<void> _save(int? slot, SimState? state) async {
    final all = await load();
    if (state == null) {
      if (all.remove(slot ?? 0) == null) return;
    } else {
      all[slot ?? 0] = state;
    }
    await settings.setSimHealth(jsonEncode({for (final e in all.entries) '${e.key}': e.value.toMap()}));
  }

  /// [attemptId] goes from the paused SIM in [slot] to see whether it works
  /// again. No other does until its result, or the next time.
  Future<void> trying(int? slot, int attemptId) async {
    final s = await of(slot);
    if (!s.paused) return;
    await _save(slot, SimState(label: s.label, refused: s.refused, reason: s.reason, pausedAt: s.pausedAt,
        retryAt: _clock().add(_wait(s.tries + 1)), tries: s.tries, trying: attemptId));
  }

  /// Paused SIMs are tried at the next chance instead of at their next time
  /// (you tapped Try now or Resume).
  Future<void> tryNow() async {
    final all = await load();
    if (!all.values.any((s) => s.paused)) return;
    final now = _clock();
    await settings.setSimHealth(jsonEncode({
      for (final e in all.entries)
        '${e.key}': !e.value.paused
            ? e.value.toMap()
            : SimState(label: e.value.label, refused: e.value.refused, reason: e.value.reason,
                    pausedAt: e.value.pausedAt, retryAt: now, tries: e.value.tries)
                .toMap(),
    }));
    await attempts.releaseHeld(now);
  }

  /// A text got its result ([attemptId] was sent or refused).
  Future<void> onResult(int attemptId) async {
    final sim = await attempts.simOf(attemptId);
    if (sim.fromNumber) return;
    final slot = slotOf(sim.label);
    final before = await of(slot);
    final streak = await attempts.refusalsInARow(slot, now: _clock());
    if (streak.isEmpty) {
      await _save(slot, null);
      if (before.paused) {
        await attempts.releaseHeld(_clock());
        await onChange?.call(SimChange.recovered, SimState(label: sim.label ?? before.label));
      }
      return;
    }
    if (streak.first.attemptId != attemptId && !streak.any((r) => r.attemptId == attemptId)) return;
    final reason = streak.first.reason ?? before.reason;
    final label = sim.label ?? before.label;
    if (before.paused) {
      final wasTry = before.trying == attemptId;
      final tries = before.tries + (wasTry ? 1 : 0);
      final next = SimState(
          label: label,
          refused: streak.length,
          reason: reason,
          pausedAt: before.pausedAt,
          retryAt: wasTry ? _clock().add(_wait(tries)) : before.retryAt,
          tries: tries,
          trying: wasTry ? null : before.trying);
      await _save(slot, next);
      await attempts.holdRefused([attemptId], until: next.retryAt!);
      if (wasTry) await onChange?.call(SimChange.stillPaused, next);
      return;
    }
    if ({for (final r in streak) r.phone}.length >= pauseAfter) {
      final next = SimState(
          label: label, refused: streak.length, reason: reason, pausedAt: _clock(), retryAt: _clock().add(_wait(0)));
      await _save(slot, next);
      await attempts.holdRefused([for (final r in streak) r.attemptId], until: next.retryAt!);
      await onChange?.call(SimChange.paused, next);
      return;
    }
    if (streak.length < warnAfter) return;
    final next = SimState(label: label, refused: streak.length, reason: reason);
    await _save(slot, next);
    if (before.refused == 0) await onChange?.call(SimChange.refusing, next);
  }
}
