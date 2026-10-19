import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:webvox/data/sources/remote/direct_article_fetcher.dart';

String _articleHtml({int paragraphs = 8, int wordsPerParagraph = 40}) {
  final body =
      List.generate(
        paragraphs,
        (i) => '<p>${List.filled(wordsPerParagraph, 'word$i').join(' ')}</p>',
      ).join();
  return '''
<!DOCTYPE html>
<html lang="en">
<head>
  <title>Example Chapter</title>
  <link rel="next" href="https://example.com/book_2.html">
</head>
<body>
  <article><h1>Example Chapter</h1>$body</article>
</body>
</html>
''';
}

void main() {
  test(
    'returns a parsed article when direct HTML has enough content',
    () async {
      final client = MockClient(
        (request) async => http.Response(
          _articleHtml(),
          200,
          headers: {'content-type': 'text/html; charset=utf-8'},
        ),
      );
      final fetcher = DirectArticleFetcher(client: client);

      final result = await fetcher.fetch('https://example.com/book_1.html');

      expect(result.ok, isTrue);
      expect(result.article!.paragraphs, isNotEmpty);
      expect(result.article!.nextUrl, 'https://example.com/book_2.html');
      expect(result.finalUrl, 'https://example.com/book_1.html');
      expect(result.responded, isTrue);
    },
  );

  test('rejects a shell page with too little content', () async {
    final client = MockClient(
      (request) async => http.Response(
        '<html><body><div id="app">Loading…</div></body></html>',
        200,
        headers: {'content-type': 'text/html; charset=utf-8'},
      ),
    );
    final fetcher = DirectArticleFetcher(client: client);

    final result = await fetcher.fetch('https://example.com/book_1.html');

    expect(result.ok, isFalse);
    expect(result.responded, isTrue);
  });

  test('rejects Cloudflare challenge pages even when they have text', () async {
    final client = MockClient(
      (request) async => http.Response(
        '<html><body><div id="cf-browser-verification">'
        '${_articleHtml()}</div></body></html>',
        200,
        headers: {'content-type': 'text/html; charset=utf-8'},
      ),
    );
    final fetcher = DirectArticleFetcher(client: client);

    final result = await fetcher.fetch('https://example.com/book_1.html');

    expect(result.ok, isFalse);
    expect(result.responded, isTrue);
  });

  test('reports network errors as not responded (transient)', () async {
    final client = MockClient((request) async => throw Exception('offline'));
    final fetcher = DirectArticleFetcher(client: client);

    final result = await fetcher.fetch('https://example.com/book_1.html');

    expect(result.ok, isFalse);
    expect(result.responded, isFalse);
  });
}
