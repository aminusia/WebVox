import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Why the audio output route changed.
enum AudioRouteChangeReason {
  /// Audio is (about to be) routed to the speaker although an external output
  /// was in use — Android's `ACTION_AUDIO_BECOMING_NOISY`, fired when a wired
  /// headset is unplugged or a Bluetooth device disconnects / is switched off.
  becameNoisy,

  /// A new output device appeared (headset plugged in, Bluetooth connected, …).
  outputAdded,

  /// An output device disappeared (headset unplugged, Bluetooth off, …).
  outputRemoved,

  /// Something the platform reported that we cannot classify.
  other,
}

/// A change in the set of audio output devices of the device.
class AudioRouteChange {
  final AudioRouteChangeReason reason;

  /// Human readable description of the affected devices (debug/logging only).
  final String? details;

  const AudioRouteChange({required this.reason, this.details});

  @override
  String toString() =>
      'AudioRouteChange(${reason.name}${details == null ? '' : ': $details'})';
}

/// Streams audio-output route changes reported by Android.
///
/// Used to pause text-to-speech playback when the sound output changes:
/// Bluetooth switched off, headset unplugged, or a new output (headset /
/// Bluetooth device) connected.
class AudioRouteService {
  static const _channel = EventChannel('app.alkyo.webreader/audio');

  static bool get _isAndroid => defaultTargetPlatform == TargetPlatform.android;

  static Stream<AudioRouteChange>? _changes;

  /// Broadcast stream of output-route changes. Empty on non-Android platforms.
  static Stream<AudioRouteChange> get changes {
    if (!_isAndroid) return const Stream<AudioRouteChange>.empty();
    return _changes ??=
        _channel
            .receiveBroadcastStream()
            .map(_parse)
            .where((change) => change != null)
            .cast<AudioRouteChange>()
            .handleError((Object error) {
              debugPrint('[WebVox][AudioRoute] stream error: $error');
            })
            .asBroadcastStream();
  }

  static AudioRouteChange? _parse(Object? event) {
    if (event is! Map) return null;
    final reason = switch (event['reason']?.toString()) {
      'becameNoisy' => AudioRouteChangeReason.becameNoisy,
      'outputAdded' => AudioRouteChangeReason.outputAdded,
      'outputRemoved' => AudioRouteChangeReason.outputRemoved,
      _ => AudioRouteChangeReason.other,
    };
    final details = event['details']?.toString();
    return AudioRouteChange(
      reason: reason,
      details: details == null || details.isEmpty ? null : details,
    );
  }
}
