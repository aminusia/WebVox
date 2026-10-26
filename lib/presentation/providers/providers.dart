import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:webvox/core/services/article_cache_service.dart';
import 'package:webvox/core/services/platform_service.dart';
import 'package:webvox/data/repositories/article_repository_impl.dart';
import 'package:webvox/data/repositories/reading_state_repository_impl.dart';
import 'package:webvox/data/repositories/settings_repository_impl.dart';
import 'package:webvox/domain/entities/article.dart';
import 'package:webvox/domain/entities/settings.dart';
import 'package:webvox/domain/entities/title_group.dart';
import 'package:webvox/domain/repositories/article_repository.dart';
import 'package:webvox/domain/repositories/reading_state_repository.dart';
import 'package:webvox/domain/repositories/settings_repository.dart';
import 'package:webvox/presentation/providers/article_reader_notifier.dart';
import 'package:webvox/presentation/providers/sleep_timer_notifier.dart';
import 'package:webvox/presentation/providers/tts_notifier.dart';

// ─── Repositories ────────────────────────────────────────────────────────────

final articleRepositoryProvider = Provider<ArticleRepository>((ref) {
  return ArticleRepositoryImpl();
});

final articleCacheServiceProvider = Provider<ArticleCacheService>((ref) {
  final service = ArticleCacheService(ref.read(articleRepositoryProvider));
  ref.onDispose(service.dispose);
  return service;
});

// ─── Cache Log ───────────────────────────────────────────────────────────────

final cacheLogProvider = StateNotifierProvider<CacheLogNotifier, List<String>>((
  ref,
) {
  final service = ref.watch(articleCacheServiceProvider);
  return CacheLogNotifier(service.logStream);
});

class CacheLogNotifier extends StateNotifier<List<String>> {
  static const _maxLines = 200;

  late final StreamSubscription<String> _sub;

  CacheLogNotifier(Stream<String> logStream) : super([]) {
    _sub = logStream.listen((line) {
      final next = [...state, line];
      state =
          next.length > _maxLines
              ? next.sublist(next.length - _maxLines)
              : next;
    });
  }

  void clear() => state = [];

  @override
  void dispose() {
    _sub.cancel();
    super.dispose();
  }
}

final readingStateRepositoryProvider = Provider<ReadingStateRepository>((ref) {
  return ReadingStateRepositoryImpl();
});

final settingsRepositoryProvider = Provider<SettingsRepository>((ref) {
  return SettingsRepositoryImpl();
});

// ─── Cached Articles ─────────────────────────────────────────────────────────

final cachedArticlesProvider =
    StateNotifierProvider<CachedArticlesNotifier, AsyncValue<List<Article>>>((
      ref,
    ) {
      return CachedArticlesNotifier(ref.read(articleRepositoryProvider));
    });

class CachedArticlesNotifier extends StateNotifier<AsyncValue<List<Article>>> {
  final ArticleRepository _repo;

  CachedArticlesNotifier(this._repo) : super(const AsyncLoading()) {
    load();
  }

  Future<void> load() async {
    state = const AsyncLoading();
    state = await AsyncValue.guard(() => _repo.getAllCached());
  }
}

// ─── Settings ────────────────────────────────────────────────────────────────

final settingsProvider =
    StateNotifierProvider<SettingsNotifier, AsyncValue<Settings>>((ref) {
      return SettingsNotifier(ref.read(settingsRepositoryProvider));
    });

class SettingsNotifier extends StateNotifier<AsyncValue<Settings>> {
  final SettingsRepository _repo;

  SettingsNotifier(this._repo) : super(const AsyncLoading()) {
    _load();
  }

  Future<void> _load() async {
    state = const AsyncLoading();
    final loaded = await AsyncValue.guard(() => _repo.getSettings());
    state = loaded;
    final settings = loaded.valueOrNull;
    if (settings != null) _applyDeviceSettings(settings);
  }

  Future<void> update(Settings settings) async {
    await _repo.saveSettings(settings);
    state = AsyncData(settings);
    _applyDeviceSettings(settings);
  }

  /// Pushes settings that live outside Flutter (window flags) to the platform.
  void _applyDeviceSettings(Settings settings) {
    unawaited(PlatformService.setKeepScreenOn(settings.keepScreenOn));
  }
}

// ─── Bookmarks ───────────────────────────────────────────────────────────────

final bookmarksProvider =
    StateNotifierProvider<BookmarksNotifier, AsyncValue<List<Article>>>((ref) {
      return BookmarksNotifier(ref.read(articleRepositoryProvider));
    });

class BookmarksNotifier extends StateNotifier<AsyncValue<List<Article>>> {
  final ArticleRepository _repo;

  BookmarksNotifier(this._repo) : super(const AsyncLoading()) {
    load();
  }

  Future<void> load() async {
    state = const AsyncLoading();
    state = await AsyncValue.guard(() => _repo.getBookmarks());
  }

  Future<void> toggleBookmark(String articleId) async {
    await _repo.toggleBookmark(articleId);
    await load();
  }
}

// ─── Recent Articles ─────────────────────────────────────────────────────────

final recentArticlesProvider =
    StateNotifierProvider<RecentArticlesNotifier, AsyncValue<List<Article>>>((
      ref,
    ) {
      return RecentArticlesNotifier(ref.read(articleRepositoryProvider));
    });

class RecentArticlesNotifier extends StateNotifier<AsyncValue<List<Article>>> {
  final ArticleRepository _repo;

  RecentArticlesNotifier(this._repo) : super(const AsyncLoading()) {
    load();
  }

  Future<void> load() async {
    state = const AsyncLoading();
    state = await AsyncValue.guard(() => _repo.getRecentArticles());
  }
}

// ─── Recent Grouped ───────────────────────────────────────────────────────────

final recentGroupedProvider =
    StateNotifierProvider<RecentGroupedNotifier, AsyncValue<List<TitleGroup>>>(
      (ref) => RecentGroupedNotifier(ref.read(articleRepositoryProvider)),
    );

class RecentGroupedNotifier
    extends StateNotifier<AsyncValue<List<TitleGroup>>> {
  final ArticleRepository _repo;

  RecentGroupedNotifier(this._repo) : super(const AsyncLoading()) {
    load();
  }

  Future<void> load() async {
    state = const AsyncLoading();
    state = await AsyncValue.guard(() => _repo.getRecentGrouped());
  }

  Future<void> removeTitle(String titleId) async {
    await _repo.removeHistoryForTitle(titleId);
    // Optimistically update state without full reload
    state.whenData((groups) {
      state = AsyncData(groups.where((g) => g.titleId != titleId).toList());
    });
  }

  Future<void> renameTitle(String titleId, String newName) async {
    await _repo.updateTitleName(titleId, newName);
    // Optimistically update the title name
    state.whenData((groups) {
      final updatedGroups =
          groups.map((g) {
            if (g.titleId == titleId) {
              return TitleGroup(
                titleId: g.titleId,
                titleName: newName,
                websiteDomain: g.websiteDomain,
                articles: g.articles,
              );
            }
            return g;
          }).toList();
      state = AsyncData(updatedGroups);
    });
  }
}

// ─── Bookmarks Grouped ────────────────────────────────────────────────────────

final bookmarksGroupedProvider = StateNotifierProvider<
  BookmarksGroupedNotifier,
  AsyncValue<List<TitleGroup>>
>((ref) => BookmarksGroupedNotifier(ref.read(articleRepositoryProvider)));

class BookmarksGroupedNotifier
    extends StateNotifier<AsyncValue<List<TitleGroup>>> {
  final ArticleRepository _repo;

  BookmarksGroupedNotifier(this._repo) : super(const AsyncLoading()) {
    load();
  }

  Future<void> load() async {
    state = const AsyncLoading();
    state = await AsyncValue.guard(() => _repo.getBookmarksGrouped());
  }

  Future<void> removeTitle(String titleId) async {
    await _repo.removeBookmarksForTitle(titleId);
    // Optimistically update state without full reload
    state.whenData((groups) {
      state = AsyncData(groups.where((g) => g.titleId != titleId).toList());
    });
  }

  Future<void> renameTitle(String titleId, String newName) async {
    await _repo.updateTitleName(titleId, newName);
    // Optimistically update the title name
    state.whenData((groups) {
      final updatedGroups =
          groups.map((g) {
            if (g.titleId == titleId) {
              return TitleGroup(
                titleId: g.titleId,
                titleName: newName,
                websiteDomain: g.websiteDomain,
                articles: g.articles,
              );
            }
            return g;
          }).toList();
      state = AsyncData(updatedGroups);
    });
  }

  Future<void> removeArticle(String articleId) async {
    await _repo.toggleBookmark(articleId);
    // Optimistically remove article from bookmarks
    state.whenData((groups) {
      final updatedGroups =
          groups
              .map((g) {
                final filteredArticles =
                    g.articles.where((a) => a.id != articleId).toList();
                if (filteredArticles.length == g.articles.length) return g;
                return TitleGroup(
                  titleId: g.titleId,
                  titleName: g.titleName,
                  websiteDomain: g.websiteDomain,
                  articles: filteredArticles,
                );
              })
              .where((g) => g.articles.isNotEmpty)
              .toList();
      state = AsyncData(updatedGroups);
    });
  }
}

// ─── Current Article Loading ─────────────────────────────────────────────────

final currentArticleProvider =
    StateNotifierProvider<CurrentArticleNotifier, AsyncValue<Article?>>((ref) {
      return CurrentArticleNotifier(ref.read(articleRepositoryProvider));
    });

class CurrentArticleNotifier extends StateNotifier<AsyncValue<Article?>> {
  final ArticleRepository _repo;

  CurrentArticleNotifier(this._repo) : super(const AsyncData(null));

  Future<void> load(String url) async {
    state = const AsyncLoading();
    state = await AsyncValue.guard(() => _repo.fetchArticle(url));
  }

  void clear() => state = const AsyncData(null);
}

// ─── TTS Audio Handler ─────────────────────────────────────────────────────────
/// Overridden in main.dart with the AudioService-initialized handler.
final ttsAudioHandlerProvider = Provider<TtsAudioHandler>(
  (_) => throw UnimplementedError('ttsAudioHandlerProvider must be overridden'),
);

// ─── TTS ─────────────────────────────────────────────────────────────────────────────

final ttsProvider = StateNotifierProvider<TtsNotifier, TtsState>((ref) {
  return TtsNotifier(
    ref.read(ttsAudioHandlerProvider),
    ref.read(settingsRepositoryProvider),
  );
});

/// Voices available on the device for a given locale (e.g. 'en-US').
final voicesProvider = FutureProvider.family<List<Map<String, String>>, String>(
  (ref, locale) {
    return ref.read(ttsAudioHandlerProvider).getVoicesForLocale(locale);
  },
);

/// TTS engines available on the device (Android only).
final enginesProvider = FutureProvider<List<Map<String, String>>>(
  (ref) => ref.read(ttsAudioHandlerProvider).getEngines(),
);

/// Whether the TTS control bar is expanded into its settings rows.
final ttsBarExpandedProvider = StateProvider<bool>((ref) => false);

// ─── Sleep timer ──────────────────────────────────────────────────────────────

final sleepTimerProvider =
    NotifierProvider<SleepTimerNotifier, SleepTimerState>(
      SleepTimerNotifier.new,
    );

// ─── Article Reader ───────────────────────────────────────────────────────────

/// Single provider that owns the full lifecycle of the currently-read article:
/// loading, position restore, auto-play, auto-next, and saving reading state.
final articleReaderProvider =
    NotifierProvider<ArticleReaderNotifier, ArticleReaderState>(
      ArticleReaderNotifier.new,
    );
