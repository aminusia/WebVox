import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:webvox/core/theme/app_theme.dart';
import 'package:webvox/domain/entities/article.dart';
import 'package:webvox/domain/entities/reading_state.dart';
import 'package:webvox/domain/repositories/reading_state_repository.dart';
import 'package:webvox/presentation/providers/article_reader_notifier.dart';
import 'package:webvox/presentation/providers/providers.dart';
import 'package:webvox/presentation/providers/tts_notifier.dart';
import 'package:webvox/presentation/widgets/article_content_widget.dart';
import 'package:webvox/presentation/widgets/reader_tutorial_overlay.dart';
import 'package:webvox/presentation/widgets/sleep_timer_fab.dart';
import 'package:webvox/presentation/widgets/tts_control_bar.dart';

class ReaderScreen extends ConsumerStatefulWidget {
  final Article article;

  /// When true the saved reading position is ignored and reading starts
  /// from the very beginning (used when navigating to prev/next pages).
  final bool resetProgress;

  const ReaderScreen({
    super.key,
    required this.article,
    this.resetProgress = false,
  });

  @override
  ConsumerState<ReaderScreen> createState() => _ReaderScreenState();
}

class _ReaderScreenState extends ConsumerState<ReaderScreen>
    with WidgetsBindingObserver {
  late final ScrollController _scroll;

  /// Paragraph GlobalKeys — recreated whenever the article changes.
  late List<GlobalKey> _paragraphKeys;

  /// Article ID currently reflected by [_paragraphKeys]; used to detect change.
  String? _keysArticleId;

  /// Last scroll fraction (0–1); updated on every scroll, used for dispose save.
  double _scrollFraction = 0;

  /// Cached references used in [_bestEffortSaveOnDispose] where ref is unsafe.
  late ReadingStateRepository _readingStateRepoCache;
  TtsState? _lastTtsState;
  ArticleReaderState? _lastReaderState;

  /// Key to access [ArticleContentWidgetState.ensureWordVisible].
  final _contentKey = GlobalKey<ArticleContentWidgetState>();

  /// Key to access [_ScrollToTopButtonState.animateOut].
  final _scrollToTopButtonKey = GlobalKey<_ScrollToTopButtonState>();

  /// Whether the TTS bar was expanded when the current pointer went down.
  bool _barExpandedOnPointerDown = false;

  // ── Paragraph-tap overlay ─────────────────────────────────────────────────
  int? _overlayParagraphIndex;
  OverlayEntry? _playOverlayEntry;
  GlobalKey<_PlayHereOverlayState>? _playOverlayKey;

  // ── Scroll-to-top button animation state ─────────────────────────────────────
  bool _scrollToTopAnimatingOut = false;

  // ── Tutorial ─────────────────────────────────────────────────────────────────
  /// GlobalKeys for the tutorial balloon targets.
  final _bookmarkKey = GlobalKey();
  final _ttsToggleKey = GlobalKey();
  final _voiceKey = GlobalKey();
  final _readKey = GlobalKey();

  ReaderTutorialController? _tutorialController;

  // ── Init / Dispose ──────────────────────────────────────────────────────────

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _scroll = ScrollController();
    _readingStateRepoCache = ref.read(readingStateRepositoryProvider);

    final article = widget.article;
    _paragraphKeys = List.generate(
      article.paragraphs.length,
      (_) => GlobalKey(),
    );
    _keysArticleId = article.id;

    // Defer to post-frame: modifying provider state during initState (which runs
    // inside the widget-tree build pass) throws a Riverpod assertion error.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ref
          .read(articleReaderProvider.notifier)
          .initWithArticle(article, resetProgress: widget.resetProgress);

      // Start tutorial if first time.
      _startTutorialIfFirstTime();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _tutorialController?.cancelIfRunning();
    _bestEffortSaveOnDispose();
    _playOverlayEntry?.remove();
    _playOverlayEntry = null;
    _scroll.dispose();
    super.dispose();
  }

  /// Save reading state using only cached values because ref.read() is unsafe
  /// once the element is being torn down.
  void _bestEffortSaveOnDispose() {
    final readerState = _lastReaderState;
    if (readerState == null) return;
    final article = readerState.article;
    if (article == null) return;
    final ttsState = _lastTtsState;
    _readingStateRepoCache.saveReadingState(
      ReadingState(
        articleId: article.id,
        scrollPosition: _scrollFraction,
        lastReadIndex:
            (ttsState?.isActive ?? false)
                ? ttsState!.currentIndex
                : readerState.highlightedIndex,
        lastWordOffset:
            (ttsState?.isActive ?? false)
                ? ttsState!.wordStart.clamp(0, 9999)
                : readerState.savedWordOffset,
      ),
    );
  }

  /// Called by [_ScrollToTopButton] when its out-animation completes.
  void onScrollToTopButtonAnimatedOut() {
    setState(() {
      _scrollToTopAnimatingOut = false;
    });
  }

  /// Leave the reader and return to the home screen, regardless of how many
  /// routes are stacked above it. The reader is a leaf screen, so going back
  /// to an intermediate list would be surprising.
  void _goHome() {
    if (!mounted) return;
    final notifier = ref.read(articleReaderProvider.notifier);
    notifier.cancelAutoNext();
    notifier.saveState(scrollFraction: _scrollFraction);
    Navigator.of(context).popUntil((route) => route.isFirst);
  }

  // ── Tutorial helpers ────────────────────────────────────────────────────────

  void _startTutorialIfFirstTime() {
    if (!mounted) return;
    _tutorialController = ReaderTutorialController(
      context: context,
      onShowOverlay: (entry) {
        if (mounted) Overlay.of(context).insert(entry);
      },
      onRemoveOverlay: () {},
      getTargetBox: _getTutorialTargetBox,
      onOpenTtsBar: () async {
        final currentShowTts = ref.read(articleReaderProvider).showTts;
        if (!currentShowTts) {
          ref.read(articleReaderProvider.notifier).setShowTts(true);
          // Wait for the TTS bar to appear.
          await Future.delayed(const Duration(milliseconds: 350));
        }
        // The voice control lives in the expanded rows of the bar.
        if (!ref.read(ttsBarExpandedProvider)) {
          ref.read(ttsBarExpandedProvider.notifier).state = true;
          await Future.delayed(const Duration(milliseconds: 350));
        }
      },
      isTtsBarOpen:
          () =>
              ref.read(articleReaderProvider).showTts &&
              ref.read(ttsBarExpandedProvider),
    );
    _tutorialController!.checkShouldShow();
  }

  RenderBox? _getTutorialTargetBox(ReaderTutorialStep step) {
    late final GlobalKey key;
    switch (step) {
      case ReaderTutorialStep.bookmark:
        key = _bookmarkKey;
      case ReaderTutorialStep.toggleTtsBar:
        key = _ttsToggleKey;
      case ReaderTutorialStep.voiceSelection:
        key = _voiceKey;
      case ReaderTutorialStep.readArticle:
        key = _readKey;
    }
    final ctx = key.currentContext;
    if (ctx == null) return null;
    return ctx.findRenderObject() as RenderBox?;
  }

  // ── App lifecycle (delegated to notifier) ───────────────────────────────────

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final notifier = ref.read(articleReaderProvider.notifier);
    if (state == AppLifecycleState.resumed) {
      ref.read(sleepTimerProvider.notifier).refresh();
      notifier.onAppResumed();
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      final cacheInBackground =
          ref.read(settingsProvider).valueOrNull?.cacheInBackground ?? false;
      notifier.onAppPaused(cacheInBackground: cacheInBackground);
    }
  }

  // ── Scroll helpers ──────────────────────────────────────────────────────────

  void _onScroll() {
    if (_scroll.hasClients && _scroll.position.maxScrollExtent > 0) {
      _scrollFraction = _scroll.offset / _scroll.position.maxScrollExtent;
    }
    ref
        .read(articleReaderProvider.notifier)
        .saveState(scrollFraction: _scrollFraction);

    if (_scroll.hasClients) {
      final screenHeight = MediaQuery.of(context).size.height;
      ref
          .read(articleReaderProvider.notifier)
          .setScrollTopVisibility(_scroll.offset > screenHeight * 1.5);
    }
  }

  void _scrollToTop() {
    if (_scroll.hasClients) {
      _scroll.animateTo(
        0,
        duration: const Duration(milliseconds: 500),
        curve: Curves.easeOut,
      );
    }
  }

  void _scrollToParagraph(int index) {
    if (!_scroll.hasClients || index < 0 || index >= _paragraphKeys.length) {
      return;
    }
    final key = _paragraphKeys[index];
    if (key.currentContext == null) return;
    Scrollable.ensureVisible(
      key.currentContext!,
      duration: const Duration(milliseconds: 400),
      curve: Curves.easeOut,
      alignment: 0.3,
    );
  }

  // ── User interactions ───────────────────────────────────────────────────────

  void _onParagraphTapped(int paragraphIndex) {
    // A tap on the article text while the TTS bar is expanded only collapses
    // the bar (on pointer down, before this handler runs) — it must not open
    // the "read here" overlay too. The flag is captured on pointer down so the
    // gesture is judged by the state it started in.
    final barWasExpanded = _barExpandedOnPointerDown;
    _barExpandedOnPointerDown = false;
    if (barWasExpanded || ref.read(ttsBarExpandedProvider)) return;

    if (_playOverlayEntry != null) {
      if (_overlayParagraphIndex == paragraphIndex) {
        // Same paragraph tapped again — dismiss overlay.
        _dismissPlayOverlay();
        return;
      }
      // Different paragraph — remove current overlay immediately, show new one.
      _playOverlayEntry!.remove();
      _playOverlayEntry = null;
      _overlayParagraphIndex = null;
      _playOverlayKey = null;
    }
    _showPlayOverlay(paragraphIndex);
  }

  void _showPlayOverlay(int paragraphIndex) {
    if (paragraphIndex < 0 || paragraphIndex >= _paragraphKeys.length) return;
    final key = _paragraphKeys[paragraphIndex];
    if (key.currentContext == null) return;
    final renderBox = key.currentContext!.findRenderObject() as RenderBox?;
    if (renderBox == null) return;
    final offset = renderBox.localToGlobal(Offset.zero);
    final width = renderBox.size.width;

    _overlayParagraphIndex = paragraphIndex;
    _playOverlayKey = GlobalKey<_PlayHereOverlayState>();

    _playOverlayEntry = OverlayEntry(
      builder:
          (_) => _PlayHereOverlay(
            key: _playOverlayKey,
            anchorOffset: offset,
            anchorWidth: width,
            onDismissed: () {
              _playOverlayEntry?.remove();
              _playOverlayEntry = null;
              _overlayParagraphIndex = null;
              _playOverlayKey = null;
            },
            onPlay: () => _executePlayFromParagraph(paragraphIndex),
          ),
    );
    Overlay.of(context).insert(_playOverlayEntry!);
  }

  void _dismissPlayOverlay() {
    _playOverlayKey?.currentState?.animateOut();
  }

  void _executePlayFromParagraph(int paragraphIndex) {
    final ttsNotifier = ref.read(ttsProvider.notifier);
    ttsNotifier.cancelScheduledPlay();
    if (ref.read(ttsProvider).isActive) ttsNotifier.stop();

    ref
        .read(articleReaderProvider.notifier)
        .setHighlightedIndex(paragraphIndex);
    _scrollToParagraph(paragraphIndex);

    final article = ref.read(articleReaderProvider).article;
    if (article == null) return;
    ttsNotifier.schedulePlayFromWord(
      paragraphs: article.paragraphs,
      paragraphIndex: paragraphIndex,
      charOffset: 0,
      language: article.language,
      articleTitle: article.title,
    );
  }

  Future<void> _navigateToUrl(
    String? url, {
    bool resetProgress = false,
    bool markCurrentCompleted = false,
  }) async {
    if (url == null || url.isEmpty) return;
    try {
      await ref
          .read(articleReaderProvider.notifier)
          .loadUrl(
            url,
            resetProgress: resetProgress,
            markCurrentCompleted: markCurrentCompleted,
          );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Failed to load: $e')));
    }
  }

  Future<void> _refreshPage() async {
    try {
      await ref.read(articleReaderProvider.notifier).refreshCurrentArticle();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Failed to refresh: $e')));
    }
  }

  Future<void> _showUrlEditor(Article article) async {
    final controller = TextEditingController(text: article.url);
    final newUrl = await showDialog<String>(
      context: context,
      builder:
          (ctx) => AlertDialog(
            title: Row(
              children: [
                const Expanded(
                  child: Text(
                    'Open URL',
                    style: TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w500,
                      color: AppColors.primaryColor,
                    ),
                  ),
                ),
                if (controller.text.isNotEmpty)
                  IconButton(
                    icon: const Icon(Icons.copy, color: AppColors.onBar),
                    tooltip: 'Copy URL',
                    onPressed: () {
                      Clipboard.setData(
                        ClipboardData(text: controller.text.trim()),
                      );
                      ScaffoldMessenger.of(ctx).showSnackBar(
                        const SnackBar(content: Text('URL copied')),
                      );
                    },
                  ),
                if (controller.text.isNotEmpty)
                  IconButton(
                    icon: const Icon(Icons.share, color: AppColors.onBar),
                    tooltip: 'Share URL',
                    onPressed: () {
                      Share.share(controller.text.trim());
                      Navigator.of(ctx).pop();
                    },
                  ),
              ],
            ),
            content: TextField(
              controller: controller,
              autofocus: true,
              keyboardType: TextInputType.url,
              textInputAction: TextInputAction.go,
              decoration: const InputDecoration(
                hintText: 'https://…',
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.all(Radius.circular(30)),
                ),
              ),
              onSubmitted: (v) => Navigator.of(ctx).pop(v.trim()),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(ctx).pop(controller.text.trim()),
                child: const Text('Go'),
              ),
            ],
          ),
    );
    // Defer dispose until after dialog close animation to avoid
    // "TextEditingController used after dispose" errors.
    WidgetsBinding.instance.addPostFrameCallback((_) => controller.dispose());

    if (newUrl == null || newUrl.isEmpty || newUrl == article.url) return;
    if (!mounted) return;

    var url = newUrl;
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      url = 'https://$url';
    }
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.hasAuthority) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Invalid URL')));
      return;
    }

    // Show the loading snackbar before any async work that uses `context`.
    final loadingSnack = ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Loading…'),
        duration: Duration(seconds: 60),
      ),
    );

    // Record this URL as the one the user opened (openedUrl) so a redirected
    // link is stored/displayed as the link they actually entered.
    await ref.read(settingsRepositoryProvider).setLastArticleUrl(url);
    try {
      await ref.read(articleReaderProvider.notifier).loadUrl(url);
      loadingSnack.close();
    } catch (e) {
      if (!mounted) return;
      loadingSnack.close();
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Failed to load: $e')));
    }
  }

  // ── Build ───────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final readerState = ref.watch(articleReaderProvider);
    final ttsState = ref.watch(ttsProvider);

    // Cache for dispose-time best-effort save.
    _lastReaderState = readerState;
    _lastTtsState = ttsState;

    // ── React to article changes: regenerate paragraph keys ──────────────────
    ref.listen(articleReaderProvider.select((s) => s.article?.id), (
      prevId,
      nextId,
    ) {
      if (nextId == null || nextId == _keysArticleId) return;
      final article = ref.read(articleReaderProvider).article!;
      setState(() {
        _paragraphKeys = List.generate(
          article.paragraphs.length,
          (_) => GlobalKey(),
        );
        _keysArticleId = nextId;
      });
    });

    // ── Restore scroll position when notifier signals it ─────────────────────
    ref.listen(articleReaderProvider.select((s) => s.savedScrollPosition), (
      _,
      next,
    ) {
      if (next == null) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scroll.hasClients) {
          final max = _scroll.position.maxScrollExtent;
          _scroll.jumpTo(next > 0 && max > 0 ? next * max : 0);
        }
        ref.read(articleReaderProvider.notifier).clearSavedScrollPosition();
      });
    });

    // ── Scroll to paragraph when highlighted index changes ───────────────────
    // When TTS is playing, skip paragraph-level scroll — the word-level
    // ensureWordVisible listener fires immediately after and scrolls directly
    // to the highlighted word, avoiding a double-animation (scroll up to
    // paragraph top, then scroll down to word).
    ref.listen(articleReaderProvider.select((s) => s.highlightedIndex), (
      prev,
      next,
    ) {
      if (prev != null && prev != next && !ref.read(ttsProvider).isPlaying) {
        _scrollToParagraph(next);
      }
    });

    // ── Ensure the active TTS word stays inside the viewport ─────────────────
    // Fires only when playing; selects -1 when paused to suppress no-op calls.
    ref.listen(ttsProvider.select((s) => s.isPlaying ? s.wordStart : -1), (
      _,
      next,
    ) {
      if (next >= 0) _contentKey.currentState?.ensureWordVisible();
    });

    // ── Animate out scroll-to-top button when hidden ───────────────────────────
    ref.listen(articleReaderProvider.select((s) => s.showScrollToTop), (
      prev,
      next,
    ) {
      if (prev == true && next == false) {
        setState(() {
          _scrollToTopAnimatingOut = true;
        });
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _scrollToTopButtonKey.currentState?.animateOut();
        });
      }
    });

    // ── Show "auto-continued" snackbar (one-shot) ────────────────────────────
    // ref.listen(articleReaderProvider.select((s) => s.showAutoNextSnackbar), (
    //   _,
    //   show,
    // ) {
    //   if (!show || _isInBackground) return;
    //   ref.read(articleReaderProvider.notifier).clearAutoNextSnackbar();
    //   WidgetsBinding.instance.addPostFrameCallback((_) {
    //     if (!mounted) return;
    //     ScaffoldMessenger.of(context).showSnackBar(
    //       const SnackBar(
    //         content: Text('Automatically continued to next page'),
    //         duration: Duration(seconds: 3),
    //       ),
    //     );
    //   });
    // });

    final article = readerState.article;
    if (article == null) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }

    final settingsAsync = ref.watch(settingsProvider);
    final settingsVal = settingsAsync.valueOrNull;
    final fontSize = settingsVal?.fontSize ?? 18.0;
    final fontFamily = settingsVal?.fontFamily ?? '';
    final sleepTimerEnabled = settingsVal?.sleepTimerEnabled ?? false;
    final paragraphHighlightStyle =
        settingsVal != null
            ? HighlightStyle.fromSettings(
              colorValue: settingsVal.paragraphHighlightColor,
              backgroundValue: settingsVal.paragraphHighlightBackground,
              decoration: settingsVal.paragraphHighlightDecoration,
            )
            : HighlightStyle.defaultParagraph;
    final wordHighlightStyle =
        settingsVal != null
            ? HighlightStyle.fromSettings(
              colorValue: settingsVal.wordHighlightColor,
              backgroundValue: settingsVal.wordHighlightBackground,
              decoration: settingsVal.wordHighlightDecoration,
            )
            : HighlightStyle.defaultWord;

    final paragraphs = article.paragraphs;

    // If the paragraph count changed (e.g. article reloaded in place), grow
    // the key list so it always matches paragraphs.length.
    if (_paragraphKeys.length != paragraphs.length) {
      _paragraphKeys = List.generate(paragraphs.length, (_) => GlobalKey());
    }

    final isLoading = readerState.isLoading;
    final isBookmarked = readerState.isBookmarked;
    final showTts = readerState.showTts;
    final showScrollToTop = readerState.showScrollToTop;
    final highlightedIndex = readerState.highlightedIndex;
    final savedWordOffset = readerState.savedWordOffset;

    return PopScope(
      // The reader always exits to the home screen, never to an intermediate
      // route, so system back is handled here instead of popping one route.
      canPop: false,
      onPopInvokedWithResult: (didPop, __) {
        if (didPop) return;
        _goHome();
      },
      child: Scaffold(
        appBar: AppBar(
          titleSpacing: 0,
          leading: BackButton(
            color: AppColors.onBar.withAlpha(220),
            onPressed: _goHome,
          ),
          title: GestureDetector(
            onTap: () => _showUrlEditor(article),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    article.title,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      color:
                          article.isCached
                              ? AppColors.titleColor
                              : AppColors.bodyColor,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                Icon(Icons.edit_outlined, size: 20, color: AppColors.onBar),
                const SizedBox(width: 8),
              ],
            ),
          ),
          actions: [
            IconButton(
              key: _bookmarkKey,
              icon: Icon(
                isBookmarked ? Icons.bookmark : Icons.bookmark_border,
                color: isBookmarked ? AppColors.titleColor : AppColors.onBar,
              ),
              tooltip: isBookmarked ? 'Remove bookmark' : 'Bookmark',
              onPressed:
                  () =>
                      ref.read(articleReaderProvider.notifier).toggleBookmark(),
            ),
            IconButton(
              key: _ttsToggleKey,
              icon: Icon(
                showTts
                    ? Icons.record_voice_over
                    : Icons.record_voice_over_outlined,
              ),
              tooltip: 'Toggle TTS bar',
              onPressed:
                  () => ref
                      .read(articleReaderProvider.notifier)
                      .setShowTts(!showTts),
            ),
          ],
          bottom:
              isLoading
                  ? PreferredSize(
                    preferredSize: const Size.fromHeight(3),
                    child: LinearProgressIndicator(
                      minHeight: 3,
                      backgroundColor:
                          Theme.of(context).colorScheme.surfaceContainerHighest,
                    ),
                  )
                  : null,
        ),
        body: Column(
          children: [
            Expanded(
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  Positioned.fill(
                    child: Listener(
                      onPointerDown:
                          (_) =>
                              _barExpandedOnPointerDown = ref.read(
                                ttsBarExpandedProvider,
                              ),
                      child: RefreshIndicator(
                        onRefresh: _refreshPage,
                        child: NotificationListener<ScrollNotification>(
                          onNotification: (n) {
                            if (n is ScrollUpdateNotification) _onScroll();
                            return false;
                          },
                          child: Scrollbar(
                            controller: _scroll,
                            child: SingleChildScrollView(
                              controller: _scroll,
                              padding: const EdgeInsets.fromLTRB(
                                16,
                                8,
                                16,
                                120,
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const SizedBox(height: 32),
                                  // Navigation buttons (top)
                                  _navigationRow(context, article, isLoading),
                                  const SizedBox(height: 32),
                                  Text(
                                    article.title,
                                    style: Theme.of(
                                      context,
                                    ).textTheme.titleLarge?.copyWith(
                                      fontWeight: FontWeight.bold,
                                      height: 1.3,
                                    ),
                                  ),
                                  if (article.author != null ||
                                      article.estimatedReadTime > 0) ...[
                                    const SizedBox(height: 6),
                                    Text(
                                      [
                                        if (article.author != null)
                                          article.author!,
                                        '${article.estimatedReadTime} min read',
                                      ].join(' · '),
                                      style: Theme.of(
                                        context,
                                      ).textTheme.bodySmall?.copyWith(
                                        color: AppColors.bodyColor.withAlpha(
                                          140,
                                        ),
                                      ),
                                    ),
                                  ],
                                  const SizedBox(height: 32),
                                  if (paragraphs.isEmpty)
                                    isLoading
                                        ? const Padding(
                                          padding: EdgeInsets.symmetric(
                                            vertical: 48,
                                          ),
                                          child: Center(
                                            child: CircularProgressIndicator(),
                                          ),
                                        )
                                        : _EmptyContentPlaceholder(
                                          onRetry: _refreshPage,
                                        )
                                  else
                                    ArticleContentWidget(
                                      key: _contentKey,
                                      paragraphs: paragraphs,
                                      fontSize: fontSize,
                                      fontFamily: fontFamily,
                                      highlightedIndex:
                                          ttsState.isActive
                                              ? ttsState.currentIndex
                                              : highlightedIndex,
                                      wordStart:
                                          ttsState.isPlaying
                                              ? ttsState.wordStart
                                              : -1,
                                      wordEnd:
                                          ttsState.isPlaying
                                              ? ttsState.wordEnd
                                              : -1,
                                      onTap: _onParagraphTapped,
                                      paragraphKeys: _paragraphKeys,
                                      paragraphHighlightStyle:
                                          paragraphHighlightStyle,
                                      wordHighlightStyle: wordHighlightStyle,
                                    ),
                                  const SizedBox(height: 32),

                                  // Navigation buttons (bottom)
                                  _navigationRow(context, article, isLoading),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (sleepTimerEnabled)
                    Positioned(
                      top: 6,
                      left: 0,
                      right: 0,
                      child: Center(child: SleepTimerFab()),
                    ),
                  if (showScrollToTop || _scrollToTopAnimatingOut)
                    Positioned(
                      right: 16,
                      bottom: 16,
                      child: SafeArea(
                        top: false,
                        left: false,
                        right: false,
                        child: _ScrollToTopButton(
                          key: _scrollToTopButtonKey,
                          onPressed: _scrollToTop,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            if (showTts)
              TtsControlBar(
                paragraphs: paragraphs,
                articleLanguage: article.language,
                articleTitle: article.title,
                articleUrl: article.url,
                startIndex: highlightedIndex,
                startWordOffset: savedWordOffset,
                onParagraphChanged:
                    ref
                        .read(articleReaderProvider.notifier)
                        .setHighlightedIndex,
                voiceButtonKey: _voiceKey,
                readButtonKey: _readKey,
              ),
          ],
        ),
      ),
    );
  }

  // Navigation row is used in two places (top and bottom), so extracted to a helper for cleanliness.
  // The buttons are duplicated in the tree rather than extracted to a separate widget because they need to be rebuilt
  // with the article loading state, and extracting to a separate widget would require prop-drilling
  // that state down or using more providers/listeners.
  Widget _navigationRow(BuildContext context, Article article, bool isLoading) {
    return Center(
      child: Wrap(
        spacing: 8,
        alignment: WrapAlignment.center,
        children: [
          if (article.prevUrl != null)
            ElevatedButton(
              onPressed:
                  isLoading
                      ? null
                      : () =>
                          _navigateToUrl(article.prevUrl, resetProgress: true),
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.chevron_left, size: 18),
                  SizedBox(width: 8),
                  Text('Prev'),
                ],
              ),
            ),
          ElevatedButton.icon(
            onPressed:
                isLoading
                    ? null
                    : () async {
                      final uri = Uri.parse(article.url);
                      await launchUrl(
                        uri,
                        mode: LaunchMode.externalApplication,
                      );
                    },
            icon: const Icon(Icons.open_in_new, size: 18),
            label: const Text('Website'),
          ),
          if (article.nextUrl != null)
            ElevatedButton(
              onPressed:
                  isLoading
                      ? null
                      : () => _navigateToUrl(
                        article.nextUrl,
                        resetProgress: true,
                        markCurrentCompleted: true,
                      ),
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('Next'),
                  SizedBox(width: 8),
                  Icon(Icons.chevron_right, size: 18),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

// ── Empty-content placeholder ─────────────────────────────────────────────────

/// Shown when an article has no stored text (e.g. it was cleared and could not
/// be re-fetched), so the reader never renders a silently blank page.
class _EmptyContentPlaceholder extends StatelessWidget {
  final VoidCallback onRetry;

  const _EmptyContentPlaceholder({required this.onRetry});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 48),
      child: Column(
        children: [
          Icon(
            Icons.cloud_off_outlined,
            size: 40,
            color: AppColors.bodyColor.withAlpha(140),
          ),
          const SizedBox(height: 12),
          Text(
            'This article has no stored content.\n'
            'Connect to the internet and try again.',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
              color: AppColors.bodyColor.withAlpha(180),
            ),
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            onPressed: onRetry,
            icon: const Icon(Icons.refresh),
            label: const Text('Retry'),
          ),
        ],
      ),
    );
  }
}

// ── "Scroll to top" animated button ─────────────────────────────────────────────

class _ScrollToTopButton extends StatefulWidget {
  final VoidCallback onPressed;

  const _ScrollToTopButton({super.key, required this.onPressed});

  @override
  State<_ScrollToTopButton> createState() => _ScrollToTopButtonState();
}

class _ScrollToTopButtonState extends State<_ScrollToTopButton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _scale;
  late final Animation<double> _opacity;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 500),
      reverseDuration: const Duration(milliseconds: 180),
    );
    // Bouncy scale — elasticOut gives the spring effect on entry.
    _scale = Tween<double>(
      begin: 0.0,
      end: 1.0,
    ).animate(CurvedAnimation(parent: _controller, curve: Curves.elasticOut));
    // Fade resolves quickly so the button "pops in" then bounces.
    _opacity = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(
        parent: _controller,
        curve: const Interval(0.0, 0.35, curve: Curves.easeIn),
      ),
    );
    _controller.forward();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void animateOut() {
    if (!mounted) return;
    _controller.reverse().then((_) {
      if (mounted) {
        // Notify parent to remove the button after animation
        context
            .findAncestorStateOfType<_ReaderScreenState>()
            ?.onScrollToTopButtonAnimatedOut();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder:
          (_, child) => Opacity(
            opacity: _opacity.value,
            child: ScaleTransition(
              scale: _scale,
              alignment: Alignment.bottomCenter,
              child: child,
            ),
          ),
      child: Opacity(
        opacity: 0.6,
        child: FloatingActionButton(
          onPressed: widget.onPressed,
          tooltip: 'Scroll to top',
          child: const Icon(Icons.arrow_upward),
        ),
      ),
    );
  }
}

// ── "Read here" overlay ───────────────────────────────────────────────────────

class _PlayHereOverlay extends StatefulWidget {
  final Offset anchorOffset;
  final double anchorWidth;
  final VoidCallback onDismissed;
  final VoidCallback onPlay;

  const _PlayHereOverlay({
    super.key,
    required this.anchorOffset,
    required this.anchorWidth,
    required this.onDismissed,
    required this.onPlay,
  });

  @override
  State<_PlayHereOverlay> createState() => _PlayHereOverlayState();
}

class _PlayHereOverlayState extends State<_PlayHereOverlay>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _scale;
  late final Animation<double> _opacity;

  static const _buttonHeight = 44.0;
  static const _gap = 8.0;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 500),
      reverseDuration: const Duration(milliseconds: 180),
    );
    // Bouncy scale — elasticOut gives the spring effect on entry.
    _scale = Tween<double>(
      begin: 0.0,
      end: 1.0,
    ).animate(CurvedAnimation(parent: _controller, curve: Curves.elasticOut));
    // Fade resolves quickly so the button "pops in" then bounces.
    _opacity = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(
        parent: _controller,
        curve: const Interval(0.0, 0.35, curve: Curves.easeIn),
      ),
    );
    _controller.forward();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void animateOut() {
    if (!mounted) return;
    _controller.reverse().then((_) {
      if (mounted) widget.onDismissed();
    });
  }

  void _handlePlay() {
    widget.onPlay(); // schedule TTS immediately
    animateOut(); // then animate the overlay away
  }

  @override
  Widget build(BuildContext context) {
    // Clamp so the button never appears off the top of the screen.
    final rawTop = widget.anchorOffset.dy - _buttonHeight - _gap;
    final top = rawTop.clamp(
      MediaQuery.of(context).padding.top + 4.0,
      double.infinity,
    );

    return Stack(
      children: [
        // Full-screen invisible barrier — captures taps outside the button.
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: animateOut,
            child: const ColoredBox(color: Colors.transparent),
          ),
        ),
        // Animated "Read here" button, anchored above the paragraph.
        Positioned(
          left: widget.anchorOffset.dx,
          top: top,
          width: widget.anchorWidth,
          child: AnimatedBuilder(
            animation: _controller,
            builder:
                (_, child) => Opacity(
                  opacity: _opacity.value,
                  child: ScaleTransition(
                    scale: _scale,
                    alignment: Alignment.bottomCenter,
                    child: child,
                  ),
                ),
            child: Center(
              child: Material(
                color: Colors.transparent,
                child: ElevatedButton.icon(
                  onPressed: _handlePlay,
                  icon: const Icon(Icons.play_arrow_rounded),
                  label: const Text('Read here'),
                  style: ElevatedButton.styleFrom(
                    elevation: 8,
                    shadowColor: Colors.black45,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 20,
                      vertical: 10,
                    ),
                    shape: const StadiumBorder(),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
