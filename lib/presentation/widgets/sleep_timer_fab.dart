import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:webvox/core/services/platform_service.dart';
import 'package:webvox/core/theme/app_theme.dart';
import 'package:webvox/presentation/providers/providers.dart';

/// Floating pill shown at the top of the reading page while the sleep timer
/// setting is on. Shows the remaining countdown (or 00:00 when idle) and opens
/// the duration picker on tap.
class SleepTimerFab extends ConsumerWidget {
  const SleepTimerFab({super.key});

  static String formatRemaining(Duration d) {
    final total = d.inSeconds.clamp(0, 24 * 60 * 60);
    final h = total ~/ 3600;
    final m = (total % 3600) ~/ 60;
    final s = total % 60;
    final mm = m.toString().padLeft(2, '0');
    final ss = s.toString().padLeft(2, '0');
    return h > 0 ? '$h:$mm:$ss' : '$mm:$ss';
  }

  Future<void> _openPicker(BuildContext context, WidgetRef ref) async {
    HapticFeedback.selectionClick();
    final settings = ref.read(settingsProvider).valueOrNull;
    final initial = Duration(minutes: settings?.sleepTimerMinutes ?? 0);
    final picked = await showDialog<Duration>(
      context: context,
      builder: (_) => _SleepTimerDialog(initial: initial),
    );
    if (picked == null || !context.mounted) return;

    final notifier = ref.read(sleepTimerProvider.notifier);
    if (picked <= Duration.zero) {
      notifier.cancel();
      return;
    }

    // Ask for the Bluetooth permission now so the countdown can switch
    // Bluetooth off when it ends.
    await PlatformService.requestBluetoothPermission();

    notifier.start(picked);
    if (settings == null) return;
    await ref
        .read(settingsProvider.notifier)
        .update(settings.copyWith(sleepTimerMinutes: picked.inMinutes));
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final timer = ref.watch(sleepTimerProvider);
    final active = timer.isRunning;
    final label = formatRemaining(timer.remaining);

    return Material(
      color: active ? AppColors.primaryColor : AppColors.barColor,
      elevation: 6,
      shadowColor: Colors.black.withAlpha(120),
      borderRadius: BorderRadius.circular(20),
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: () => _openPicker(context, ref),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                active ? Icons.bedtime_rounded : Icons.bedtime_outlined,
                size: 16,
                color: AppColors.onBar,
              ),
              const SizedBox(width: 6),
              Text(
                label,
                style: const TextStyle(
                  color: AppColors.onBar,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  fontFeatures: [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Hour / minute wheel picker with OK and Cancel actions.
class _SleepTimerDialog extends StatefulWidget {
  final Duration initial;

  const _SleepTimerDialog({required this.initial});

  @override
  State<_SleepTimerDialog> createState() => _SleepTimerDialogState();
}

class _SleepTimerDialogState extends State<_SleepTimerDialog> {
  late Duration _selected = widget.initial;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Sleep timer'),
      contentPadding: const EdgeInsets.fromLTRB(0, 12, 0, 0),
      content: SizedBox(
        height: 200,
        width: 300,
        child: CupertinoTheme(
          data: const CupertinoThemeData(
            brightness: Brightness.dark,
            textTheme: CupertinoTextThemeData(
              dateTimePickerTextStyle: TextStyle(
                color: AppColors.onBar,
                fontSize: 20,
              ),
            ),
          ),
          child: CupertinoTimerPicker(
            mode: CupertinoTimerPickerMode.hm,
            initialTimerDuration: widget.initial,
            alignment: Alignment.center,
            backgroundColor: Colors.transparent,
            onTimerDurationChanged: (value) => _selected = value,
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_selected),
          child: const Text('OK'),
        ),
      ],
    );
  }
}
