import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webvox/data/sources/remote/site_fetch_preference.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    SiteFetchPreference.resetCache();
  });

  test('sites are unknown until tested', () async {
    expect(
      await SiteFetchPreference.modeFor('example.com'),
      SiteFetchMode.unknown,
    );
  });

  test('remembers direct mode per host and persists it', () async {
    await SiteFetchPreference.remember('example.com', SiteFetchMode.direct);
    expect(
      await SiteFetchPreference.modeFor('example.com'),
      SiteFetchMode.direct,
    );

    // A fresh process (cache reset) reads the persisted value.
    SiteFetchPreference.resetCache();
    expect(
      await SiteFetchPreference.modeFor('example.com'),
      SiteFetchMode.direct,
    );
    expect(
      await SiteFetchPreference.modeFor('other.com'),
      SiteFetchMode.unknown,
    );
  });

  test('can downgrade a host to WebView-only', () async {
    await SiteFetchPreference.remember('example.com', SiteFetchMode.direct);
    await SiteFetchPreference.remember('example.com', SiteFetchMode.webView);
    expect(
      await SiteFetchPreference.modeFor('example.com'),
      SiteFetchMode.webView,
    );

    SiteFetchPreference.resetCache();
    expect(
      await SiteFetchPreference.modeFor('example.com'),
      SiteFetchMode.webView,
    );
  });

  test('lists sites and keeps a manual Auto/unknown override', () async {
    await SiteFetchPreference.setMode('b.com', SiteFetchMode.webView);
    await SiteFetchPreference.setMode('a.com', SiteFetchMode.direct);
    await SiteFetchPreference.setMode('c.com', SiteFetchMode.unknown);

    final sites = await SiteFetchPreference.all();
    expect(sites.map((s) => s.host), ['a.com', 'b.com', 'c.com']);
    expect(sites[0].mode, SiteFetchMode.direct);
    expect(sites[1].mode, SiteFetchMode.webView);
    expect(sites[2].mode, SiteFetchMode.unknown);

    // Auto overrides survive a restart instead of removing the site.
    SiteFetchPreference.resetCache();
    expect(await SiteFetchPreference.modeFor('c.com'), SiteFetchMode.unknown);
    expect((await SiteFetchPreference.all()).map((s) => s.host), [
      'a.com',
      'b.com',
      'c.com',
    ]);
  });
}
