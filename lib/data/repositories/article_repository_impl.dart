import 'package:uuid/uuid.dart';
import 'package:webvox/core/constants/app_constants.dart';
import 'package:webvox/data/sources/local/local_article_source.dart';
import 'package:webvox/data/sources/remote/remote_article_source.dart';
import 'package:webvox/domain/entities/article.dart';
import 'package:webvox/domain/entities/title_group.dart';
import 'package:webvox/domain/repositories/article_repository.dart';

class ArticleRepositoryImpl implements ArticleRepository {
  final LocalArticleSource _local;
  final RemoteArticleSource _remote;
  final Uuid _uuid;

  ArticleRepositoryImpl({
    LocalArticleSource? local,
    RemoteArticleSource? remote,
  }) : _local = local ?? LocalArticleSource(),
       _remote = remote ?? RemoteArticleSource(),
       _uuid = const Uuid();

  @override
  Future<Article> fetchArticle(String url, {String? refererUrl}) async {
    final cached = await _local.findByUrl(url);
    if (cached != null) {
      // Update createdAt so re-accessed articles bubble up in the recent list.
      final refreshed = Article(
        id: cached.id,
        url: cached.url,
        title: cached.title,
        content: cached.content,
        author: cached.author,
        language: cached.language,
        estimatedReadTime: cached.estimatedReadTime,
        isBookmarked: cached.isBookmarked,
        createdAt: DateTime.now().millisecondsSinceEpoch,
        prevUrl: cached.prevUrl,
        nextUrl: cached.nextUrl,
        homeUrl: cached.homeUrl,
        seriesId: cached.seriesId,
        openedUrl: cached.openedUrl ?? url,
        isCached: true,
      );
      await _local.insertOrUpdate(refreshed);
      return refreshed;
    }

    final result = await _remote.fetch(url, refererUrl: refererUrl);
    final finalUrl = result.finalUrl;
    final parsed = result.article;

    // If the URL redirected, check whether the destination is already cached.
    if (finalUrl != url) {
      final cachedFinal = await _local.findByUrl(finalUrl);
      if (cachedFinal != null) {
        final refreshed = Article(
          id: cachedFinal.id,
          url: cachedFinal.url,
          title: cachedFinal.title,
          content: cachedFinal.content,
          author: cachedFinal.author,
          language: cachedFinal.language,
          estimatedReadTime: cachedFinal.estimatedReadTime,
          isBookmarked: cachedFinal.isBookmarked,
          createdAt: DateTime.now().millisecondsSinceEpoch,
          prevUrl: cachedFinal.prevUrl,
          nextUrl: cachedFinal.nextUrl,
          homeUrl: cachedFinal.homeUrl,
          seriesId: cachedFinal.seriesId,
          openedUrl: cachedFinal.openedUrl ?? url,
          isCached: true,
        );
        await _local.insertOrUpdate(refreshed);
        return refreshed;
      }
    }

    final article = Article(
      id: _uuid.v4(),
      url: finalUrl,
      title: parsed.title,
      content: parsed.content,
      author: parsed.author,
      language: parsed.language,
      estimatedReadTime: parsed.estimatedReadTime,
      isBookmarked: false,
      createdAt: DateTime.now().millisecondsSinceEpoch,
      prevUrl: parsed.prevUrl,
      nextUrl: parsed.nextUrl,
      homeUrl: parsed.homeUrl,
      seriesId:
          parsed.seriesName != null
              ? null
              : null, // seriesId will be resolved in insertOrUpdate via homeUrl
      // Preserve the originally-requested URL so redirects (shared short /
      // tracking links) are recorded and displayed as the link the user opened.
      openedUrl: finalUrl == url ? null : url,
    );

    await _local.insertOrUpdate(article);
    await pruneOldArticles();
    return article;
  }

  @override
  Future<List<String>> getWebsiteDomains() => _local.getWebsiteDomains();

  @override
  Future<List<Article>> getRecentArticles() => _local.getRecent();

  @override
  Future<List<Article>> getBookmarks() => _local.getBookmarks();

  @override
  Future<Article?> getCachedArticle(String url) => _local.findByUrl(url);

  @override
  Future<void> toggleBookmark(String articleId) async {
    final article = await _local.findById(articleId);
    if (article == null) return;
    await _local.updateBookmark(articleId, isBookmarked: !article.isBookmarked);
  }

  @override
  Future<void> deleteArticle(String articleId) => _local.delete(articleId);

  @override
  Future<void> pruneOldArticles() async {
    // Only pre-fetched articles are prunable; content referenced by Recent or
    // Bookmarks must stay so those entries never reopen blank.
    await _local.pruneUnreferenced(AppConstants.maxCachedArticles);
  }

  @override
  Future<int> clearCachedArticles() => _local.clearCachedArticles();

  @override
  Future<List<Article>> getAllCached() => _local.getAll();

  @override
  Future<void> markArticleRead(String id) => _local.markUserRead(id);

  @override
  Future<void> markArticleCompleted(String id) => _local.markCompleted(id);

  @override
  Future<bool> isLastUncompletedRead(String id) =>
      _local.isLastUncompletedRead(id);

  @override
  Future<void> removeFromHistory(String id) => _local.removeFromHistory(id);

  @override
  Future<List<TitleGroup>> getRecentGrouped() => _local.getRecentGrouped();

  @override
  Future<List<TitleGroup>> getBookmarksGrouped() =>
      _local.getBookmarksGrouped();

  @override
  Future<void> updateTitleName(String titleId, String name) =>
      _local.updateSeriesName(titleId, name);

  @override
  Future<void> removeHistoryForTitle(String titleId) =>
      _local.removeHistoryForSeries(titleId);

  @override
  Future<void> removeBookmarksForTitle(String titleId) =>
      _local.removeBookmarksForSeries(titleId);
}
