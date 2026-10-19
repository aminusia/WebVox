import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:webvox/core/constants/app_constants.dart';
import 'package:webvox/core/services/platform_service.dart';
import 'package:webvox/core/utils/html_parser.dart';
import 'package:webvox/data/sources/remote/direct_article_fetcher.dart';
import 'package:webvox/data/sources/remote/site_fetch_preference.dart';

class RemoteArticleSource {
  static const _novelArrowHeaders = {
    'accept': '*/*',
    'accept-language': 'en-US,en;q=0.9',
    'cache-control': 'no-cache',
    'cf-ipcountry': 'ID',
    'pragma': 'no-cache',
    'priority': 'u=1, i',
    'sec-ch-ua':
        '"Google Chrome";v="149", "Chromium";v="149", "Not)A;Brand";v="24"',
    'sec-ch-ua-mobile': '?0',
    'sec-ch-ua-platform': '"macOS"',
    'sec-fetch-dest': 'empty',
    'sec-fetch-mode': 'cors',
    'sec-fetch-site': 'same-origin',
    'x-client-platform': 'web-desktop',
    'x-device-type': 'desktop',
    'x-site-host': 'novelarrow.com',
    'x-track-reading-progress': 'false',
    'x-version-app': 'web-desktop',
    'User-Agent':
        'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) '
        'AppleWebKit/537.36 (KHTML, like Gecko) '
        'Chrome/149.0.0.0 Safari/537.36',
  };

  final HtmlParser _parser;
  final DirectArticleFetcher _directFetcher;

  RemoteArticleSource({HtmlParser? parser, DirectArticleFetcher? directFetcher})
    : _parser = parser ?? HtmlParser(),
      _directFetcher = directFetcher ?? DirectArticleFetcher();

  Future<({ParsedArticle article, String finalUrl})> fetch(
    String url, {
    String? refererUrl,
  }) async {
    final host = Uri.tryParse(url)?.host ?? '';
    final mode = await SiteFetchPreference.modeFor(host);

    // Fast path: fetch and parse the HTML directly. Sites remember whether
    // this works; if it does they skip the (much slower) WebView entirely.
    if (mode != SiteFetchMode.webView) {
      final direct = await _directFetcher.fetch(url, refererUrl: refererUrl);
      if (direct.ok) {
        if (mode != SiteFetchMode.direct) {
          await SiteFetchPreference.remember(host, SiteFetchMode.direct);
        }
        return (article: direct.article!, finalUrl: direct.finalUrl!);
      }
      if (direct.responded) {
        // The site answered, but the HTML had no usable article content
        // (CSR shell, anti-bot challenge, paywall…). Remember that this host
        // needs the WebView from now on.
        debugPrint('[fetch] Direct HTML unusable for $host — using WebView');
        await SiteFetchPreference.remember(host, SiteFetchMode.webView);
      } else {
        // Transient network failure — keep the remembered mode and let the
        // WebView handle this request.
        debugPrint('[fetch] Direct fetch failed for $host — using WebView');
      }
    } else {
      debugPrint(
        '[fetch] $host is marked WebView-only — skipping direct fetch',
      );
    }

    final fetched = await PlatformService.fetchWithWebView(
      url,
      refererUrl: refererUrl,
    );
    if (fetched == null || fetched.html.trim().isEmpty) {
      debugPrint(
        '[remove.fetch] WebView fetch returned empty content for $url',
      );
      throw Exception('Could not load content at $url');
    }
    debugPrint('[remove.fetch] WebView fetch returned ${fetched.html}');
    var article = _parser.parse(fetched.html, fetched.finalUrl);
    // The WebView may have returned the pre-hydration shell of a CSR/PWA site.
    // Retry once — by now the persistent WebView has likely hydrated the
    // article body (cookies/session are retained across calls).
    if (article.paragraphs.isEmpty) {
      debugPrint('[fetch] No paragraphs on first pass, retrying WebView fetch');
      final retry = await PlatformService.fetchWithWebView(
        url,
        refererUrl: refererUrl,
      );
      if (retry != null && retry.html.trim().isNotEmpty) {
        article = _parser.parse(retry.html, retry.finalUrl);
      }
    }
    if (article.paragraphs.isEmpty) {
      throw Exception('No readable content found at ${fetched.finalUrl}');
    }
    return (article: article, finalUrl: fetched.finalUrl);
  }

  /// Fetches a chapter from websites like novelarrow.com via their API.
  /// The refererUrl should be the previous chapter's web URL (not API URL).
  /// For the first chapter, refererUrl can be null.
  // ignore: unused_element
  Future<({ParsedArticle article, String finalUrl})> _fetchChapterWithAPI(
    String url, {
    String? refererUrl,
  }) async {
    debugPrint('[APIFetch] Fetching chapter: $url');
    debugPrint(
      '[APIFetch] refererUrl: ${refererUrl ?? "(none - first chapter)"}',
    );

    final uri = Uri.parse(url);
    final domain = uri.host;
    final pathSegments = uri.pathSegments;
    // Extract the novel slug and chapter slug from the URL
    // URL format: https://{domain}/chapter/<novel-slug>/<chapter-slug>
    // API format: https://{domain}/api-web/novels/<novel-slug>/chapters/<chapter-slug>
    if (pathSegments.length < 3 || pathSegments[0] != 'chapter') {
      debugPrint('[APIFetch] ERROR: Invalid chapter URL format: $url');
      throw Exception('Invalid chapter URL: $url');
    }
    final novelSlug = pathSegments[1];
    final chapterSlug = pathSegments[2];
    debugPrint(
      '[APIFetch] Parsed: novelSlug=$novelSlug, chapterSlug=$chapterSlug',
    );

    // Build the API URL
    final apiUrl =
        'https://$domain/api-web/novels/$novelSlug/chapters/$chapterSlug';
    debugPrint('[APIFetch] API URL: $apiUrl');

    // Build headers - use the previous chapter's web URL as referer
    // For the first chapter, refererUrl is null so we omit it (like the first fetch in the example)
    final headers = Map<String, String>.from(_novelArrowHeaders);
    if (refererUrl != null && refererUrl.trim().isNotEmpty) {
      // Convert chapter web URL to the format used as referer
      // The referer should be the web chapter URL, not API URL
      headers['Referer'] = refererUrl.trim();
      debugPrint('[APIFetch] Referer header set: ${refererUrl.trim()}');
    } else {
      debugPrint('[APIFetch] No Referer header (first chapter)');
    }

    final client = HttpClient();
    client.connectionTimeout = AppConstants.fetchTimeout;
    client.idleTimeout = AppConstants.fetchTimeout;

    try {
      debugPrint('[APIFetch] Creating HTTP request...');
      final request = await client
          .getUrl(Uri.parse(apiUrl))
          .timeout(AppConstants.fetchTimeout);
      request.followRedirects = true;
      request.maxRedirects = 10;

      headers.forEach((key, value) {
        request.headers.set(key, value);
      });
      debugPrint('[APIFetch] Headers set, sending request...');

      final response = await request.close().timeout(AppConstants.fetchTimeout);
      debugPrint(
        '[APIFetch] Response received: statusCode=${response.statusCode}',
      );

      if (response.statusCode < 200 || response.statusCode >= 300) {
        debugPrint('[APIFetch] ERROR: HTTP ${response.statusCode} for $apiUrl');
        throw Exception('HTTP ${response.statusCode}: failed to fetch $apiUrl');
      }

      final contentType = response.headers.contentType;
      final charset = contentType?.charset?.toLowerCase() ?? 'utf-8';
      debugPrint('[APIFetch] Content-Type: $contentType, charset: $charset');

      final bodyBytes = await response
          .expand((chunk) => chunk)
          .toList()
          .timeout(AppConstants.fetchTimeout);
      debugPrint('[APIFetch] Body bytes received: ${bodyBytes.length} bytes');
      final bytes = Uint8List.fromList(bodyBytes);

      final String body;
      if (charset == 'utf-8' || charset == 'utf8') {
        body = utf8.decode(bytes, allowMalformed: true);
      } else {
        body = latin1.decode(bytes);
      }
      debugPrint(
        '[APIFetch] Body decoded (first 500 chars): ${body.substring(0, body.length.clamp(0, 500))}',
      );

      // Parse the JSON response from the API
      final jsonData = jsonDecode(body) as Map<String, dynamic>;
      debugPrint('[APIFetch] JSON parsed, keys: ${jsonData.keys.join(", ")}');

      // The API returns chapter content at item.chapterInfo
      // Structure: { "item": { "chapterInfo": { "chapter_content": "...", "title": "...", "chapter_name": "Chapter 827 825: The Squad Gathers Together", "novel": {"novel_id": "sage-of-humanity", "novel_name": "Sage of Humanity"}, "chapter_id": "chapter-827-825-the-squad-gathers-together", "prevChapter": {"chapter_id": "...", "chapter_name": "..."}, "nextChapter": {"chapter_id": "...", "chapter_name": "..."} } } }
      final item = jsonData['item'] as Map<String, dynamic>?;
      final chapterInfo = item?['chapterInfo'] as Map<String, dynamic>?;
      if (chapterInfo == null) {
        debugPrint('[APIFetch] ERROR: chapterInfo not found in response');
        throw Exception('Invalid API response: missing chapterInfo');
      }
      debugPrint('[APIFetch] chapterInfo keys: ${chapterInfo.keys.join(", ")}');

      // Extract chapter name from chapter_name field (format: "Chapter N M: Name")
      final chapterNameRaw = chapterInfo['chapter_name'] as String?;
      final chapterName = chapterNameRaw?.split(':').last.trim() ?? 'Chapter';

      // Use novel_name from chapterInfo for the novel/series title (db.series.name)
      final seriesName = chapterInfo['novel_name'] as String?;

      final contentHtml =
          (chapterInfo['chapter_content'] as String? ??
              chapterInfo['content'] as String? ??
              '');
      debugPrint(
        '[APIFetch] Chapter name: $chapterName, Series name: $seriesName, Content HTML length: ${contentHtml.length}',
      );

      // Extract novel ID and chapter ID for building API URLs
      final novel = chapterInfo['novel'] as Map<String, dynamic>?;
      final novelId = novel?['novel_id'] as String?;
      final chapterId = chapterInfo['chapter_id'] as String?;
      debugPrint('[APIFetch] novelId: $novelId, chapterId: $chapterId');

      final prevChapter = chapterInfo['prevChapter'] as Map<String, dynamic>?;
      final nextChapter = chapterInfo['nextChapter'] as Map<String, dynamic>?;
      final prevChapterId = prevChapter?['chapter_id'] as String?;
      final nextChapterId = nextChapter?['chapter_id'] as String?;
      debugPrint(
        '[APIFetch] prevChapterId: $prevChapterId, nextChapterId: $nextChapterId',
      );

      // Build WEB URLs for prev/next navigation (so refererUrl passed to next fetch is correct web URL)
      // Web URL format: https://novelarrow.com/chapter/{novelId}/{chapterId}
      final String? prevUrl;
      if (novelId != null && prevChapterId != null) {
        prevUrl = 'https://novelarrow.com/chapter/$novelId/$prevChapterId';
      } else {
        prevUrl = null;
      }

      final String? nextUrl;
      if (novelId != null && nextChapterId != null) {
        nextUrl = 'https://novelarrow.com/chapter/$novelId/$nextChapterId';
      } else {
        nextUrl = null;
      }

      // Parse the HTML content using the existing HTML parser
      final finalUrl = 'https://novelarrow.com/chapter/$novelId/$chapterId';
      debugPrint('[APIFetch] Parsing HTML content...');
      var article = _parser.parse(contentHtml, finalUrl);
      debugPrint('[APIFetch] Parsed paragraphs: ${article.paragraphs.length}');
      article = ParsedArticle(
        title:
            chapterName, // Use extracted chapter name (e.g., "The Squad Gathers Together")
        paragraphs: article.paragraphs,
        author: article.author,
        language: article.language,
        estimatedReadTime: article.estimatedReadTime,
        prevUrl: prevUrl,
        nextUrl: nextUrl,
        homeUrl: 'https://novelarrow.com/novel/$novelSlug',
        seriesName: seriesName,
      );

      if (article.paragraphs.isEmpty) {
        debugPrint('[APIFetch] ERROR: No readable content found after parsing');
        throw Exception('No readable content found at $finalUrl');
      }
      debugPrint(
        '[APIFetch] SUCCESS: Chapter fetched, ${article.paragraphs.length} paragraphs',
      );
      return (article: article, finalUrl: finalUrl);
    } catch (e, st) {
      debugPrint('[APIFetch] ERROR: $e');
      debugPrint('[APIFetch] Stack trace: $st');
      rethrow;
    } finally {
      client.close(force: false);
    }
  }
}
