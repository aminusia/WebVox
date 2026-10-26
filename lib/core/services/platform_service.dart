import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Provides access to platform-specific functionality via MethodChannels.
class PlatformService {
  static const _channel = MethodChannel('app.alkyo.webreader/system');

  static bool get _isAndroid => defaultTargetPlatform == TargetPlatform.android;

  /// Enables or disables `FLAG_KEEP_SCREEN_ON` on the main window.
  ///
  /// This carries the user's manual "Keep screen on" setting only: the native
  /// side additionally holds the flag while a page is being loaded through the
  /// WebView (Cloudflare verification needs the screen awake). Articles fetched
  /// through the grep (direct HTTP) path never ask for it.
  static Future<void> setKeepScreenOn(bool enabled) async {
    if (!_isAndroid) return;
    try {
      await _channel.invokeMethod<void>('setKeepScreenOn', {
        'enabled': enabled,
      });
    } on PlatformException {
      // Silently ignore — the flag is a nicety, never a requirement.
    }
  }

  /// Asks for the Android 12+ Bluetooth permission the sleep timer needs in
  /// order to switch Bluetooth off later. Returns true when already granted.
  static Future<bool> requestBluetoothPermission() async {
    if (!_isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('requestBluetoothPermission') ??
          false;
    } on PlatformException {
      return false;
    }
  }

  /// Turns Bluetooth off when the sleep timer fires.
  ///
  /// Best effort only: Android 13+ forbids third-party apps from toggling
  /// Bluetooth, so the native side returns `false` there. Errors are swallowed
  /// because the sleep timer must finish its other steps regardless.
  static Future<bool> disableBluetooth() async {
    if (!_isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('disableBluetooth') ?? false;
    } on PlatformException {
      return false;
    }
  }

  /// Opens the Android Text-to-Speech system settings screen.
  /// No-op on non-Android platforms.
  static Future<void> openTtsSettings() async {
    if (!_isAndroid) return;
    try {
      await _channel.invokeMethod<void>('openTtsSettings');
    } on PlatformException {
      // Silently ignore if not available on this device.
    }
  }

  /// Renders a URL in an Android WebView and returns the hydrated document HTML.
  /// Returns null on non-Android platforms or when rendering is unavailable.
  static Future<String?> renderUrlToHtml(
    String url, {
    String? refererUrl,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    if (!_isAndroid) return null;

    try {
      return await _channel.invokeMethod<String>('renderUrlToHtml', {
        'url': url,
        if (refererUrl != null && refererUrl.trim().isNotEmpty)
          'refererUrl': refererUrl.trim(),
        'timeoutMillis': timeout.inMilliseconds,
      });
    } on PlatformException {
      return null;
    }
  }

  /// Shows a full-screen interactive WebView dialog so the user can solve a
  /// Cloudflare challenge or interact with a CSR/PWA site.
  /// Returns the final page HTML after the user taps "Done", or null if
  /// the dialog was dismissed without completing.
  static Future<String?> showInteractiveWebView(
    String url, {
    String? refererUrl,
  }) async {
    if (!_isAndroid) return null;
    try {
      return await _channel.invokeMethod<String>('showInteractiveWebView', {
        'url': url,
        if (refererUrl != null && refererUrl.trim().isNotEmpty)
          'refererUrl': refererUrl.trim(),
      });
    } on PlatformException {
      return null;
    }
  }

  /// Fetches a URL using a persistent WebView that maintains cookies and
  /// session state across requests. Automatically handles Cloudflare
  /// challenges by surfacing the WebView for user interaction, then hides
  /// it again once the real page loads.
  ///
  /// Returns `({html, finalUrl})` or `null` when the fetch was cancelled
  /// or the platform is not Android.
  static Future<({String html, String finalUrl})?> fetchWithWebView(
    String url, {
    String? refererUrl,
  }) async {
    if (!_isAndroid) return null;
    try {
      final raw = await _channel
          .invokeMethod<Map<Object?, Object?>>('fetchWithWebView', {
            'url': url,
            if (refererUrl != null && refererUrl.trim().isNotEmpty)
              'refererUrl': refererUrl.trim(),
          });
      if (raw == null) return null;
      final html = raw['html'] as String?;
      final finalUrl = raw['finalUrl'] as String? ?? url;
      if (html == null || html.isEmpty) return null;
      // Backstop: never return a Cloudflare interstitial to the reader.
      if (looksLikeCloudflareInterstitial(html)) {
        debugPrint(
          '[PlatformService] Rejecting CF interstitial HTML for $finalUrl',
        );
        return null;
      }
      return (html: html, finalUrl: finalUrl);
    } on PlatformException {
      return null;
    }
  }

  // ─── Backup & restore ──────────────────────────────────────────────────

  /// Opens the system folder picker so the user can choose a persistent
  /// backup folder. Returns the selected folder's display name, or null when
  /// the picker was cancelled / unavailable.
  static Future<String?> pickBackupFolder() async {
    if (!_isAndroid) return null;
    try {
      final raw = await _channel.invokeMapMethod<Object?, Object?>(
        'pickBackupFolder',
      );
      if (raw == null) return null;
      return raw['folderName'] as String?;
    } on PlatformException {
      return null;
    }
  }

  /// Returns the current backup configuration and last-backup timestamp.
  static Future<({bool hasFolder, String folderName, int lastBackupMillis})>
  getBackupInfo() async {
    if (!_isAndroid) {
      return (hasFolder: false, folderName: '', lastBackupMillis: 0);
    }
    try {
      final raw = await _channel.invokeMapMethod<Object?, Object?>(
        'getBackupInfo',
      );
      return (
        hasFolder: raw?['hasFolder'] as bool? ?? false,
        folderName: raw?['folderName'] as String? ?? '',
        lastBackupMillis: (raw?['lastBackupMillis'] as num?)?.toInt() ?? 0,
      );
    } on PlatformException {
      return (hasFolder: false, folderName: '', lastBackupMillis: 0);
    }
  }

  /// Creates a backup immediately. Returns the backup file name on success.
  static Future<String?> backupNow() async {
    if (!_isAndroid) return null;
    try {
      final raw = await _channel.invokeMapMethod<Object?, Object?>('backupNow');
      if (raw == null || raw['error'] != null) return null;
      return raw['name'] as String?;
    } on PlatformException {
      return null;
    }
  }

  /// Lists backup archives found in the selected folder, newest first.
  static Future<List<({String name, int time, int size})>> listBackups() async {
    if (!_isAndroid) return const [];
    try {
      final raw = await _channel.invokeListMethod<Object?>('listBackups');
      return (raw ?? const [])
          .whereType<Map<Object?, Object?>>()
          .map(
            (m) => (
              name: m['name'] as String? ?? '',
              time: (m['time'] as num?)?.toInt() ?? 0,
              size: (m['size'] as num?)?.toInt() ?? 0,
            ),
          )
          .where((b) => b.name.isNotEmpty)
          .toList();
    } on PlatformException {
      return const [];
    }
  }

  /// Restores the named backup. On success the native layer restarts the app
  /// so the restored database and preferences are loaded.
  static Future<bool> restoreBackup(String name) async {
    if (!_isAndroid) return false;
    try {
      final raw = await _channel.invokeMapMethod<Object?, Object?>(
        'restoreBackup',
        {'name': name},
      );
      return raw != null && raw['error'] == null;
    } on PlatformException {
      return false;
    }
  }

  /// Returns true if the HTML looks like a Cloudflare challenge/interstitial
  /// page (e.g. "Verification successful. Waiting for … to respond") that
  /// must never be rendered as the article. This is a last-resort backstop
  /// in case the native layer still passes one through.
  ///
  /// Only unambiguous challenge markers are checked. Generic prose ("just a
  /// moment", "waiting for … to respond") and the word "cloudflare" appear on
  /// normal pages (novel prose + the Cloudflare analytics beacon), so matching
  /// those wrongly discarded valid chapters and made the cache retry the same
  /// chapter forever.
  static bool looksLikeCloudflareInterstitial(String html) {
    final lower = html.toLowerCase();
    return lower.contains('cf-browser-verification') ||
        lower.contains('cf-challenge-running') ||
        lower.contains('cf-challenge-form') ||
        lower.contains('cf-chl-widget') ||
        lower.contains('__cf_chl') ||
        lower.contains('challenges.cloudflare.com/turnstile');
  }
}
