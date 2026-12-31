import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../runtime/runtime_state.dart';
import '../../state/engine_control.dart';
import '../common/app_dialog.dart';
import '../theme/theme.dart';

/// Shared dialogs and controller calls for Android SAF directory sharing and
/// rootfs maintenance mode (settings, banners, and startup failure cards).
abstract final class FileSharingActions {
  static String describeError(L10n l10n, Object error) => switch (error) {
    MissingPluginException() => l10n.fileSharingUnavailable,
    PlatformException(code: 'runtime_not_stopped') => l10n.phoneSafeStopIncomplete,
    PlatformException(code: 'saf_share_save_failed') => l10n.fileSharingSaveFailed,
    PlatformException(code: 'root_maintenance_active') => l10n.fileSharingErrorLocked,
    PlatformException(code: 'home_backup_unavailable') => l10n.fileSharingBackupUnavailable,
    PlatformException(code: 'home_backup_destination') => l10n.fileSharingBackupDestination,
    PlatformException(code: 'home_backup_failed') => l10n.fileSharingBackupFailed,
    _ => l10n.fileSharingErrorFailed,
  };

  /// Confirms with the user, stops the engine cleanly, and turns on rootfs
  /// maintenance mode. Returns true only when enabled.
  static Future<bool> enableRootMaintenance(BuildContext context, {bool showErrorNotice = true}) async {
    final l10n = context.l10n;
    final container = ProviderScope.containerOf(context, listen: false);
    final messenger = ScaffoldMessenger.maybeOf(context);
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(l10n.fileSharingEnableRootTitle),
        content: SingleChildScrollView(child: Text(l10n.fileSharingEnableRootBody)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: Text(l10n.commonCancel)),
          FilledButton(
            key: const ValueKey('root-maintenance-confirm'),
            style: FilledButton.styleFrom(
              backgroundColor: DshColors.of(dialog).danger,
              foregroundColor: DshColors.of(dialog).onDanger,
            ),
            onPressed: () => Navigator.pop(dialog, true),
            child: Text(l10n.fileSharingEnableRootConfirm),
          ),
        ],
      ),
    );
    if (confirmed != true) return false;
    try {
      await EngineControl.setRootMaintenance(container, enabled: true);
      return true;
    } catch (error) {
      if (showErrorNotice && messenger != null && messenger.mounted) {
        messenger.showSnackBar(SnackBar(content: Text(describeError(l10n, error))));
      }
      if (!showErrorNotice) rethrow;
      return false;
    }
  }

  /// Turns off rootfs maintenance mode and optionally starts the engine again.
  static Future<bool> disableRootMaintenance(
    BuildContext context, {
    bool restart = true,
    bool showErrorNotice = true,
  }) async {
    final l10n = context.l10n;
    final container = ProviderScope.containerOf(context, listen: false);
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      await EngineControl.setRootMaintenance(container, enabled: false, restartAfterDisable: restart);
      return true;
    } catch (error) {
      if (showErrorNotice && messenger != null && messenger.mounted) {
        messenger.showSnackBar(SnackBar(content: Text(describeError(l10n, error))));
      }
      if (!showErrorNotice) rethrow;
      return false;
    }
  }

  static Future<void> backupHome(BuildContext context) async {
    final l10n = context.l10n;
    var dshOnly = false;
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(l10n.fileSharingBackupTitle),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(l10n.fileSharingBackupBody),
              StatefulBuilder(
                builder: (_, update) => CheckboxListTile(
                  key: const ValueKey('saf-backup-dsh-only'),
                  contentPadding: EdgeInsets.zero,
                  title: Text(l10n.fileSharingBackupDshOnly),
                  subtitle: Text(l10n.fileSharingBackupDshOnlyHint),
                  value: dshOnly,
                  onChanged: (value) => update(() => dshOnly = value!),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog), child: Text(l10n.commonCancel)),
          FilledButton(
            key: const ValueKey('saf-backup-confirm'),
            onPressed: () => Navigator.pop(dialog, true),
            child: Text(l10n.commonContinue),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    final bridge = ProviderScope.containerOf(context, listen: false).read(runtimeBridgeProvider);
    final result = await bridge.backupHome(dshOnly: dshOnly);
    if (result != null && messenger.mounted) {
      messenger.showSnackBar(SnackBar(content: Text(l10n.fileSharingBackupSaved(result.files, result.skipped))));
    }
  }

  /// Attempts to launch Android DocumentsUI for [scope]; falls back to an
  /// explicit manual mount guide when the ROM hides DocumentsUI or no switch is on.
  static Future<void> openExternalFiles(BuildContext context, {required String scope}) async {
    final container = ProviderScope.containerOf(context, listen: false);
    final status = container.read(localRuntimeProvider).status;
    final hasOpenScope = status.workspaceShareEnabled || status.rootMaintenanceEnabled;
    if (!hasOpenScope) {
      await showMountGuide(context, needsSwitchFirst: true);
      return;
    }
    final opened = await container.read(runtimeBridgeProvider).openDocumentsUi(scope: scope);
    if (!opened && context.mounted) {
      await showMountGuide(context);
    }
  }

  /// Shows clear SAF mounting steps for MT Manager / Material Files.
  static Future<void> showMountGuide(BuildContext context, {bool needsSwitchFirst = false}) {
    final l10n = context.l10n;
    final body = needsSwitchFirst
        ? '${l10n.fileSharingMountGuideEnableFirst}\n\n${l10n.fileSharingMountGuideBody}'
        : l10n.fileSharingMountGuideBody;
    return showAppDialog<void>(
      context: context,
      builder: (dialog) => AlertDialog(
        key: const ValueKey('file-sharing-mount-guide'),
        title: Text(l10n.fileSharingMountGuideTitle),
        content: SingleChildScrollView(child: Text(body)),
        actions: [FilledButton(onPressed: () => Navigator.pop(dialog), child: Text(l10n.commonClose))],
      ),
    );
  }
}
