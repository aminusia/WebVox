import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:webvox/core/constants/app_constants.dart';
import 'package:webvox/core/theme/app_theme.dart';
import 'package:webvox/core/theme/reader_fonts.dart';
import 'package:webvox/data/sources/remote/site_fetch_preference.dart';
import 'package:webvox/domain/entities/settings.dart';
import 'package:webvox/presentation/providers/providers.dart';
import 'package:webvox/presentation/providers/tts_notifier.dart';

/// Fixed dark theme for the bar and its sheets so every icon and label renders
/// with [AppColors.onBar] regardless of the app's light/dark setting.
ThemeData _barTheme() => ThemeData.dark().copyWith(
  iconTheme: const IconThemeData(color: AppColors.onBar),
  disabledColor: Colors.white38,
);

class TtsControlBar extends ConsumerWidget {
  final List<String> paragraphs;
  final String articleLanguage;
  final String? articleTitle;
  final int startIndex;
  final int startWordOffset;
  final void Function(int index)? onParagraphChanged;

  /// Article URL — used by the "Fetch method" row to read/write the per-site
  /// fetch preference. The row is hidden when null.
  final String? articleUrl;

  /// When non-null, the position-text is replaced by a tappable article icon
  /// that calls this callback (used on the home screen to navigate to reader).
  final VoidCallback? onNavigateToReader;

  /// Optional GlobalKeys for tutorial targeting — applied to the voice row
  /// (inside the expanded controls) and the play/read button respectively so
  /// the tutorial overlay can find their positions.
  final GlobalKey? voiceButtonKey;
  final GlobalKey? readButtonKey;

  const TtsControlBar({
    super.key,
    required this.paragraphs,
    required this.articleLanguage,
    this.articleTitle,
    this.startIndex = 0,
    this.startWordOffset = 0,
    this.onParagraphChanged,
    this.articleUrl,
    this.onNavigateToReader,
    this.voiceButtonKey,
    this.readButtonKey,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ttsState = ref.watch(ttsProvider);
    final notifier = ref.read(ttsProvider.notifier);
    final voicesAsync = ref.watch(voicesProvider(articleLanguage));
    final settings = ref.watch(settingsProvider).valueOrNull;
    final expanded = ref.watch(ttsBarExpandedProvider);

    ref.listen<TtsState>(ttsProvider, (_, next) {
      if (next.isActive) {
        onParagraphChanged?.call(next.currentIndex);
      }
    });

    final voices = voicesAsync.valueOrNull ?? const <Map<String, String>>[];
    final fontSize = settings?.fontSize ?? AppConstants.defaultFontSize;
    final fontFamily = settings?.fontFamily ?? AppConstants.defaultFontFamily;

    void setExpanded(bool value) {
      if (ref.read(ttsBarExpandedProvider) != value) {
        ref.read(ttsBarExpandedProvider.notifier).state = value;
      }
    }

    void updateSettings(Settings Function(Settings) transform) {
      final current = ref.read(settingsProvider).valueOrNull;
      if (current == null) return;
      ref.read(settingsProvider.notifier).update(transform(current));
    }

    void changeFontSize(double delta) {
      HapticFeedback.selectionClick();
      updateSettings(
        (s) => s.copyWith(
          fontSize:
              (s.fontSize + delta)
                  .clamp(AppConstants.minFontSize, AppConstants.maxFontSize)
                  .toDouble(),
        ),
      );
    }

    return Theme(
      data: _barTheme(),
      child: TapRegion(
        // Tapping anywhere outside the bar collapses the expanded controls.
        onTapOutside: (_) {
          if (!ref.read(ttsBarExpandedProvider)) return;
          setExpanded(false);
        },
        child: Container(
          margin: const EdgeInsets.only(left: 12, right: 12, bottom: 8),
          decoration: BoxDecoration(
            borderRadius: const BorderRadius.all(Radius.circular(24)),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withAlpha(90),
                blurRadius: 24,
                offset: const Offset(0, -4),
              ),
            ],
          ),
          child: Card(
            color: AppColors.barColor,
            margin: EdgeInsets.zero,
            elevation: 8,
            shape: const RoundedRectangleBorder(
              borderRadius: BorderRadius.all(Radius.circular(24)),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (ttsState.total > 0)
                    ClipRRect(
                      borderRadius: const BorderRadius.vertical(
                        top: Radius.circular(24),
                      ),
                      child: LinearProgressIndicator(
                        value: (ttsState.currentIndex + 1) / ttsState.total,
                        minHeight: 4,
                        valueColor: const AlwaysStoppedAnimation<Color>(
                          AppColors.primaryColor,
                        ),
                        backgroundColor: Colors.white12,
                      ),
                    ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        // Expand / collapse the settings rows below.
                        Tooltip(
                          message: expanded ? 'Hide controls' : 'More controls',
                          child: IconButton(
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(
                              Icons.more_horiz_rounded,
                              size: 20,
                              color: AppColors.onBar,
                            ),
                            onPressed: () {
                              HapticFeedback.selectionClick();
                              setExpanded(!expanded);
                            },
                          ),
                        ),
                        // Skip previous
                        Opacity(
                          opacity: ttsState.isActive ? 0.85 : 0.4,
                          child: IconButton(
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(
                              Icons.skip_previous_rounded,
                              color: AppColors.onBar,
                              size: 20,
                            ),
                            tooltip: 'Previous paragraph',
                            onPressed:
                                ttsState.isActive
                                    ? () {
                                      HapticFeedback.mediumImpact();
                                      notifier.skipPrevious();
                                    }
                                    : null,
                          ),
                        ),
                        // Play / Pause
                        TweenAnimationBuilder<double>(
                          tween: Tween<double>(
                            begin: 0,
                            end: ttsState.isPlaying ? 1.0 : 0.0,
                          ),
                          duration: const Duration(milliseconds: 600),
                          curve: Curves.easeInOut,
                          builder: (context, glowValue, child) {
                            return Container(
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                boxShadow:
                                    glowValue > 0
                                        ? [
                                          BoxShadow(
                                            color: AppColors.primaryColor
                                                .withAlpha(
                                                  (glowValue * 100).round(),
                                                ),
                                            blurRadius: glowValue * 20,
                                            spreadRadius: glowValue * 2,
                                          ),
                                        ]
                                        : null,
                              ),
                              child: child,
                            );
                          },
                          child: Builder(
                            builder: (context) {
                              if (!ttsState.isActive) {
                                return FilledButton.icon(
                                  key: readButtonKey,
                                  icon: const Icon(
                                    Icons.play_arrow_rounded,
                                    size: 18,
                                  ),
                                  label: const Text('Read'),
                                  style: FilledButton.styleFrom(
                                    foregroundColor: AppColors.onBar,
                                    backgroundColor: AppColors.primaryColor,
                                    visualDensity: VisualDensity.compact,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 10,
                                    ),
                                  ),
                                  onPressed: () {
                                    HapticFeedback.mediumImpact();
                                    notifier.play(
                                      paragraphs,
                                      startIndex: startIndex,
                                      wordOffset: startWordOffset,
                                      language: articleLanguage,
                                      articleTitle: articleTitle,
                                    );
                                  },
                                );
                              } else if (ttsState.isPlaying) {
                                return IconButton(
                                  visualDensity: VisualDensity.compact,
                                  icon: const Icon(
                                    Icons.pause_rounded,
                                    color: AppColors.onBar,
                                  ),
                                  tooltip: 'Pause',
                                  color: AppColors.onBar,
                                  onPressed: () {
                                    HapticFeedback.lightImpact();
                                    notifier.pause();
                                  },
                                );
                              } else {
                                return IconButton(
                                  visualDensity: VisualDensity.compact,
                                  icon: const Icon(
                                    Icons.play_arrow_rounded,
                                    color: AppColors.onBar,
                                  ),
                                  tooltip: 'Resume',
                                  color: AppColors.onBar,
                                  onPressed: () {
                                    HapticFeedback.mediumImpact();
                                    notifier.resume();
                                  },
                                );
                              }
                            },
                          ),
                        ),
                        // Skip next
                        Opacity(
                          opacity: ttsState.isActive ? 0.85 : 0.4,
                          child: IconButton(
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(
                              Icons.skip_next_rounded,
                              color: AppColors.onBar,
                              size: 20,
                            ),
                            tooltip: 'Next paragraph',
                            onPressed:
                                ttsState.isActive
                                    ? () {
                                      HapticFeedback.mediumImpact();
                                      notifier.skipNext();
                                    }
                                    : null,
                          ),
                        ),
                        // Position text or navigate-to-reader icon
                        if (onNavigateToReader != null)
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(
                              Icons.article_outlined,
                              color: AppColors.onBar,
                            ),
                            tooltip: 'Go to article',
                            onPressed: onNavigateToReader,
                          )
                        else
                          Text(
                            ttsState.total > 0
                                ? '${ttsState.currentIndex + 1}/${ttsState.total}'
                                : '~',
                            style: Theme.of(context).textTheme.labelSmall
                                ?.copyWith(color: AppColors.onBar),
                          ),
                      ],
                    ),
                  ),
                  ClipRect(
                    child: AnimatedSize(
                      duration: const Duration(milliseconds: 220),
                      curve: Curves.easeInOutCubic,
                      alignment: Alignment.bottomCenter,
                      child:
                          expanded
                              ? _ExpandedControls(
                                voiceButtonKey: voiceButtonKey,
                                voices: voices,
                                currentVoice: ttsState.voiceName,
                                language: articleLanguage,
                                fontSize: fontSize,
                                fontFamily: fontFamily,
                                onFontSizeChanged: changeFontSize,
                                onFontTypeTap:
                                    () => _showFontPickerSheet(
                                      context,
                                      fontFamily,
                                      (family) => updateSettings(
                                        (s) => s.copyWith(fontFamily: family),
                                      ),
                                    ),
                                sleepTimerEnabled:
                                    settings?.sleepTimerEnabled ?? false,
                                onSleepTimerChanged: (value) {
                                  if (!value) {
                                    ref
                                        .read(sleepTimerProvider.notifier)
                                        .cancel();
                                  }
                                  updateSettings(
                                    (s) => s.copyWith(sleepTimerEnabled: value),
                                  );
                                },
                                keepScreenOn: settings?.keepScreenOn ?? false,
                                onKeepScreenOnChanged:
                                    (value) => updateSettings(
                                      (s) => s.copyWith(keepScreenOn: value),
                                    ),
                                articleUrl: articleUrl,
                              )
                              : const SizedBox(width: double.infinity),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _showFontPickerSheet(
    BuildContext context,
    String currentFamily,
    void Function(String family) onSelected,
  ) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder:
          (sheetContext) => Theme(
            data: _barTheme(),
            child: _FontPickerSheet(
              currentFamily: currentFamily,
              onSelected: (family) {
                Navigator.of(sheetContext).pop();
                onSelected(family);
              },
            ),
          ),
    );
  }
}

// ── Expanded controls ────────────────────────────────────────────────────────

class _ExpandedControls extends ConsumerWidget {
  final GlobalKey? voiceButtonKey;
  final List<Map<String, String>> voices;
  final String currentVoice;
  final String language;
  final double fontSize;
  final String fontFamily;
  final void Function(double delta) onFontSizeChanged;
  final VoidCallback onFontTypeTap;
  final bool sleepTimerEnabled;
  final ValueChanged<bool> onSleepTimerChanged;
  final bool keepScreenOn;
  final ValueChanged<bool> onKeepScreenOnChanged;
  final String? articleUrl;

  const _ExpandedControls({
    required this.voices,
    required this.currentVoice,
    required this.language,
    required this.fontSize,
    required this.fontFamily,
    required this.onFontSizeChanged,
    required this.onFontTypeTap,
    required this.sleepTimerEnabled,
    required this.onSleepTimerChanged,
    required this.keepScreenOn,
    required this.onKeepScreenOnChanged,
    this.voiceButtonKey,
    this.articleUrl,
  });

  String get _voiceLabel {
    if (currentVoice.isEmpty) return 'Default';
    for (final v in voices) {
      if (v['name'] == currentVoice) return v['display_name'] ?? currentVoice;
    }
    return currentVoice;
  }

  void _showVoiceSheet(BuildContext context, WidgetRef ref) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder:
          (_) => Theme(
            data: _barTheme(),
            child: _VoicePickerSheet(
              voices: voices,
              currentVoice: currentVoice,
              language: language,
              onSelected: (name) {
                final voiceMap = voices.firstWhere(
                  (v) => v['name'] == name,
                  orElse: () => {'locale': language},
                );
                final locale = voiceMap['locale'] ?? language;
                ref.read(ttsProvider.notifier).setVoice(name, locale);
                ref.read(settingsProvider).whenData((s) {
                  ref
                      .read(settingsProvider.notifier)
                      .update(s.copyWith(ttsVoice: name));
                });
              },
            ),
          ),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final canShrink = fontSize > AppConstants.minFontSize;
    final canGrow = fontSize < AppConstants.maxFontSize;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _ControlRow(
          key: voiceButtonKey,
          icon: Icons.record_voice_over_rounded,
          label: 'Voice',
          trailing: _ValueTrailing(text: _voiceLabel),
          onTap: voices.isEmpty ? null : () => _showVoiceSheet(context, ref),
        ),
        const _RowDivider(),
        _ControlRow(
          icon: Icons.format_size_rounded,
          label: 'Font size',
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _StepButton(
                icon: Icons.remove_rounded,
                tooltip: 'Decrease font size',
                onPressed: canShrink ? () => onFontSizeChanged(-1) : null,
              ),
              SizedBox(
                width: 34,
                child: Text(
                  '${fontSize.round()}',
                  textAlign: TextAlign.center,
                  style: _valueStyle,
                ),
              ),
              _StepButton(
                icon: Icons.add_rounded,
                tooltip: 'Increase font size',
                onPressed: canGrow ? () => onFontSizeChanged(1) : null,
              ),
            ],
          ),
        ),
        const _RowDivider(),
        _ControlRow(
          icon: Icons.font_download_outlined,
          label: 'Font type',
          trailing: _ValueTrailing(text: readerFontLabel(fontFamily)),
          onTap: onFontTypeTap,
        ),
        const _RowDivider(),
        _ControlRow(
          icon: Icons.bedtime_outlined,
          label: 'Sleep timer',
          trailing: _CompactSwitch(
            value: sleepTimerEnabled,
            onChanged: onSleepTimerChanged,
          ),
        ),
        const _RowDivider(),
        _ControlRow(
          icon: Icons.wb_sunny_outlined,
          label: 'Keep screen on',
          trailing: _CompactSwitch(
            value: keepScreenOn,
            onChanged: onKeepScreenOnChanged,
          ),
        ),
        const _RowDivider(),
        if (articleUrl != null && articleUrl!.isNotEmpty) ...[
          _FetchModeRow(articleUrl: articleUrl!),
          const _RowDivider(),
        ],
      ],
    );
  }
}

const TextStyle _valueStyle = TextStyle(
  color: AppColors.onBar,
  fontSize: 15,
  fontWeight: FontWeight.w400,
);

const TextStyle _labelStyle = TextStyle(
  color: AppColors.onBar,
  fontSize: 16,
  fontWeight: FontWeight.w400,
);

class _ControlRow extends StatelessWidget {
  final IconData icon;
  final String label;
  final Widget trailing;
  final VoidCallback? onTap;

  const _ControlRow({
    super.key,
    required this.icon,
    required this.label,
    required this.trailing,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: SizedBox(
          height: 56,
          child: Row(
            children: [
              Icon(
                icon,
                size: 22,
                color: AppColors.onBar.withValues(alpha: 0.85),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Text(
                  label,
                  style: _labelStyle,
                  overflow: TextOverflow.ellipsis,
                  maxLines: 1,
                ),
              ),
              trailing,
            ],
          ),
        ),
      ),
    );
  }
}

class _RowDivider extends StatelessWidget {
  const _RowDivider();

  @override
  Widget build(BuildContext context) {
    return Divider(
      height: 1,
      thickness: 0.5,
      indent: 8,
      endIndent: 8,
      color: AppColors.onBar.withValues(alpha: 0.12),
    );
  }
}

class _ValueTrailing extends StatelessWidget {
  final String text;

  const _ValueTrailing({required this.text});

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 168),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: _valueStyle.copyWith(
                color: AppColors.onBar.withValues(alpha: 0.75),
              ),
            ),
          ),
          const SizedBox(width: 2),
          Icon(
            Icons.chevron_right_rounded,
            size: 18,
            color: AppColors.onBar.withValues(alpha: 0.6),
          ),
        ],
      ),
    );
  }
}

class _StepButton extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;

  const _StepButton({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    return IconButton(
      onPressed: onPressed,
      tooltip: tooltip,
      visualDensity: VisualDensity.compact,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints.tightFor(width: 32, height: 32),
      icon: Icon(
        icon,
        size: 18,
        color:
            onPressed == null
                ? AppColors.onBar.withValues(alpha: 0.3)
                : AppColors.onBar.withValues(alpha: 0.9),
      ),
    );
  }
}

class _CompactSwitch extends StatelessWidget {
  final bool value;
  final ValueChanged<bool> onChanged;

  const _CompactSwitch({required this.value, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    return Transform.scale(
      scale: 0.8,
      child: Switch.adaptive(
        value: value,
        onChanged: onChanged,
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        activeTrackColor: AppColors.primaryColor,
        activeThumbColor: Colors.white,
      ),
    );
  }
}

// ── Fetch method row ─────────────────────────────────────────────────────────

class _FetchModeRow extends StatefulWidget {
  final String articleUrl;

  const _FetchModeRow({required this.articleUrl});

  @override
  State<_FetchModeRow> createState() => _FetchModeRowState();
}

class _FetchModeRowState extends State<_FetchModeRow> {
  SiteFetchMode? _mode;

  String get _host => Uri.tryParse(widget.articleUrl)?.host ?? '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(_FetchModeRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.articleUrl != widget.articleUrl) _load();
  }

  Future<void> _load() async {
    final mode = await SiteFetchPreference.modeFor(_host);
    if (!mounted) return;
    setState(() => _mode = mode);
  }

  Future<void> _pick() async {
    final selected = await showModalBottomSheet<SiteFetchMode>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder:
          (_) => Theme(
            data: _barTheme(),
            child: _FetchModeSheet(current: _mode ?? SiteFetchMode.unknown),
          ),
    );
    if (selected == null) return;
    await SiteFetchPreference.setMode(_host, selected);
    if (!mounted) return;
    setState(() => _mode = selected);
  }

  @override
  Widget build(BuildContext context) {
    return _ControlRow(
      icon: Icons.public_rounded,
      label: 'Fetch method',
      trailing: _ValueTrailing(text: _fetchModeLabel(_mode)),
      onTap: _host.isEmpty ? null : _pick,
    );
  }
}

String _fetchModeLabel(SiteFetchMode? mode) => switch (mode) {
  SiteFetchMode.direct => 'Grep',
  SiteFetchMode.webView => 'WebView',
  _ => 'Auto',
};

String _fetchModeDescription(SiteFetchMode mode) => switch (mode) {
  SiteFetchMode.unknown => 'Test direct HTTP first, then fall back to WebView',
  SiteFetchMode.direct => 'Fetch the page HTML directly (fast, no WebView)',
  SiteFetchMode.webView => 'Always render the page in the WebView',
};

// ── Voice picker ─────────────────────────────────────────────────────────────

class _VoicePickerSheet extends StatelessWidget {
  final List<Map<String, String>> voices;
  final String currentVoice;
  final String language;
  final void Function(String name) onSelected;

  const _VoicePickerSheet({
    required this.voices,
    required this.currentVoice,
    required this.language,
    required this.onSelected,
  });

  @override
  Widget build(BuildContext context) {
    final allVoices = [
      const {'name': '', 'display_name': 'Default'},
      ...voices,
    ];
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.45,
      minChildSize: 0.25,
      maxChildSize: 0.85,
      builder: (context, scrollController) {
        return Container(
          decoration: const BoxDecoration(
            color: AppColors.barColor,
            borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            children: [
              // Drag handle
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 10),
                child: Container(
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: AppColors.primaryColor.withValues(alpha: 0.5),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(0, 8, 0, 24),
                child: Text(
                  'Select Voice',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              Divider(
                height: 1,
                color: AppColors.primaryColor.withValues(alpha: 0.5),
              ),
              Expanded(
                child: ListView.builder(
                  controller: scrollController,
                  itemCount: allVoices.length,
                  itemBuilder: (context, index) {
                    final v = allVoices[index];
                    final name = v['name'] ?? '';
                    final displayName = v['display_name'] ?? name;
                    final isSelected = name == currentVoice;
                    return Container(
                      decoration: BoxDecoration(
                        color:
                            isSelected
                                ? AppColors.primaryColor.withValues(alpha: 0.3)
                                : Colors.transparent,
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          ListTile(
                            contentPadding: EdgeInsets.fromLTRB(32, 4, 32, 4),
                            title: Text(
                              displayName.isEmpty ? 'Default' : displayName,
                            ),
                            trailing:
                                isSelected
                                    ? Icon(
                                      Icons.check_rounded,
                                      color:
                                          Theme.of(context).colorScheme.primary,
                                    )
                                    : null,
                            selected: isSelected,
                            onTap: () {
                              Navigator.of(context).pop();
                              onSelected(name);
                            },
                          ),
                          Divider(
                            height: 1,
                            thickness: 0.5,
                            indent: 16,
                            endIndent: 16,
                            color: AppColors.primaryColor.withValues(
                              alpha: 0.3,
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

// ── Font picker ──────────────────────────────────────────────────────────────

class _FontPickerSheet extends StatelessWidget {
  final String currentFamily;
  final void Function(String family) onSelected;

  const _FontPickerSheet({
    required this.currentFamily,
    required this.onSelected,
  });

  @override
  Widget build(BuildContext context) {
    return _SheetFrame(
      title: 'Select Font',
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.55,
        ),
        child: ListView(
          shrinkWrap: true,
          padding: EdgeInsets.zero,
          children: [
            for (final option in readerFontOptions)
              _SheetOption(
                title: option.label,
                titleStyle: applyReaderFont(
                  const TextStyle(fontSize: 17, color: AppColors.onBar),
                  option.family,
                ),
                subtitle: 'The quick brown fox jumps over the lazy dog',
                subtitleStyle: applyReaderFont(
                  TextStyle(
                    fontSize: 12,
                    color: AppColors.onBar.withValues(alpha: 0.6),
                  ),
                  option.family,
                ),
                selected: option.family == currentFamily,
                onTap: () => onSelected(option.family),
              ),
          ],
        ),
      ),
    );
  }
}

// ── Fetch mode picker ────────────────────────────────────────────────────────

class _FetchModeSheet extends StatelessWidget {
  final SiteFetchMode current;

  const _FetchModeSheet({required this.current});

  @override
  Widget build(BuildContext context) {
    return _SheetFrame(
      title: 'Fetch Method',
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final mode in SiteFetchMode.values)
            _SheetOption(
              title: _fetchModeLabel(mode),
              subtitle: _fetchModeDescription(mode),
              selected: mode == current,
              onTap: () => Navigator.of(context).pop(mode),
            ),
        ],
      ),
    );
  }
}

// ── Shared sheet pieces ──────────────────────────────────────────────────────

class _SheetFrame extends StatelessWidget {
  final String title;
  final Widget child;

  const _SheetFrame({required this.title, required this.child});

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: const BoxDecoration(
        color: AppColors.barColor,
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      clipBehavior: Clip.antiAlias,
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: AppColors.primaryColor.withValues(alpha: 0.5),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(0, 8, 0, 24),
              child: Text(
                title,
                style: const TextStyle(
                  color: AppColors.onBar,
                  fontSize: 16,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            Divider(
              height: 1,
              color: AppColors.primaryColor.withValues(alpha: 0.5),
            ),
            child,
          ],
        ),
      ),
    );
  }
}

class _SheetOption extends StatelessWidget {
  final String title;
  final TextStyle? titleStyle;
  final String? subtitle;
  final TextStyle? subtitleStyle;
  final bool selected;
  final VoidCallback onTap;

  const _SheetOption({
    required this.title,
    required this.selected,
    required this.onTap,
    this.titleStyle,
    this.subtitle,
    this.subtitleStyle,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color:
            selected
                ? AppColors.primaryColor.withValues(alpha: 0.3)
                : Colors.transparent,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            contentPadding: const EdgeInsets.fromLTRB(32, 4, 32, 4),
            title: Text(
              title,
              style:
                  titleStyle ??
                  const TextStyle(color: AppColors.onBar, fontSize: 16),
            ),
            subtitle:
                subtitle == null
                    ? null
                    : Text(
                      subtitle!,
                      style:
                          subtitleStyle ??
                          TextStyle(
                            fontSize: 12,
                            color: AppColors.onBar.withValues(alpha: 0.6),
                          ),
                    ),
            trailing:
                selected
                    ? const Icon(
                      Icons.check_rounded,
                      color: AppColors.primaryColor,
                    )
                    : null,
            onTap: onTap,
          ),
          Divider(
            height: 1,
            thickness: 0.5,
            indent: 16,
            endIndent: 16,
            color: AppColors.primaryColor.withValues(alpha: 0.3),
          ),
        ],
      ),
    );
  }
}
