import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// How a website's article HTML should be fetched.
enum SiteFetchMode {
  /// Not tested yet — try the direct HTTP path first.
  unknown,

  /// Direct HTTP + HTML parsing works; prefer it.
  direct,

  /// Direct HTTP does not yield readable article content; always use WebView.
  webView,
}

/// Remembers, per website host, whether article content can be fetched
/// directly with an HTTP request ("grep" path) or whether the site requires a
/// WebView (CSR/PWA pages, anti-bot challenges, paywalls, …).
///
/// This lets the app use the fast direct path for sites that work with it and
/// skip straight to the WebView for sites that don't.
class SiteFetchPreference {
  static const _prefKey = 'site_fetch_modes';

  static Map<String, SiteFetchMode>? _cache;

  static Future<Map<String, SiteFetchMode>> _load() async {
    final cached = _cache;
    if (cached != null) return cached;

    final map = <String, SiteFetchMode>{};
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_prefKey);
    if (raw != null && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          decoded.forEach((key, value) {
            final mode = switch (value) {
              'direct' => SiteFetchMode.direct,
              'webview' => SiteFetchMode.webView,
              _ => SiteFetchMode.unknown,
            };
            map['$key'] = mode;
          });
        }
      } catch (e) {
        debugPrint('[SiteFetchPreference] Could not decode modes: $e');
      }
    }
    _cache = map;
    return map;
  }

  /// Returns the remembered mode for [host], or [SiteFetchMode.unknown].
  static Future<SiteFetchMode> modeFor(String host) async {
    if (host.isEmpty) return SiteFetchMode.unknown;
    final map = await _load();
    return map[host] ?? SiteFetchMode.unknown;
  }

  /// All websites with a remembered mode (including "auto"/unknown).
  static Future<List<({String host, SiteFetchMode mode})>> all() async {
    final map = await _load();
    final sites =
        map.entries
            .where((entry) => entry.key.isNotEmpty)
            .map((entry) => (host: entry.key, mode: entry.value))
            .toList()
          ..sort((a, b) => a.host.compareTo(b.host));
    return sites;
  }

  /// Explicitly sets the mode for [host] (manual override in Settings).
  static Future<void> setMode(String host, SiteFetchMode mode) async {
    if (host.isEmpty) return;
    final map = await _load();
    if (map[host] == mode) return;
    map[host] = mode;
    await _persist(map);
    debugPrint('[SiteFetchPreference] $host → ${mode.name}');
  }

  /// Remembers the automatically detected mode for [host].
  static Future<void> remember(String host, SiteFetchMode mode) async {
    await setMode(host, mode);
  }

  static Future<void> _persist(Map<String, SiteFetchMode> map) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _prefKey,
      jsonEncode(
        map.map(
          (key, value) => MapEntry(key, switch (value) {
            SiteFetchMode.direct => 'direct',
            SiteFetchMode.webView => 'webview',
            SiteFetchMode.unknown => 'unknown',
          }),
        ),
      ),
    );
  }

  @visibleForTesting
  static void resetCache() => _cache = null;
}
