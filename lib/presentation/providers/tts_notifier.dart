import 'dart:async';
import 'dart:convert';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:webvox/core/services/audio_route_service.dart';
import 'package:webvox/core/services/voice_sync_service.dart';
import 'package:webvox/data/database/voice_dao.dart';
import 'package:webvox/domain/repositories/settings_repository.dart';

// ─── Status ──────────────────────────────────────────────────────────────────

enum TtsStatus { idle, loading, playing, paused, stopped, error }

// ─── State ────────────────────────────────────────────────────────────────────

class TtsState {
  final TtsStatus status;
  final int currentIndex;
  final int total;
  final double speed;
  final String language;
  final String? errorMessage;

  /// Char offset of the word start within the current paragraph's display text.
  /// -1 when no word is currently highlighted.
  final int wordStart;

  /// Char offset of the word end (exclusive) within the current paragraph's
  /// display text. -1 when no word is currently highlighted.
  final int wordEnd;

  /// Currently active voice name. Empty string = system default.
  final String voiceName;

  const TtsState({
    required this.status,
    required this.currentIndex,
    required this.total,
    required this.speed,
    required this.language,
    this.errorMessage,
    this.wordStart = -1,
    this.wordEnd = -1,
    this.voiceName = '',
  });

  const TtsState.initial()
    : status = TtsStatus.idle,
      currentIndex = 0,
      total = 0,
      speed = 0.5,
      language = 'en-US',
      errorMessage = null,
      wordStart = -1,
      wordEnd = -1,
      voiceName = '';

  bool get isPlaying => status == TtsStatus.playing;
  bool get isPaused => status == TtsStatus.paused;
  bool get isActive =>
      status == TtsStatus.playing || status == TtsStatus.paused;

  TtsState copyWith({
    TtsStatus? status,
    int? currentIndex,
    int? total,
    double? speed,
    String? language,
    String? errorMessage,
    int? wordStart,
    int? wordEnd,
    String? voiceName,
  }) => TtsState(
    status: status ?? this.status,
    currentIndex: currentIndex ?? this.currentIndex,
    total: total ?? this.total,
    speed: speed ?? this.speed,
    language: language ?? this.language,
    errorMessage: errorMessage,
    wordStart: wordStart ?? this.wordStart,
    wordEnd: wordEnd ?? this.wordEnd,
    voiceName: voiceName ?? this.voiceName,
  );
}

// ─── Audio Handler (owns FlutterTts, drives notification) ────────────────────

class TtsAudioHandler extends BaseAudioHandler {
  final FlutterTts _tts = FlutterTts();

  List<String> _paragraphs = [];
  int _currentIndex = 0;

  /// Char offset within the current paragraph's display text where speaking
  /// started. Used to convert TTS progress offsets back to absolute positions.
  int _startOffset = 0;

  double _speed = 0.5;
  String _language = 'en-US';
  String _voiceName = '';
  String _voiceLocale = '';
  String _engineName = '';

  final _stateCtrl = StreamController<TtsState>.broadcast();
  TtsState _ttsState = const TtsState.initial();
  final _initCompleter = Completer<void>();

  TtsState get currentTtsState => _ttsState;
  Stream<TtsState> get ttsStateStream => _stateCtrl.stream;
  Future<void> get initialized => _initCompleter.future;

  TtsAudioHandler() {
    _init()
        .then((_) {
          if (!_initCompleter.isCompleted) _initCompleter.complete();
        })
        .catchError((e) {
          if (!_initCompleter.isCompleted) _initCompleter.complete();
        });
  }

  Future<void> _init() async {
    await _tts.setLanguage(_language);
    await _tts.setSpeechRate(_speed);
    await _tts.setVolume(1.0);
    await _tts.setPitch(1.0);
    await _syncVoicesWithDatabase();

    // Word-level progress (Android 8+, iOS)
    _tts.setProgressHandler((String text, int start, int end, String word) {
      // start/end are relative to the spoken text (which may be trimmed).
      // Add _startOffset to convert to absolute position in the paragraph.
      _emit(
        _ttsState.copyWith(
          wordStart: _startOffset + start,
          wordEnd: _startOffset + end,
        ),
      );
    });

    _tts.setCompletionHandler(() {
      final next = _currentIndex + 1;
      if (next < _paragraphs.length) {
        _currentIndex = next;
        _startOffset = 0; // subsequent paragraphs always start at 0
        _emit(
          _ttsState.copyWith(currentIndex: next, wordStart: -1, wordEnd: -1),
        );
        _speakCurrent();
      } else {
        _currentIndex = 0;
        _startOffset = 0;
        _emit(
          _ttsState.copyWith(
            status: TtsStatus.idle,
            currentIndex: 0,
            wordStart: -1,
            wordEnd: -1,
          ),
        );
        _publishPlaybackState(AudioProcessingState.completed, false);
      }
    });

    _tts.setErrorHandler((msg) {
      _emit(
        _ttsState.copyWith(
          status: TtsStatus.error,
          errorMessage: msg?.toString(),
          wordStart: -1,
          wordEnd: -1,
        ),
      );
    });
  }

  Future<void> _syncVoicesWithDatabase() async {
    try {
      final raw = await _tts.getVoices;
      if (raw == null) {
        _debugPrintLong('[WebVox][TTS] getVoices returned null');
        return;
      }

      final voices = raw is List ? raw : [raw];

      // ── Log (kept for debugging) ──────────────────────────────────────────
      final buffer =
          StringBuffer()
            ..writeln('[WebVox][TTS] Available voices: ${voices.length}')
            ..writeln('[WebVox][TTS] Raw getVoices type: ${raw.runtimeType}');

      for (var i = 0; i < voices.length; i++) {
        final voice = voices[i];
        buffer.writeln('[WebVox][TTS] Voice #${i + 1}');
        buffer.writeln('[WebVox][TTS]   type: ${voice.runtimeType}');
        if (voice is Map) {
          final normalized = voice.map(
            (key, value) => MapEntry(key.toString(), value?.toString()),
          );
          buffer.writeln('[WebVox][TTS]   keys: ${normalized.keys.join(', ')}');
          buffer.writeln('[WebVox][TTS]   data: ${jsonEncode(normalized)}');
        } else {
          buffer.writeln('[WebVox][TTS]   data: $voice');
        }
      }
      _debugPrintLong(buffer.toString());

      // ── Sync with DB ──────────────────────────────────────────────────────
      final voiceMaps = <Map<String, String>>[];
      for (final v in voices) {
        if (v is Map) {
          voiceMaps.add({
            'name': v['name']?.toString() ?? '',
            'locale': v['locale']?.toString() ?? '',
            'features': v['features']?.toString() ?? '',
            'quality': v['quality']?.toString() ?? '',
          });
        }
      }
      await VoiceSyncService.instance.sync(voiceMaps);
    } catch (e, stackTrace) {
      _debugPrintLong('[WebVox][TTS] Voice sync failed: $e\n$stackTrace');
    }
  }

  void _debugPrintLong(String message) {
    const chunkSize = 800;
    for (var i = 0; i < message.length; i += chunkSize) {
      final end =
          i + chunkSize < message.length ? i + chunkSize : message.length;
      debugPrint(message.substring(i, end));
    }
  }

  // ── Internal helpers ───────────────────────────────────────────────────────

  void _emit(TtsState s) {
    _ttsState = s;
    _stateCtrl.add(s);
    _publishPlaybackState(
      s.isPlaying || s.isPaused
          ? AudioProcessingState.ready
          : AudioProcessingState.idle,
      s.isPlaying,
    );
  }

  void _publishPlaybackState(AudioProcessingState proc, bool playing) {
    playbackState.add(
      PlaybackState(
        controls: [
          MediaControl.rewind,
          playing ? MediaControl.pause : MediaControl.play,
          MediaControl.fastForward,
        ],
        systemActions: const {MediaAction.rewind, MediaAction.fastForward},
        androidCompactActionIndices: const [0, 1, 2],
        processingState: proc,
        playing: playing,
        updatePosition: Duration(seconds: _ttsState.currentIndex),
        bufferedPosition: Duration(seconds: _ttsState.currentIndex),
        speed: _speed,
        updateTime: DateTime.now(),
      ),
    );
  }

  Future<void> _speakCurrent() async {
    if (_currentIndex >= _paragraphs.length) return;
    var text = _paragraphs[_currentIndex].replaceFirst(RegExp(r'^##\s*'), '');
    if (_startOffset > 0 && _startOffset < text.length) {
      text = text.substring(_startOffset);
    } else {
      _startOffset = 0;
    }
    await _tts.speak(text);
  }

  // ── Public API ─────────────────────────────────────────────────────────────

  /// Returns available TTS engines on the device (Android only).
  Future<List<Map<String, String>>> getEngines() async {
    try {
      final raw = await _tts.getEngines;
      if (raw == null) return [];
      final result = <Map<String, String>>[];
      for (final e in raw as List) {
        final name = e.toString();
        if (name.isNotEmpty) result.add({'name': name});
      }
      return result;
    } catch (_) {
      return [];
    }
  }

  Future<void> setEngine(String engineName) async {
    _engineName = engineName;
    if (engineName.isNotEmpty) {
      await _tts.setEngine(engineName);
      // Re-apply language after engine switch
      await _tts.setLanguage(_language);
      await _tts.setSpeechRate(_speed);
    }
    _emit(_ttsState);
    if (_ttsState.isPlaying) {
      await _tts.stop();
      _startOffset = 0;
      await _speakCurrent();
    }
  }

  /// Speaks a short test phrase using the current engine/voice/language.
  Future<void> speakTest() async {
    await _tts.stop();
    if (_engineName.isNotEmpty) {
      await _tts.setEngine(_engineName);
    }
    if (_voiceName.isNotEmpty) {
      await _tts.setVoice({
        'name': _voiceName,
        'locale': _voiceLocale.isNotEmpty ? _voiceLocale : _language,
      });
    }
    await _tts.speak('This is a voice test.');
  }

  /// Returns voices available on the device filtered to [locale]'s language,
  /// enriched with a `display_name` key from the database.
  Future<List<Map<String, String>>> getVoicesForLocale(String locale) async {
    final raw = await _tts.getVoices;
    if (raw == null) return [];
    final langCode = locale.split('-')[0].split('_')[0].toLowerCase();

    // Load display names from DB for fast lookup
    final allDbVoices = await VoiceDao.instance.getAll();
    final displayNameMap = {for (final v in allDbVoices) v.name: v.displayName};

    final result = <Map<String, String>>[];
    for (final v in raw as List) {
      final map = v as Map;
      final name = map['name'] as String? ?? '';
      final vLocale = map['locale'] as String? ?? '';
      if (name.isNotEmpty && vLocale.toLowerCase().startsWith(langCode)) {
        result.add({
          'name': name,
          'locale': vLocale,
          'display_name': displayNameMap[name] ?? name,
        });
      }
    }
    return result;
  }

  Future<void> setVoice(String voiceName, String locale) async {
    _voiceName = voiceName;
    _voiceLocale = locale;
    if (voiceName.isNotEmpty) {
      await _tts.setVoice({'name': voiceName, 'locale': locale});
    }
    _emit(_ttsState.copyWith(voiceName: voiceName));
    if (_ttsState.isPlaying) {
      await _tts.stop();
      _startOffset = 0;
      await _speakCurrent();
    }
  }

  Future<void> loadAndPlay({
    required List<String> paragraphs,
    required int startIndex,
    int wordOffset = 0,
    String? language,
    String? articleTitle,
  }) async {
    await _tts.stop();
    _paragraphs = paragraphs;
    _currentIndex = startIndex.clamp(0, paragraphs.length - 1);
    _startOffset = wordOffset;

    if (language != null && language != _language) {
      _language = language;
      await _tts.setLanguage(language);
    }

    if (_voiceName.isNotEmpty) {
      await _tts.setVoice({
        'name': _voiceName,
        'locale': _voiceLocale.isNotEmpty ? _voiceLocale : _language,
      });
    }

    if (articleTitle != null) {
      mediaItem.add(
        MediaItem(
          id: startIndex.toString(),
          title: articleTitle,
          artist: 'WebVox',
          duration: Duration(seconds: paragraphs.length),
        ),
      );
    }

    _emit(
      _ttsState.copyWith(
        status: TtsStatus.playing,
        currentIndex: _currentIndex,
        total: paragraphs.length,
        language: _language,
        errorMessage: null,
        wordStart: -1,
        wordEnd: -1,
      ),
    );
    await _speakCurrent();
  }

  /// Replaces the playback queue without interrupting the current utterance.
  /// New content starts after the current paragraph finishes naturally.
  /// Use for seamless background navigation (avoids re-acquiring audio focus).
  Future<void> transitionToContent({
    required List<String> paragraphs,
    String? language,
    String? articleTitle,
  }) async {
    _paragraphs = paragraphs;
    _currentIndex = -1; // completion handler increments to 0
    _startOffset = 0;

    if (language != null && language != _language) {
      _language = language;
      await _tts.setLanguage(language);
    }

    if (articleTitle != null) {
      mediaItem.add(
        MediaItem(
          id: '0',
          title: articleTitle,
          artist: 'WebVox',
          duration: Duration(seconds: paragraphs.length),
        ),
      );
    }

    _emit(
      _ttsState.copyWith(
        currentIndex: 0,
        total: paragraphs.length,
        wordStart: -1,
        wordEnd: -1,
      ),
    );
  }

  @override
  Future<void> setSpeed(double speed) async {
    _speed = speed;
    await _tts.setSpeechRate(speed);
    _emit(_ttsState.copyWith(speed: speed));
    if (_ttsState.isPlaying) {
      await _tts.stop();
      _startOffset = 0; // restart from beginning of current paragraph
      await _speakCurrent();
    }
  }

  Future<void> setLanguage(String language) async {
    _language = language;
    await _tts.setLanguage(language);
    _emit(_ttsState.copyWith(language: language));
    if (_ttsState.isPlaying) {
      await _tts.stop();
      _startOffset = 0;
      await _speakCurrent();
    }
  }

  // ── BaseAudioHandler overrides (notification button handlers) ──────────────

  @override
  Future<void> play() async {
    if (_ttsState.isPaused) {
      _emit(_ttsState.copyWith(status: TtsStatus.playing));
      _startOffset = 0; // resume restarts current paragraph
      await _speakCurrent();
    }
  }

  @override
  Future<void> pause() async {
    if (_ttsState.isPlaying) {
      // Stop the engine so that resume (play) restarts from the beginning of
      // the current paragraph — keeping audio and word-highlight in sync.
      await _tts.stop();
      _startOffset = 0;
      _emit(
        _ttsState.copyWith(
          status: TtsStatus.paused,
          wordStart: -1,
          wordEnd: -1,
        ),
      );
    }
  }

  @override
  Future<void> stop() async {
    await _tts.stop();
    _currentIndex = 0;
    _startOffset = 0;
    _emit(
      _ttsState.copyWith(
        status: TtsStatus.stopped,
        currentIndex: 0,
        wordStart: -1,
        wordEnd: -1,
      ),
    );
  }

  @override
  Future<void> skipToNext() async {
    if (_paragraphs.isEmpty) return;
    await _tts.stop();
    _currentIndex = (_currentIndex + 1).clamp(0, _paragraphs.length - 1);
    _startOffset = 0;
    _emit(
      _ttsState.copyWith(
        currentIndex: _currentIndex,
        status: TtsStatus.playing,
        wordStart: -1,
        wordEnd: -1,
      ),
    );
    await _speakCurrent();
  }

  @override
  Future<void> skipToPrevious() async {
    if (_paragraphs.isEmpty) return;
    await _tts.stop();
    _currentIndex = (_currentIndex - 1).clamp(0, _paragraphs.length - 1);
    _startOffset = 0;
    _emit(
      _ttsState.copyWith(
        currentIndex: _currentIndex,
        status: TtsStatus.playing,
        wordStart: -1,
        wordEnd: -1,
      ),
    );
    await _speakCurrent();
  }

  @override
  Future<void> rewind() => _seekBySeconds(-10);

  @override
  Future<void> fastForward() => _seekBySeconds(10);

  Future<void> _seekBySeconds(int seconds) async {
    if (_paragraphs.isEmpty) return;
    // Approximate chars per second: ~12.5 at speed 1.0
    final charsDelta = (12.5 * _speed * seconds.abs()).round();
    await _tts.stop();
    if (seconds < 0) {
      final newOffset = _startOffset - charsDelta;
      if (newOffset > 0) {
        _startOffset = newOffset;
      } else if (_currentIndex > 0) {
        _currentIndex -= 1;
        _startOffset = 0;
      } else {
        _startOffset = 0;
      }
    } else {
      final text = _paragraphs[_currentIndex].replaceFirst(
        RegExp(r'^##\s*'),
        '',
      );
      final newOffset = _startOffset + charsDelta;
      if (newOffset < text.length) {
        _startOffset = newOffset;
      } else if (_currentIndex < _paragraphs.length - 1) {
        _currentIndex += 1;
        _startOffset = 0;
      }
    }
    _emit(
      _ttsState.copyWith(
        currentIndex: _currentIndex,
        status: TtsStatus.playing,
        wordStart: -1,
        wordEnd: -1,
      ),
    );
    await _speakCurrent();
  }
}

// ─── TtsNotifier ─────────────────────────────────────────────────────────────

class TtsNotifier extends StateNotifier<TtsState> {
  final TtsAudioHandler _handler;
  final SettingsRepository _settingsRepo;
  StreamSubscription<TtsState>? _sub;
  StreamSubscription<AudioRouteChange>? _audioRouteSub;
  Timer? _wordTapTimer;

  /// Status last observed, used to detect the transition into [TtsStatus.playing].
  TtsStatus _lastStatus = TtsStatus.idle;

  /// When the current playback session started. Audio-route events arriving
  /// right after playback starts are caused by the TTS engine itself grabbing
  /// the route (e.g. activating A2DP / SCO) and must not pause the reading.
  DateTime _playbackStartedAt = DateTime.fromMillisecondsSinceEpoch(0);

  static const _routeChangeGrace = Duration(milliseconds: 1500);

  /// Completes when the stored engine + voice have been applied to the handler.
  /// Any call to [play] waits on this so the correct voice is used from the
  /// very first utterance, even if the user taps Read immediately after launch.
  final _voiceReady = Completer<void>();

  TtsNotifier(this._handler, this._settingsRepo)
    : super(_handler.currentTtsState) {
    _lastStatus = state.status;
    _sub = _handler.ttsStateStream.listen((s) {
      if (!mounted) return;
      if (s.status == TtsStatus.playing && _lastStatus != TtsStatus.playing) {
        _playbackStartedAt = DateTime.now();
      }
      _lastStatus = s.status;
      state = s;
    });
    _audioRouteSub = AudioRouteService.changes.listen(_onAudioRouteChanged);
    _applyStoredVoice();
  }

  /// Pauses the reading when the sound output changes: Bluetooth switched off,
  /// headset unplugged, or a new output (headset / Bluetooth device) connected.
  void _onAudioRouteChanged(AudioRouteChange change) {
    if (!mounted || !state.isPlaying) return;
    if (DateTime.now().difference(_playbackStartedAt) < _routeChangeGrace) {
      debugPrint('[WebVox][TTS] Ignoring $change (playback just started)');
      return;
    }
    debugPrint('[WebVox][TTS] Pausing reading — $change');
    _handler.pause();
  }

  Future<void> _applyStoredVoice() async {
    try {
      await _handler.initialized;
      if (!mounted) return;
      final settings = await _settingsRepo.getSettings();
      if (mounted && settings.ttsEngine.isNotEmpty) {
        await _handler.setEngine(settings.ttsEngine);
      }
      if (mounted && settings.ttsVoice.isNotEmpty) {
        // Look up the raw TTS locale from the DB so Samsung voices like
        // 'eng-x-lvariant-f00' are restored correctly instead of the
        // BCP-47 ttsLanguage tag (e.g. 'en-US') which TTS engines reject.
        final allVoices = await VoiceDao.instance.getAll();
        final voiceEntry =
            allVoices.where((v) => v.name == settings.ttsVoice).firstOrNull;
        final locale = voiceEntry?.locale ?? settings.ttsLanguage;
        await _handler.setVoice(settings.ttsVoice, locale);
      }
    } catch (_) {
    } finally {
      if (!_voiceReady.isCompleted) _voiceReady.complete();
    }
  }

  Future<void> play(
    List<String> paragraphs, {
    int startIndex = 0,
    int wordOffset = 0,
    String? language,
    String? articleTitle,
  }) async {
    await _voiceReady.future;
    return _handler.loadAndPlay(
      paragraphs: paragraphs,
      startIndex: startIndex,
      wordOffset: wordOffset,
      language: language,
      articleTitle: articleTitle,
    );
  }

  /// Replaces the queue without stopping playback — see [TtsAudioHandler.transitionToContent].
  Future<void> transitionToContent(
    List<String> paragraphs, {
    String? language,
    String? articleTitle,
  }) => _handler.transitionToContent(
    paragraphs: paragraphs,
    language: language,
    articleTitle: articleTitle,
  );

  Future<void> pause() => _handler.pause();
  Future<void> resume() => _handler.play();
  Future<void> stop() => _handler.stop();
  Future<void> skipNext() => _handler.skipToNext();
  Future<void> skipPrevious() => _handler.skipToPrevious();
  Future<void> rewind() => _handler.rewind();
  Future<void> fastForward() => _handler.fastForward();
  Future<void> setSpeed(double speed) => _handler.setSpeed(speed);
  Future<void> setLanguage(String language) => _handler.setLanguage(language);
  Future<void> setVoice(String voiceName, String locale) =>
      _handler.setVoice(voiceName, locale);
  Future<List<Map<String, String>>> getVoicesForLocale(String locale) =>
      _handler.getVoicesForLocale(locale);
  Future<List<Map<String, String>>> getEngines() => _handler.getEngines();
  Future<void> setEngine(String engineName) => _handler.setEngine(engineName);
  Future<void> speakTest() => _handler.speakTest();

  /// Schedule TTS start from a tapped word, cancelling any previous schedule.
  /// Shows immediate visual feedback (paragraph highlight) before playback
  /// actually begins after [delay].
  void schedulePlayFromWord({
    required List<String> paragraphs,
    required int paragraphIndex,
    required int charOffset,
    String? language,
    String? articleTitle,
    Duration delay = const Duration(seconds: 2),
  }) {
    _wordTapTimer?.cancel();
    _wordTapTimer = Timer(delay, () {
      play(
        paragraphs,
        startIndex: paragraphIndex,
        wordOffset: charOffset,
        language: language,
        articleTitle: articleTitle,
      );
    });
  }

  void cancelScheduledPlay() {
    _wordTapTimer?.cancel();
    _wordTapTimer = null;
  }

  @override
  void dispose() {
    _wordTapTimer?.cancel();
    _sub?.cancel();
    _audioRouteSub?.cancel();
    super.dispose();
  }
}
