class AppConstants {
  static const String dbName = 'web_reader.db';
  static const int dbVersion = 12;

  static const String prefTtsLanguage = 'tts_language';
  static const String prefTtsSpeed = 'tts_speed';
  static const String prefFontSize = 'font_size';
  static const String prefFontFamily = 'font_family';
  static const String prefLastArticleUrl = 'last_article_url';
  static const String prefAutoNext = 'auto_next';
  static const String prefAutoRead = 'auto_read';
  static const String prefTtsVoice = 'tts_voice';
  static const String prefTtsEngine = 'tts_engine';
  static const String prefThemeMode = 'theme_mode';

  // Highlight style prefs
  static const String prefParagraphHighlightColor = 'para_highlight_color';
  static const String prefParagraphHighlightBackground = 'para_highlight_bg';
  static const String prefParagraphHighlightDecoration = 'para_highlight_deco';
  static const String prefWordHighlightColor = 'word_highlight_color';
  static const String prefWordHighlightBackground = 'word_highlight_bg';
  static const String prefWordHighlightDecoration = 'word_highlight_deco';

  // Caching prefs
  static const String prefCachingEnabled = 'caching_enabled';
  static const String prefCacheInBackground = 'cache_in_background';

  // Screen prefs
  static const String prefKeepScreenOn = 'keep_screen_on';

  // Sleep timer prefs
  static const String prefSleepTimerEnabled = 'sleep_timer_enabled';
  static const String prefSleepTimerMinutes = 'sleep_timer_minutes';

  // Tutorial prefs
  static const String prefReaderTutorialCompleted =
      'reader_screen_tutorial_completed';

  // Backup prefs
  static const String prefBackupRestorePromptShown =
      'backup_restore_prompt_shown';

  static const String defaultTtsLanguage = 'en-US';
  static const double defaultTtsSpeed = 0.5;
  static const double defaultFontSize = 18.0;
  static const String defaultFontFamily = '';
  static const double minFontSize = 12.0;
  static const double maxFontSize = 30.0;
  static const bool defaultAutoNext = true;
  static const bool defaultAutoRead = false;
  static const String defaultThemeMode = 'system';
  static const String defaultTtsEngine = '';
  static const String googleTtsEngine = 'com.google.android.tts';
  static const bool defaultCachingEnabled = true;
  static const bool defaultCacheInBackground = false;

  /// Screens are allowed to sleep by default. Pages fetched through the
  /// WebView still hold the screen on while they load / need interaction.
  static const bool defaultKeepScreenOn = false;

  // Sleep timer defaults
  static const bool defaultSleepTimerEnabled = false;

  /// Last duration picked in the sleep-timer picker, in minutes.
  static const int defaultSleepTimerMinutes = 0;

  // Highlight style defaults
  static const int defaultParagraphHighlightColor = 0xFF2196F3; // Colors.blue
  static const int defaultWordHighlightColor = 0xFFB8860B; // dark golden yellow
  static const String defaultParagraphHighlightDecoration = 'none';
  static const String defaultWordHighlightDecoration = 'underline';

  /// Maximum number of pre-fetched pages kept beyond the pages referenced by
  /// Recent/Bookmarks. Referenced content is never pruned.
  static const int maxCachedArticles = 50;

  static const Duration fetchTimeout = Duration(seconds: 20);
}
