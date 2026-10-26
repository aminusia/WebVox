import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:webvox/core/services/platform_service.dart';
import 'package:webvox/presentation/providers/providers.dart';

/// State of the sleep timer.
class SleepTimerState {
  /// Time left until the reading stops. [Duration.zero] while not running.
  final Duration remaining;

  final bool isRunning;

  const SleepTimerState({
    this.remaining = Duration.zero,
    this.isRunning = false,
  });
}

/// Counts down the sleep timer. The ticker lives in the app-scoped provider
/// container, so it keeps running while the user navigates around the app.
class SleepTimerNotifier extends Notifier<SleepTimerState> {
  Timer? _ticker;
  DateTime? _endsAt;

  @override
  SleepTimerState build() {
    ref.onDispose(() {
      _ticker?.cancel();
      _ticker = null;
    });
    return const SleepTimerState();
  }

  /// Starts (or restarts) the countdown. A zero/negative duration cancels.
  void start(Duration duration) {
    _ticker?.cancel();
    _ticker = null;
    if (duration <= Duration.zero) {
      _endsAt = null;
      state = const SleepTimerState();
      return;
    }
    _endsAt = DateTime.now().add(duration);
    state = SleepTimerState(remaining: duration, isRunning: true);
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
  }

  void cancel() {
    _ticker?.cancel();
    _ticker = null;
    _endsAt = null;
    state = const SleepTimerState();
  }

  /// Recomputes the remaining time from the wall clock. Call after the app
  /// returns to the foreground, where timers may have been throttled.
  void refresh() {
    if (_endsAt != null) _tick();
  }

  void _tick() {
    final endsAt = _endsAt;
    if (endsAt == null) return;

    final remaining = endsAt.difference(DateTime.now());
    if (remaining <= Duration.zero) {
      _ticker?.cancel();
      _ticker = null;
      _endsAt = null;
      state = const SleepTimerState();
      unawaited(_onSleepTimeReached());
      return;
    }
    state = SleepTimerState(remaining: remaining, isRunning: true);
  }

  /// Wraps up the night: stop the voice, drop Bluetooth, release the screen
  /// and switch the sleep-timer setting (and its FAB) off.
  Future<void> _onSleepTimeReached() async {
    await ref.read(ttsProvider.notifier).pause();
    await PlatformService.disableBluetooth();

    final settings = ref.read(settingsProvider).valueOrNull;
    if (settings == null) return;
    await ref
        .read(settingsProvider.notifier)
        .update(
          settings.copyWith(keepScreenOn: false, sleepTimerEnabled: false),
        );
  }
}
