import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/app_settings_backup.dart';
import '../../state/artifacts.dart' show savedInChosenPlace, saveWindowDismissed;
import '../../state/attachments.dart';
import '../../state/hosts_state.dart';
import '../../state/settings_state.dart';
import '../common/app_dialog.dart';
import '../common/brief_notice.dart';
import '../share_code/share_out.dart';

enum _BackupAction { save, saveWithSsh, open }

Future<void> showAppSettingsBackup(BuildContext context, WidgetRef ref) async {
  final l = context.l10n;
  var includeSsh = false;
  final action = await showAppDialog<_BackupAction>(
    context: context,
    builder: (dialog) => StatefulBuilder(
      builder: (_, update) => AlertDialog(
        scrollable: true,
        title: Text(l.hubBackupTitle),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(l.hubBackupInfo),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: includeSsh,
              title: Text(l.hubBackupSsh),
              subtitle: Text(l.hubBackupSshHint),
              onChanged: (v) => update(() => includeSsh = v!),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog), child: Text(l.commonCancel)),
          TextButton(onPressed: () => Navigator.pop(dialog, _BackupAction.open), child: Text(l.hubBackupOpen)),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, includeSsh ? _BackupAction.saveWithSsh : _BackupAction.save),
            child: Text(l.hubBackupSave),
          ),
        ],
      ),
    ),
  );
  if (action == null || !context.mounted) return;

  final messenger = ScaffoldMessenger.of(context);
  final settings = ref.read(settingsProvider.notifier);
  if (action != _BackupAction.open) {
    final ssh = action == _BackupAction.saveWithSsh;
    try {
      await Future.wait([settings.ready, if (ssh) ref.read(hostsProvider.notifier).ready]);
      if (!context.mounted) return;
      if (ssh && !ref.read(hostsProvider).loaded) {
        messenger.showBriefNotice(l.chatReadFailed);
        return;
      }
      final text = AppSettingsBackup.encode(
        ref.read(settingsProvider),
        hosts: ssh ? ref.read(hostsProvider).ssh : const [],
      );
      final where = await ref.read(shareOutProvider).save('dsh-go-settings.json', text, mime: 'application/json');
      if (messenger.mounted) {
        messenger.showBriefNotice(savedInChosenPlace(where) ? l.harmonySaved : l.featuresExportSavedTo(where));
      }
    } catch (error) {
      if (messenger.mounted && !saveWindowDismissed(error)) messenger.showBriefNotice(l.commonSaveFailedRetry);
    }
    return;
  }

  final AppSettingsBackup backup;
  try {
    final text = await ref.read(attachmentPickerProvider).pickTextFile(maxBytes: 1024 * 1024);
    if (text == null || !context.mounted) return;
    backup = AppSettingsBackup.parse(text);
  } catch (error) {
    if (messenger.mounted && !saveWindowDismissed(error)) {
      messenger.showBriefNotice(error is FormatException ? l.hubBackupInvalid : l.chatReadFailed);
    }
    return;
  }
  String address(SshHostConfig h) => switch (h.dshMode) {
    SshDshMode.managed => '${h.address} · ${l.remoteManaged}',
    SshDshMode.none => '${h.address} · ${l.remoteAgentsOnly}',
    SshDshMode.attachOnly when h.customDshHost =>
      '${h.address} → ${Uri(host: h.remoteHost, port: h.remotePort).authority}',
    SshDshMode.attachOnly => '${h.address} · ${l.remoteDshPort} ${h.remotePort}',
  };

  final confirmed = await showAppDialog<bool>(
    context: context,
    builder: (dialog) => AlertDialog(
      scrollable: true,
      title: Text(l.hubBackupRestore),
      content: Text(
        [
          l.hubBackupConfirm,
          if (backup.hosts.isNotEmpty) ...[l.hubBackupHosts, backup.hosts.map(address).toSet().join('\n')],
        ].join('\n\n'),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(dialog), child: Text(l.commonCancel)),
        FilledButton(onPressed: () => Navigator.pop(dialog, true), child: Text(l.hubBackupRestore)),
      ],
    ),
  );
  if (confirmed != true || !context.mounted) return;
  final hosts = backup.hosts.isEmpty ? null : ref.read(hostsProvider.notifier);
  try {
    final ok = await backup.apply(settings) && (await hosts?.addSshAddresses(backup.hosts) ?? true);
    if (messenger.mounted) messenger.showBriefNotice(ok ? l.hubBackupSaved : l.hubBackupFailed);
  } catch (_) {
    if (messenger.mounted) messenger.showBriefNotice(l.hubBackupFailed);
  }
}
