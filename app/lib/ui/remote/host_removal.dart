import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../remote/relay/relay_backend.dart';
import '../../state/computers_state.dart';
import '../../state/hosts_state.dart';
import '../bots/bot_sheets.dart' show confirmDelete;
import '../common/app_dialog.dart';
import '../theme/theme.dart';

/// Null on cancellation, false when the updated host list could not be saved.
Future<bool?> removeSshHost(BuildContext context, WidgetRef ref, SshHostConfig host) async {
  final l10n = context.l10n;
  final ok = await confirmDelete(
    context,
    title: l10n.remoteDeleteHostTitle(host.name),
    body: l10n.remoteDeleteHostBody,
  );
  if (!ok || !context.mounted) return null;
  Feel.thud();
  return ref.read(hostsProvider.notifier).removeSsh(host.id);
}

Future<void> removePairedComputer(BuildContext context, WidgetRef ref, PairedComputer computer) async {
  final l10n = context.l10n;
  final messenger = ScaffoldMessenger.maybeOf(context);
  final computers = ref.read(computersProvider.notifier);
  final sure = await showAppDialog<bool>(
    context: context,
    builder: (dialog) => AlertDialog(
      title: Text(l10n.computerRemoveTitle(computer.name)),
      content: Text(l10n.computerRemoveBody),
      actions: [
        TextButton(onPressed: () => Navigator.pop(dialog, false), child: Text(l10n.commonCancel)),
        FilledButton(onPressed: () => Navigator.pop(dialog, true), child: Text(l10n.computerRemove)),
      ],
    ),
  );
  if (sure == true && context.mounted) {
    try {
      await computers.remove(computer.id);
    } on Object {
      if (context.mounted) {
        messenger
          ?..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text(l10n.commonFailedTryAgain)));
      }
    }
  }
}

// Refresh, the snackbar and confirmation can all outlive a sign-in.
(RelayBackend, String)? relayRemovalOwner(WidgetRef ref) {
  final account = ref.read(relayAccountProvider);
  final user = account.isLoading ? null : account.asData?.value.user;
  return user == null ? null : (ref.read(relayBackendProvider), user.id);
}

bool canRemoveRelayHost(WidgetRef ref, RelayHost host) {
  final account = ref.read(relayAccountProvider).asData?.value;
  final current = account?.hostById(host.id);
  return current != null &&
      !current.online &&
      current.identityKey == host.identityKey &&
      ref.read(activeHostProvider) != HostRef.relay(host.id);
}

Future<void> removeOfflineRelayHost(
  BuildContext context,
  WidgetRef ref,
  RelayHost host, {
  VoidCallback? openConsole,
}) async {
  final owner = relayRemovalOwner(ref);
  if (owner == null || !canRemoveRelayHost(ref, host)) return;
  final l10n = context.l10n;
  final messenger = ScaffoldMessenger.maybeOf(context);
  final sure = await showAppDialog<bool>(
    context: context,
    builder: (dialog) => AlertDialog(
      title: Text(l10n.remoteRemoveHostTitle(host.name)),
      content: Text(l10n.remoteRemoveHostBody),
      actions: [
        TextButton(onPressed: () => Navigator.pop(dialog, false), child: Text(l10n.commonCancel)),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: DshColors.of(dialog).danger,
            foregroundColor: Theme.of(dialog).colorScheme.onError,
          ),
          onPressed: () => Navigator.pop(dialog, true),
          child: Text(l10n.desktopRemove),
        ),
      ],
    ),
  );
  if (sure != true || !context.mounted || relayRemovalOwner(ref) != owner || !canRemoveRelayHost(ref, host)) return;
  try {
    await ref.read(relayAccountProvider.notifier).removeHost(host);
    if (!context.mounted || relayRemovalOwner(ref) != owner) return;
    messenger
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(l10n.remoteHostRemoved(host.name))));
  } on HostLinkError catch (error) {
    if (!context.mounted || relayRemovalOwner(ref) != owner) return;
    messenger
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          persist: false,
          content: Text(error.message),
          action: error.kind == HostLinkErrorKind.unavailable && openConsole != null
              ? SnackBarAction(label: l10n.remoteOpenConsoleShort, onPressed: openConsole)
              : null,
        ),
      );
  } on Object {
    if (!context.mounted || relayRemovalOwner(ref) != owner) return;
    messenger
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(l10n.commonFailedTryAgain)));
  }
}
