import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';
import 'package:webvox/core/utils/title_extractor.dart';
import 'package:webvox/data/database/app_database.dart';
import 'package:webvox/domain/entities/article.dart';
import 'package:webvox/domain/entities/title_group.dart';

class LocalArticleSource {
  Future<Database> get _db => AppDatabase.instance.database;

  static const _uuid = Uuid();

  // Columns shared by all queries that need bookmark status via LEFT JOIN.
  static const _cols = '''
    a.id, a.url, a.title, a.content, a.author, a.language,
    a.estimated_read_time, a.created_at,
    a.prev_url, a.next_url, a.home_url,
    a.series_id,
    CASE WHEN b.id IS NOT NULL THEN 1 ELSE 0 END AS is_bookmarked
  ''';

  /// Returns the series_id for the given article URL + title, creating the
  /// website and/or series record if they don't exist yet.
  /// If [seriesName] is provided (e.g., from novelarrow.com API), it's used as the
  /// series name instead of extracting from article title.
  Future<String> _resolveOrCreateSeriesId(
    Database db,
    String url,
    String articleTitle, {
    String? seriesName,
  }) async {
    final domain = TitleExtractor.extractDomain(url);
    // Use seriesName if provided (e.g., from API), otherwise extract from article title
    final sName = seriesName ?? TitleExtractor.extractBookTitle(articleTitle);

    // Find or create website row.
    final wsRows = await db.query(
      'websites',
      columns: ['id'],
      where: 'domain = ?',
      whereArgs: [domain],
      limit: 1,
    );
    final String websiteId;
    if (wsRows.isNotEmpty) {
      websiteId = wsRows.first['id'] as String;
    } else {
      websiteId = _uuid.v4();
      await db.insert('websites', {
        'id': websiteId,
        'domain': domain,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
    }

    // Find or create series row.
    final sRows = await db.query(
      'series',
      columns: ['id'],
      where: 'name = ? AND website_id = ?',
      whereArgs: [sName, websiteId],
      limit: 1,
    );
    if (sRows.isNotEmpty) {
      return sRows.first['id'] as String;
    }
    final seriesId = _uuid.v4();
    await db.insert('series', {
      'id': seriesId,
      'name': sName,
      'website_id': websiteId,
      'created_at': DateTime.now().millisecondsSinceEpoch,
    });
    return seriesId;
  }

  Future<void> insertOrUpdate(Article article) async {
    try {
      final db = await _db;
      final seriesId = await _resolveOrCreateSeriesId(
        db,
        article.url,
        article.title,
        seriesName: _lastPathSegmentOrNull(article.homeUrl),
      );
      final map = {
        ...article.toMap(),
        'series_id': seriesId,
        'opened_url': article.openedUrl,
      };
      await db.insert(
        'articles',
        map,
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
      await db.update(
        'articles',
        map,
        where: 'url = ?',
        whereArgs: [article.url],
      );
    } catch (e, st) {
      debugPrint(
        '[LocalArticleSource] insertOrUpdate failed for ${article.url}: $e\n$st',
      );
      rethrow;
    }
  }

  /// Returns the last non-empty path segment of [url], or null if the URL has
  /// no path (e.g. a bare domain like "https://novelhi.com/"). Used to derive
  /// a series name from the home URL; null falls back to the article title.
  static String? _lastPathSegmentOrNull(String? url) {
    if (url == null || url.isEmpty) return null;
    final uri = Uri.tryParse(url);
    if (uri == null) return null;
    final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    return segments.isNotEmpty ? segments.last : null;
  }

  Future<Article?> findByUrl(String url) async {
    try {
      final db = await _db;
      final rows = await db.rawQuery(
        '''
        SELECT $_cols
        FROM articles a
        LEFT JOIN bookmarks b ON b.article_id = a.id
        WHERE a.url = ?
        LIMIT 1
        ''',
        [url],
      );
      if (rows.isEmpty) return null;
      return Article.fromMap(rows.first);
    } catch (e, st) {
      debugPrint('[LocalArticleSource] findByUrl failed (url=$url): $e\n$st');
      rethrow;
    }
  }

  Future<Article?> findById(String id) async {
    try {
      final db = await _db;
      final rows = await db.rawQuery(
        '''
        SELECT $_cols
        FROM articles a
        LEFT JOIN bookmarks b ON b.article_id = a.id
        WHERE a.id = ?
        LIMIT 1
        ''',
        [id],
      );
      if (rows.isEmpty) return null;
      return Article.fromMap(rows.first);
    } catch (e, st) {
      debugPrint('[LocalArticleSource] findById failed (id=$id): $e\n$st');
      rethrow;
    }
  }

  /// Shared column list (excluding created_at) that builds an Article from a
  /// bookmark/read_history row, falling back to the cached `articles` row when
  /// present. This keeps Recent and Bookmarks entries alive even after the
  /// stored article itself is gone.
  ///
  /// Content is intentionally not loaded here: lists only need metadata, and
  /// stored contents are now kept indefinitely, so loading them would grow the
  /// list payload without bound. The reader loads content on demand.
  static const _colsDecoupled = '''
    COALESCE(MAX(a.id), src.article_id) AS id,
    COALESCE(MAX(a.url), src.url) AS url,
    COALESCE(MAX(a.title), src.title) AS title,
    '' AS content,
    MAX(a.author) AS author,
    COALESCE(MAX(a.language), 'en-US') AS language,
    COALESCE(MAX(a.estimated_read_time), 0) AS estimated_read_time,
    MAX(a.prev_url) AS prev_url,
    MAX(a.next_url) AS next_url,
    MAX(a.home_url) AS home_url,
    COALESCE(MAX(a.series_id), src.series_id) AS series_id
  ''';

  /// Metadata-only columns for queries that list stored articles.
  static const _colsList = '''
    a.id, a.url, a.title, '' AS content, a.author, a.language,
    a.estimated_read_time, a.created_at,
    a.prev_url, a.next_url, a.home_url,
    a.series_id,
    CASE WHEN b.id IS NOT NULL THEN 1 ELSE 0 END AS is_bookmarked
  ''';

  Future<List<Article>> getRecent() async {
    try {
      final db = await _db;
      final rows = await db.rawQuery('''
        SELECT $_colsDecoupled,
               COALESCE(MAX(a.created_at), MAX(src.read_at)) AS created_at,
               MAX(CASE WHEN b.id IS NOT NULL THEN 1 ELSE 0 END) AS is_bookmarked
        FROM read_history src
        LEFT JOIN articles a ON a.id = src.article_id
        LEFT JOIN bookmarks b ON b.article_id = src.article_id
        GROUP BY src.url
        ORDER BY MAX(src.read_at) DESC
        ''');
      return rows.map(Article.fromMap).toList();
    } catch (e, st) {
      debugPrint('[LocalArticleSource] getRecent failed: $e\n$st');
      rethrow;
    }
  }

  Future<List<Article>> getBookmarks() async {
    try {
      final db = await _db;
      final rows = await db.rawQuery('''
        SELECT $_colsDecoupled,
               COALESCE(MAX(a.created_at), MAX(src.bookmarked_at)) AS created_at,
               1 AS is_bookmarked
        FROM bookmarks src
        LEFT JOIN articles a ON a.id = src.article_id
        GROUP BY src.url
        ORDER BY MAX(src.bookmarked_at) DESC
        ''');
      return rows.map(Article.fromMap).toList();
    } catch (e, st) {
      debugPrint('[LocalArticleSource] getBookmarks failed: $e\n$st');
      rethrow;
    }
  }

  Future<void> updateBookmark(String id, {required bool isBookmarked}) async {
    try {
      final db = await _db;
      if (isBookmarked) {
        // The bookmarks table stores title/url/series_id independently of the
        // articles table (migration v11), so populate them here from the article.
        final article = await findById(id);
        await db.insert('bookmarks', {
          'id': id,
          'article_id': id,
          'series_id': article?.seriesId,
          'title': article?.title ?? '',
          'url': article?.openedUrl ?? article?.url ?? '',
          'bookmarked_at': DateTime.now().millisecondsSinceEpoch,
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
      } else {
        await db.delete('bookmarks', where: 'article_id = ?', whereArgs: [id]);
      }
    } catch (e, st) {
      debugPrint(
        '[LocalArticleSource] updateBookmark failed (id=$id, isBookmarked=$isBookmarked): $e\n$st',
      );
      rethrow;
    }
  }

  Future<void> markUserRead(String id) async {
    try {
      final db = await _db;
      // The read_history table stores title/url/series_id independently of the
      // articles table (migration v11), so populate them here from the article.
      final article = await findById(id);
      final now = DateTime.now().millisecondsSinceEpoch;
      await db.insert(
        'read_history',
        {
          'id': id,
          'article_id': id,
          'series_id': article?.seriesId,
          'title': article?.title ?? '',
          'url': article?.openedUrl ?? article?.url ?? '',
          'read_at': now,
          'is_completed': 0,
        },
        conflictAlgorithm:
            ConflictAlgorithm
                .ignore, // don't reset completion if already recorded
      );
      // Always bump read_at so it bubbles to top in history.
      await db.rawUpdate(
        'UPDATE read_history SET read_at = ? WHERE article_id = ?',
        [now, id],
      );
      // Drop stale rows for the same URL whose article row no longer exists
      // (e.g. content cleared by an older cache eviction). Without this the
      // Recent list keeps a dangling entry that can never resolve content.
      final storedUrl = article?.openedUrl ?? article?.url;
      if (storedUrl != null) {
        await db.rawDelete(
          '''
          DELETE FROM read_history
          WHERE url = ?
            AND id <> ?
            AND article_id NOT IN (SELECT id FROM articles)
          ''',
          [storedUrl, id],
        );
      }
    } catch (e, st) {
      debugPrint('[LocalArticleSource] markUserRead failed (id=$id): $e\n$st');
      rethrow;
    }
  }

  Future<void> markCompleted(String id) async {
    try {
      final db = await _db;
      await db.rawUpdate(
        'UPDATE read_history SET is_completed = 1 WHERE article_id = ?',
        [id],
      );
    } catch (e, st) {
      debugPrint('[LocalArticleSource] markCompleted failed (id=$id): $e\n$st');
      rethrow;
    }
  }

  /// Returns true when [id] is the most-recently-read article AND it has
  /// not been marked as completed (i.e. the user didn't reach the next page).
  Future<bool> isLastUncompletedRead(String id) async {
    try {
      final db = await _db;
      final rows = await db.rawQuery(
        'SELECT article_id, is_completed FROM read_history ORDER BY read_at DESC LIMIT 1',
      );
      if (rows.isEmpty) return false;
      final lastId = rows.first['article_id'] as String?;
      final isCompleted = (rows.first['is_completed'] as int? ?? 0) == 1;
      return lastId == id && !isCompleted;
    } catch (e, st) {
      debugPrint(
        '[LocalArticleSource] isLastUncompletedRead failed (id=$id): $e\n$st',
      );
      rethrow;
    }
  }

  Future<void> removeFromHistory(String id) async {
    try {
      final db = await _db;
      await db.delete('read_history', where: 'article_id = ?', whereArgs: [id]);
    } catch (e, st) {
      debugPrint(
        '[LocalArticleSource] removeFromHistory failed (id=$id): $e\n$st',
      );
      rethrow;
    }
  }

  Future<void> delete(String id) async {
    try {
      final db = await _db;
      await db.delete('articles', where: 'id = ?', whereArgs: [id]);
      await db.delete(
        'reading_states',
        where: 'article_id = ?',
        whereArgs: [id],
      );
      await db.delete('bookmarks', where: 'article_id = ?', whereArgs: [id]);
      await db.delete('read_history', where: 'article_id = ?', whereArgs: [id]);
    } catch (e, st) {
      debugPrint('[LocalArticleSource] delete failed (id=$id): $e\n$st');
      rethrow;
    }
  }

  Future<int> count() async {
    try {
      final db = await _db;
      final result = await db.rawQuery('SELECT COUNT(*) as cnt FROM articles');
      return (result.first['cnt'] as int?) ?? 0;
    } catch (e, st) {
      debugPrint('[LocalArticleSource] count failed: $e\n$st');
      rethrow;
    }
  }

  /// Deletes pre-fetched articles that are not referenced by read history or
  /// bookmarks, keeping the newest [keepCount] of them.
  ///
  /// Articles backing a Recent or Bookmarks entry are never deleted here:
  /// their content must stay available so older entries don't reopen blank.
  Future<void> pruneUnreferenced(int keepCount) async {
    try {
      final db = await _db;
      await db.rawDelete(
        '''
        DELETE FROM articles
        WHERE id IN (
          SELECT a.id FROM articles a
          WHERE NOT EXISTS (
            SELECT 1 FROM bookmarks b WHERE b.article_id = a.id
          )
          AND NOT EXISTS (
            SELECT 1 FROM read_history rh WHERE rh.article_id = a.id
          )
          ORDER BY a.created_at ASC
          LIMIT MAX(0,
            (SELECT COUNT(*) FROM articles a2
              WHERE NOT EXISTS (
                SELECT 1 FROM bookmarks b2 WHERE b2.article_id = a2.id
              )
              AND NOT EXISTS (
                SELECT 1 FROM read_history rh2 WHERE rh2.article_id = a2.id
              )
            ) - ?
          )
        )
        ''',
        [keepCount],
      );
      // Clean up orphaned reading_states for deleted articles.
      await db.rawDelete(
        'DELETE FROM reading_states WHERE article_id NOT IN (SELECT id FROM articles)',
      );
    } catch (e, st) {
      debugPrint(
        '[LocalArticleSource] pruneUnreferenced failed '
        '(keepCount=$keepCount): $e\n$st',
      );
      rethrow;
    }
    // NOTE: read_history rows are intentionally preserved. They are decoupled
    // from the articles table (they store their own title/url/series_id), so
    // the Recent list must survive pruning.
  }

  /// Delete all non-bookmarked articles. Returns the number of rows deleted.
  /// Only deletes from articles table (stored content). Does NOT touch
  /// read_history or bookmarks.
  Future<int> deleteNonBookmarked() async {
    try {
      final db = await _db;
      final count = await db.rawDelete('''
        DELETE FROM articles
        WHERE NOT EXISTS (
          SELECT 1 FROM bookmarks b WHERE b.article_id = articles.id
        )
        ''');
      // Clean up orphaned reading_states for deleted articles
      await db.rawDelete(
        'DELETE FROM reading_states WHERE article_id NOT IN (SELECT id FROM articles)',
      );
      return count;
    } catch (e, st) {
      debugPrint('[LocalArticleSource] deleteNonBookmarked failed: $e\n$st');
      rethrow;
    }
  }

  /// Clear all stored article content except bookmarks (from articles table
  /// only). Does NOT touch read_history (recent list).
  /// Returns the number of rows deleted.
  Future<int> clearCachedArticles() async {
    try {
      final db = await _db;
      final count = await db.rawDelete('''
        DELETE FROM articles
        WHERE NOT EXISTS (
          SELECT 1 FROM bookmarks b WHERE b.article_id = articles.id
        )
        ''');
      // Clean up orphaned reading_states
      await db.rawDelete(
        'DELETE FROM reading_states WHERE article_id NOT IN (SELECT id FROM articles)',
      );
      return count;
    } catch (e, st) {
      debugPrint('[LocalArticleSource] clearCachedArticles failed: $e\n$st');
      rethrow;
    }
  }

  /// Returns all stored articles ordered by creation date descending (no
  /// limit). Content is omitted — use [findById]/[findByUrl] to load it.
  Future<List<Article>> getAll() async {
    try {
      final db = await _db;
      final rows = await db.rawQuery('''
        SELECT $_colsList
        FROM articles a
        LEFT JOIN bookmarks b ON b.article_id = a.id
        ORDER BY a.created_at DESC
        ''');
      return rows.map(Article.fromMap).toList();
    } catch (e, st) {
      debugPrint('[LocalArticleSource] getAll failed: $e\n$st');
      rethrow;
    }
  }

  // ─── Grouped queries ────────────────────────────────────────────────────

  /// Recent: all series that have at least one read-history entry, ordered by
  /// most-recently read first. Sourced from `read_history` directly so entries
  /// survive even when the cached `articles` row has been pruned/cleared.
  Future<List<TitleGroup>> getRecentGrouped() async {
    try {
      final db = await _db;
      final seriesRows = await db.rawQuery('''
            SELECT rh.series_id AS series_id,
                   COALESCE(s.display_name, s.name, 'Uncategorized') AS series_name,
                   COALESCE(w.domain, '') AS website_domain,
                   MAX(rh.read_at) AS last_read_at
            FROM read_history rh
            LEFT JOIN series s ON s.id = rh.series_id
            LEFT JOIN websites w ON w.id = s.website_id
            GROUP BY rh.series_id, s.name, w.domain
            ORDER BY last_read_at DESC
          ''');

      final groups = <TitleGroup>[];
      for (final sr in seriesRows) {
        final seriesId = sr['series_id'] as String?;
        final articleRows = await db.rawQuery('''
                SELECT $_colsDecoupled,
                       COALESCE(MAX(a.created_at), MAX(src.read_at)) AS created_at,
                       MAX(CASE WHEN b.id IS NOT NULL THEN 1 ELSE 0 END) AS is_bookmarked
                FROM read_history src
                LEFT JOIN articles a ON a.id = src.article_id
                LEFT JOIN bookmarks b ON b.article_id = src.article_id
                ${seriesId == null ? 'WHERE src.series_id IS NULL' : 'WHERE src.series_id = ?'}
                GROUP BY src.url
                ORDER BY MAX(src.read_at) DESC, COALESCE(MAX(a.created_at), MAX(src.read_at)) DESC
              ''', seriesId == null ? const [] : [seriesId]);
        groups.add(
          TitleGroup(
            titleId: seriesId ?? '',
            titleName: sr['series_name'] as String,
            websiteDomain: sr['website_domain'] as String,
            articles: articleRows.map(Article.fromMap).toList(),
          ),
        );
      }
      return groups;
    } catch (e, st) {
      debugPrint('[LocalArticleSource] getRecentGrouped failed: $e\n$st');
      rethrow;
    }
  }

  /// Bookmarked articles grouped by series, ordered by most-recently-bookmarked first.
  /// Sourced from `bookmarks` directly so entries survive article-cache clearing.
  Future<List<TitleGroup>> getBookmarksGrouped() async {
    try {
      final db = await _db;
      final seriesRows = await db.rawQuery('''
            SELECT bk.series_id AS series_id,
                   COALESCE(s.display_name, s.name, 'Uncategorized') AS series_name,
                   COALESCE(w.domain, '') AS website_domain,
                   MAX(bk.bookmarked_at) AS last_bookmarked_at
            FROM bookmarks bk
            LEFT JOIN series s ON s.id = bk.series_id
            LEFT JOIN websites w ON w.id = s.website_id
            GROUP BY bk.series_id, s.name, w.domain
            ORDER BY last_bookmarked_at DESC
          ''');

      final groups = <TitleGroup>[];
      for (final sr in seriesRows) {
        final seriesId = sr['series_id'] as String?;
        final articleRows = await db.rawQuery('''
                SELECT $_colsDecoupled,
                       COALESCE(MAX(a.created_at), MAX(src.bookmarked_at)) AS created_at,
                       1 AS is_bookmarked
                FROM bookmarks src
                LEFT JOIN articles a ON a.id = src.article_id
                ${seriesId == null ? 'WHERE src.series_id IS NULL' : 'WHERE src.series_id = ?'}
                GROUP BY src.url
                ORDER BY MAX(src.bookmarked_at) DESC
              ''', seriesId == null ? const [] : [seriesId]);
        groups.add(
          TitleGroup(
            titleId: seriesId ?? '',
            titleName: sr['series_name'] as String,
            websiteDomain: sr['website_domain'] as String,
            articles: articleRows.map(Article.fromMap).toList(),
          ),
        );
      }
      return groups;
    } catch (e, st) {
      debugPrint('[LocalArticleSource] getBookmarksGrouped failed: $e\n$st');
      rethrow;
    }
  }

  // ─── Series management ───────────────────────────────────────────────────

  Future<void> updateSeriesName(String seriesId, String name) async {
    try {
      final db = await _db;
      await db.update(
        'series',
        {'display_name': name},
        where: 'id = ?',
        whereArgs: [seriesId],
      );
    } catch (e, st) {
      debugPrint(
        '[LocalArticleSource] updateSeriesName failed (seriesId=$seriesId): $e\n$st',
      );
      rethrow;
    }
  }

  /// Remove all read_history rows for [seriesId] (decoupled from articles) and
  /// delete the stored content for that series unless it is still referenced
  /// by a bookmark or another history entry.
  ///
  /// An empty [seriesId] targets the "Uncategorized" group (NULL series_id).
  Future<void> removeHistoryForSeries(String seriesId) async {
    final uncategorized = seriesId.isEmpty;
    final matchSeries = uncategorized ? 'series_id IS NULL' : 'series_id = ?';
    final keepOtherHistory =
        uncategorized ? 'rh.series_id IS NOT NULL' : 'rh.series_id IS NOT ?';
    final seriesArgs = uncategorized ? const <Object?>[] : [seriesId];
    final keepOtherHistoryArgs = uncategorized ? const <Object?>[] : [seriesId];

    try {
      final db = await _db;

      await db.transaction((txn) async {
        // Delete content of the articles backing this title's history first —
        // their history rows are about to be removed. Bookmarked articles and
        // articles referenced by another title's history are preserved.
        await txn.rawDelete(
          '''
          DELETE FROM articles
          WHERE id IN (
            SELECT article_id FROM read_history
            WHERE $matchSeries AND article_id IS NOT NULL
          )
          AND NOT EXISTS (
            SELECT 1 FROM bookmarks b WHERE b.article_id = articles.id
          )
          AND NOT EXISTS (
            SELECT 1 FROM read_history rh
            WHERE rh.article_id = articles.id AND $keepOtherHistory
          )
          ''',
          [...seriesArgs, ...keepOtherHistoryArgs],
        );

        // Remove the history entries themselves.
        await txn.rawDelete(
          'DELETE FROM read_history WHERE $matchSeries',
          seriesArgs,
        );

        // Also drop pre-fetched (never-read) articles of this title.
        await txn.rawDelete('''
          DELETE FROM articles
          WHERE $matchSeries
          AND NOT EXISTS (
            SELECT 1 FROM bookmarks b WHERE b.article_id = articles.id
          )
          AND NOT EXISTS (
            SELECT 1 FROM read_history rh WHERE rh.article_id = articles.id
          )
          ''', seriesArgs);

        // Clean up orphaned reading_states.
        await txn.rawDelete(
          'DELETE FROM reading_states WHERE article_id NOT IN (SELECT id FROM articles)',
        );
      });
    } catch (e, st) {
      debugPrint(
        '[LocalArticleSource] removeHistoryForSeries failed '
        '(seriesId=$seriesId): $e\n$st',
      );
      rethrow;
    }
  }

  /// Returns the distinct website domains stored in the library, sorted.
  Future<List<String>> getWebsiteDomains() async {
    try {
      final db = await _db;
      final rows = await db.query(
        'websites',
        columns: ['domain'],
        orderBy: 'domain ASC',
      );
      return rows
          .map((row) => row['domain'] as String? ?? '')
          .where((domain) => domain.isNotEmpty)
          .toList();
    } catch (e, st) {
      debugPrint('[LocalArticleSource] getWebsiteDomains failed: $e\n$st');
      return const [];
    }
  }

  /// Remove all bookmark rows for [seriesId] (decoupled from articles) and
  /// delete the stored content for that series unless it is still referenced
  /// by read history or another bookmark.
  ///
  /// An empty [seriesId] targets the "Uncategorized" group (NULL series_id).
  Future<void> removeBookmarksForSeries(String seriesId) async {
    final uncategorized = seriesId.isEmpty;
    final matchSeries = uncategorized ? 'series_id IS NULL' : 'series_id = ?';
    final seriesArgs = uncategorized ? const <Object?>[] : [seriesId];

    try {
      final db = await _db;

      await db.transaction((txn) async {
        // Delete content of the bookmarked articles first — their bookmark
        // rows are about to be removed. Content still referenced by history is
        // preserved.
        await txn.rawDelete('''
          DELETE FROM articles
          WHERE id IN (
            SELECT article_id FROM bookmarks
            WHERE $matchSeries AND article_id IS NOT NULL
          )
          AND NOT EXISTS (
            SELECT 1 FROM read_history rh WHERE rh.article_id = articles.id
          )
          ''', seriesArgs);

        // Remove the bookmark entries themselves.
        await txn.rawDelete(
          'DELETE FROM bookmarks WHERE $matchSeries',
          seriesArgs,
        );

        // Also drop pre-fetched (never-read) articles of this title.
        await txn.rawDelete('''
          DELETE FROM articles
          WHERE $matchSeries
          AND NOT EXISTS (
            SELECT 1 FROM bookmarks b WHERE b.article_id = articles.id
          )
          AND NOT EXISTS (
            SELECT 1 FROM read_history rh WHERE rh.article_id = articles.id
          )
          ''', seriesArgs);

        // Clean up orphaned reading_states.
        await txn.rawDelete(
          'DELETE FROM reading_states WHERE article_id NOT IN (SELECT id FROM articles)',
        );
      });
    } catch (e, st) {
      debugPrint(
        '[LocalArticleSource] removeBookmarksForSeries failed '
        '(seriesId=$seriesId): $e\n$st',
      );
      rethrow;
    }
  }
}
