import 'package:webvox/domain/entities/article.dart';
import 'package:webvox/domain/entities/title_group.dart';

abstract class ArticleRepository {
  Future<Article> fetchArticle(String url, {String? refererUrl});
  Future<List<Article>> getRecentArticles();
  Future<List<Article>> getBookmarks();
  Future<Article?> getCachedArticle(String url);
  Future<void> toggleBookmark(String articleId);
  Future<void> deleteArticle(String articleId);

  /// Prune pre-fetched articles that are not referenced by Recent or
  /// Bookmarks. Referenced content is kept permanently.
  Future<void> pruneOldArticles();

  /// Delete all stored article content except bookmarks.
  Future<int> clearCachedArticles();

  /// Returns every article stored locally, newest first.
  Future<List<Article>> getAllCached();

  /// Returns the distinct website domains known to the library.
  Future<List<String>> getWebsiteDomains();

  /// Mark an article as user-read so it appears in the recents list.
  Future<void> markArticleRead(String id);

  /// Mark the article as fully read (user navigated to the next page).
  Future<void> markArticleCompleted(String id);

  /// Returns true when [id] is the most-recently-read article AND incomplete.
  Future<bool> isLastUncompletedRead(String id);

  /// Remove an article from read history without deleting it from cache.
  Future<void> removeFromHistory(String id);

  // ─── Grouped queries ────────────────────────────────────────────────────

  /// Recent articles grouped by book/series title, newest-read first.
  Future<List<TitleGroup>> getRecentGrouped();

  /// Bookmarked articles grouped by book/series title.
  Future<List<TitleGroup>> getBookmarksGrouped();

  // ─── Title management ───────────────────────────────────────────────────

  Future<void> updateTitleName(String titleId, String name);
  Future<void> removeHistoryForTitle(String titleId);
  Future<void> removeBookmarksForTitle(String titleId);
}
