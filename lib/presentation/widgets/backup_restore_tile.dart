import 'package:flutter/material.dart';
import 'package:webvox/core/services/platform_service.dart';
import 'package:webvox/data/database/app_database.dart';

/// Formats a backup timestamp for display (e.g. "20 Oct 2026, 23:15").
String formatBackupTime(int millis) {
  if (millis <= 0) return 'Never';
  final d = DateTime.fromMillisecondsSinceEpoch(millis);
  const months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];
  final hh = d.hour.toString().padLeft(2, '0');
  final mm = d.minute.toString().padLeft(2, '0');
  return '${d.day} ${months[d.month - 1]} ${d.year}, $hh:$mm';
}

String _formatSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

/// Picks a backup folder if none is configured, lists the backups found there
/// and restores the one selected by the user. Returns true when a restore was
/// started (the app restarts afterwards).
Future<bool> runRestoreFlow(BuildContext context) async {
  var info = await PlatformService.getBackupInfo();
  if (!info.hasFolder) {
    final picked = await PlatformService.pickBackupFolder();
    if (picked == null) return false;
    info = await PlatformService.getBackupInfo();
    if (!info.hasFolder) return false;
  }

  final backups = await PlatformService.listBackups();
  if (!context.mounted) return false;
  if (backups.isEmpty) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          'No backups found in "${info.folderName}". '
          'Choose the folder you used for backups.',
        ),
      ),
    );
    return false;
  }

  final selected = await showDialog<({String name, int time, int size})>(
    context: context,
    builder:
        (ctx) => SimpleDialog(
          title: const Text('Choose a backup'),
          children:
              backups
                  .map(
                    (b) => SimpleDialogOption(
                      onPressed: () => Navigator.of(ctx).pop(b),
                      child: ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(Icons.archive_outlined),
                        title: Text(formatBackupTime(b.time)),
                        subtitle: Text(
                          '${b.name} · ${_formatSize(b.size)}',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                  )
                  .toList(),
        ),
  );
  if (selected == null || !context.mounted) return false;

  final confirmed = await showDialog<bool>(
    context: context,
    builder:
        (ctx) => AlertDialog(
          title: const Text('Restore this backup?'),
          content: Text(
            'Your current library, reading positions and settings will be '
            'replaced by the backup from ${formatBackupTime(selected.time)}. '
            'The app will restart.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Restore'),
            ),
          ],
        ),
  );
  if (confirmed != true || !context.mounted) return false;

  // Release the database before the native layer replaces its files.
  await AppDatabase.instance.close();
  final ok = await PlatformService.restoreBackup(selected.name);
  if (!ok && context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Restore failed. Please try another backup.'),
      ),
    );
  }
  return ok;
}

/// Settings tile group for manual/automatic backups and restore.
class BackupRestoreTile extends StatefulWidget {
  const BackupRestoreTile({super.key});

  @override
  State<BackupRestoreTile> createState() => _BackupRestoreTileState();
}

class _BackupRestoreTileState extends State<BackupRestoreTile> {
  bool _hasFolder = false;
  String _folderName = '';
  int _lastBackup = 0;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final info = await PlatformService.getBackupInfo();
    if (!mounted) return;
    setState(() {
      _hasFolder = info.hasFolder;
      _folderName = info.folderName;
      _lastBackup = info.lastBackupMillis;
    });
  }

  Future<void> _chooseFolder() async {
    setState(() => _busy = true);
    final name = await PlatformService.pickBackupFolder();
    if (!mounted) return;
    setState(() => _busy = false);
    if (name == null) return;
    await _load();
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('Backup folder set: $name')));
  }

  Future<void> _backupNow() async {
    setState(() => _busy = true);
    final name = await PlatformService.backupNow();
    if (!mounted) return;
    setState(() => _busy = false);
    await _load();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          name == null
              ? 'Backup failed. Please check the folder and try again.'
              : 'Backup created: $name',
        ),
      ),
    );
  }

  Future<void> _restore() async {
    setState(() => _busy = true);
    await runRestoreFlow(context);
    if (!mounted) return;
    setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ListTile(
          leading: const Icon(Icons.folder_outlined),
          title: const Text('Backup folder'),
          subtitle: Text(
            _hasFolder
                ? _folderName
                : 'Not selected — choose a folder such as Documents/WebVox',
          ),
          trailing:
              _busy
                  ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                  : const Icon(Icons.chevron_right),
          onTap: _busy ? null : _chooseFolder,
        ),
        Divider(height: 1, color: cs.outlineVariant.withAlpha(80)),
        ListTile(
          leading: const Icon(Icons.schedule_outlined),
          title: const Text('Automatic backup'),
          subtitle: Text(
            _hasFolder
                ? 'Every 30 minutes while using the app, and when it goes '
                    'to the background'
                : 'Select a folder to enable automatic backups',
          ),
        ),
        Divider(height: 1, color: cs.outlineVariant.withAlpha(80)),
        ListTile(
          leading: const Icon(Icons.backup_outlined),
          title: const Text('Back up now'),
          subtitle: Text(
            _lastBackup > 0
                ? 'Last backup: ${formatBackupTime(_lastBackup)}'
                : 'No backup yet',
          ),
          enabled: _hasFolder && !_busy,
          onTap: (_hasFolder && !_busy) ? _backupNow : null,
        ),
        Divider(height: 1, color: cs.outlineVariant.withAlpha(80)),
        ListTile(
          leading: const Icon(Icons.restore_outlined),
          title: const Text('Restore from backup'),
          subtitle: const Text(
            'Bring back your library and settings after reinstalling',
          ),
          enabled: !_busy,
          onTap: _busy ? null : _restore,
        ),
      ],
    );
  }
}
