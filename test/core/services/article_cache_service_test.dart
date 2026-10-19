import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webvox/core/services/article_cache_service.dart';
import 'package:webvox/domain/entities/article.dart';
import 'package:webvox/domain/entities/title_group.dart';
import 'package:webvox/domain/repositories/article_repository.dart';

/// In-memory repository used to verify the cache chain without network/DB.
class _FakeArticleRepository implements ArticleRepository {
  _FakeArticleRepository(this.cached);

  final Map<String, Article> cached;
  final List<String> fetched = [];

  @override
  Future<Article> fetchArticle(String url, {String? refererUrl}) async {
    fetched.add(url);
    final existing = cached[url];
    if (existing != null) return existing;
    final article = _article(url, next: _nextChapterUrl(url));
    cached[url] = article;
    return article;
  }

  @override
  Future<Article?> getCachedArticle(String url) async => cached[url];

  @override
  Future<List<Article>> getAllCached() async => cached.values.toList();

  @override
  Future<List<String>> getWebsiteDomains() async => const [];

  @override
  Future<List<Article>> getBookmarks() async => const [];

  @override
  Future<List<Article>> getRecentArticles() async => const [];

  @override
  Future<List<TitleGroup>> getBookmarksGrouped() async => const [];

  @override
  Future<List<TitleGroup>> getRecentGrouped() async => const [];

  @override
  Future<void> deleteArticle(String articleId) async {}

  @override
  Future<void> markArticleCompleted(String id) async {}

  @override
  Future<void> markArticleRead(String id) async {}

  @override
  Future<void> pruneOldArticles() async {}

  @override
  Future<void> removeFromHistory(String id) async {}

  @override
  Future<void> toggleBookmark(String articleId) async {}

  @override
  Future<int> clearCachedArticles() async => 0;

  @override
  Future<bool> isLastUncompletedRead(String id) async => false;

  @override
  Future<void> removeBookmarksForTitle(String titleId) async {}

  @override
  Future<void> removeHistoryForTitle(String titleId) async {}

  @override
  Future<void> updateTitleName(String titleId, String name) async {}
}

String _url(int chapter) => 'https://example.com/novel/book_$chapter.html';

String? _nextChapterUrl(String url) {
  final match = RegExp(r'_(\d+)\.html$').firstMatch(url);
  if (match == null) return null;
  final chapter = int.parse(match.group(1)!);
  return _url(chapter + 1);
}

Article _article(String url, {String? next, bool isCached = true}) => Article(
  id: url,
  url: url,
  title: 'Chapter $url',
  content: List.filled(300, 'word').join(' '),
  language: 'en-US',
  estimatedReadTime: 2,
  isBookmarked: false,
  createdAt: 0,
  nextUrl: next,
  isCached: isCached,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('skips already cached chapters and continues from the latest one', () {
    final cached = <String, Article>{};
    // Chapters 51–60 are already cached, each pointing to the next one.
    for (var chapter = 51; chapter <= 60; chapter++) {
      cached[_url(chapter)] = _article(_url(chapter), next: _url(chapter + 1));
    }
    final repo = _FakeArticleRepository(cached);
    final service = ArticleCacheService(repo);

    fakeAsync((async) {
      // Reading chapter 51 must resume caching at chapter 61.
      service.startFromArticle(cached[_url(51)]!);
      async.flushMicrotasks();

      async.elapse(const Duration(seconds: 6));
      async.flushMicrotasks();

      service.dispose();
    });

    expect(repo.fetched, [_url(61)]);
  });

  test('does not loop on a self-referencing next URL', () {
    final cached = <String, Article>{
      _url(51): _article(_url(51), next: _url(52)),
      // Damaged cache row: chapter 52 points at itself.
      _url(52): _article(_url(52), next: _url(52)),
    };
    final repo = _FakeArticleRepository(cached);
    final service = ArticleCacheService(repo);

    fakeAsync((async) {
      service.startFromArticle(cached[_url(51)]!);
      async.flushMicrotasks();

      async.elapse(const Duration(minutes: 10));
      async.flushMicrotasks();

      service.dispose();
    });

    expect(repo.fetched, isEmpty);
  });
}
