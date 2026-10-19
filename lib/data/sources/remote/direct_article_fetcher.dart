import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:webvox/core/constants/app_constants.dart';
import 'package:webvox/core/services/platform_service.dart';
import 'package:webvox/core/utils/html_parser.dart';

/// Outcome of a direct (non-WebView) article fetch.
class DirectFetchResult {
  /// Parsed article when usable direct content was found.
  final ParsedArticle? article;

  /// Final URL after redirects, when a response was received.
  final String? finalUrl;

  /// True when the server returned an HTTP response, even if it had no usable
  /// article content. False for connection/timeout errors, which are
  /// transient and should not change the remembered site mode.
  final bool responded;

  const DirectFetchResult({
    this.article,
    this.finalUrl,
    required this.responded,
  });

  bool get ok => article != null;
}

/// Fetches and parses article HTML directly over HTTP — the fast path used
/// before falling back to the WebView.
class DirectArticleFetcher {
  /// A page must contain at least this many words to count as an article.
  /// Below this it is treated as a CSR shell / challenge / paywall page.
  static const int minContentWords = 200;

  static const Map<String, String> _headers = {
    'Accept':
        'text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,'
        'image/webp,image/apng,*/*;q=0.8',
    'Accept-Language': 'en-US,en;q=0.9',
    'Cache-Control': 'no-cache',
    'Pragma': 'no-cache',
    'Upgrade-Insecure-Requests': '1',
    'Sec-Fetch-Dest': 'document',
    'Sec-Fetch-Mode': 'navigate',
    'Sec-Fetch-Site': 'same-origin',
    'User-Agent':
        'Mozilla/5.0 (Linux; Android 10; K) '
        'AppleWebKit/537.36 (KHTML, like Gecko) '
        'Chrome/150.0.0.0 Mobile Safari/537.36',
  };

  final HtmlParser _parser;
  final http.Client _client;

  DirectArticleFetcher({HtmlParser? parser, http.Client? client})
    : _parser = parser ?? HtmlParser(),
      _client = client ?? http.Client();

  Future<DirectFetchResult> fetch(String url, {String? refererUrl}) async {
    final http.StreamedResponse response;
    try {
      final request = http.Request('GET', Uri.parse(url));
      request.headers.addAll(_headers);
      if (refererUrl != null && refererUrl.trim().isNotEmpty) {
        request.headers['Referer'] = refererUrl.trim();
      }
      response = await _client.send(request).timeout(AppConstants.fetchTimeout);
    } catch (e) {
      debugPrint('[DirectFetch] Network error for $url: $e');
      return const DirectFetchResult(responded: false);
    }

    try {
      final bytes = await response.stream.toBytes().timeout(
        AppConstants.fetchTimeout,
      );
      if (response.statusCode < 200 || response.statusCode >= 300) {
        debugPrint('[DirectFetch] HTTP ${response.statusCode} for $url');
        return const DirectFetchResult(responded: true);
      }

      final body = _decode(bytes, response.headers['content-type']);
      final finalUrl = response.request?.url.toString() ?? url;
      if (PlatformService.looksLikeCloudflareInterstitial(body)) {
        debugPrint('[DirectFetch] Cloudflare challenge detected for $url');
        return const DirectFetchResult(responded: true);
      }

      final article = _parser.parse(body, finalUrl);
      final words = _wordCount(article.paragraphs);
      if (words < minContentWords) {
        debugPrint(
          '[DirectFetch] Only $words words for $url — no usable content',
        );
        return const DirectFetchResult(responded: true);
      }

      debugPrint(
        '[DirectFetch] Content OK for $url '
        '(${article.paragraphs.length} paragraphs, $words words)',
      );
      return DirectFetchResult(
        article: article,
        finalUrl: finalUrl,
        responded: true,
      );
    } catch (e) {
      debugPrint('[DirectFetch] Failed to read response for $url: $e');
      return const DirectFetchResult(responded: true);
    }
  }

  static int _wordCount(List<String> paragraphs) {
    var total = 0;
    for (final paragraph in paragraphs) {
      total +=
          paragraph
              .split(RegExp(r'\s+'))
              .where((word) => word.isNotEmpty)
              .length;
    }
    return total;
  }

  static String _decode(List<int> bytes, String? contentType) {
    final charsetMatch = RegExp(
      r'charset=([^;]+)',
      caseSensitive: false,
    ).firstMatch(contentType ?? '');
    final charset = charsetMatch?.group(1)?.trim().toLowerCase() ?? 'utf-8';
    if (charset == 'utf-8' || charset == 'utf8') {
      return utf8.decode(bytes, allowMalformed: true);
    }
    try {
      return latin1.decode(bytes);
    } catch (_) {
      return utf8.decode(bytes, allowMalformed: true);
    }
  }
}
