// Whether this app can control the computers on the DSH Remote account this computer is signed in to,
// and the plain words for when it cannot (设备 and the sidebar's computer switcher say the same).

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/computers_state.dart';
import '../../state/hosts_state.dart';
import '../../state/unified_hosts.dart';
import '../../ui/common/status_dot.dart';
import '../../ui/remote/host_status.dart';
import '../../ui/theme/theme.dart';
import '../this_computer.dart';
import 'desktop_bits.dart';

enum AccountReach {
  signedOut,

  /// Signed in by a phone's pairing code: reachable, but it may not reach others.
  hostOnly,

  /// The app is being added to the account.
  preparing,

  /// The host is too old to add the app to its account.
  outdated,
  failed,

  /// On the account, but its computers could not be listed yet.
  unlisted,
  ready,
}

/// Null while the host has not said whether it is signed in (or is too old to have an account at all).
AccountReach? watchAccountReach(WidgetRef ref) {
  final (known, signedIn, hostOnly) = ref.watch(
    thisComputerProvider.select(
      (c) => (c.remoteAccount != null, c.remoteAccount?.signedIn == true, c.remoteAccount?.hostOnly == true),
    ),
  );
  final account = ref.watch(relayAccountProvider), app = account.value;
  if (app != null && app.signedIn) {
    return app.hostsFailed && app.hosts.isEmpty ? AccountReach.unlisted : AccountReach.ready;
  }
  if (!known) return null;
  if (!signedIn) return AccountReach.signedOut;
  if (hostOnly) return AccountReach.hostOnly;
  if (account.isLoading || app?.loggingIn == true) return AccountReach.preparing;
  return app?.error == null ? AccountReach.outdated : AccountReach.failed;
}

/// How [host] is reached from here. Paired with this computer too, it keeps the paired route, which may
/// find it on this network even while the account has it offline.
({HostRef target, bool reachable, HostStatusView status}) accountComputer(
  RelayHost host,
  List<PairedComputer> computers,
  List<RelayHost> listed,
  HostRef active,
) {
  final paired = computers.where((c) => sameIdentityKey(c, host)).firstOrNull;
  return (
    target: paired == null ? HostRef.relay(host.id, name: host.name) : computerRowTarget(paired, listed, active),
    reachable: host.online || paired != null,
    status: host.online || paired == null
        ? HostStatusView.ofRelayHost(host)
        : HostStatusView(StatusTone.idle, appL10n.computerScopeLanOnly),
  );
}

/// Why there is nobody to control, and what to do about it.
class AccountReachNote extends ConsumerWidget {
  const AccountReachNote({super.key, required this.reach});

  final AccountReach reach;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n, theme = Theme.of(context), colors = DshColors.of(context);
    final text = switch (reach) {
      AccountReach.signedOut => l10n.desktopControlSignedOut,
      AccountReach.hostOnly => l10n.desktopRemoteHostOnlyHint,
      AccountReach.preparing => l10n.desktopControlPreparing,
      AccountReach.outdated => l10n.desktopControlOutdated,
      AccountReach.failed => ref.watch(relayAccountProvider).value!.error!,
      AccountReach.unlisted => l10n.desktopControlUnlisted,
      AccountReach.ready => l10n.desktopRemoteNoSiblingHosts,
    };
    final retry = switch (reach) {
      AccountReach.failed => () => ref.invalidate(relayAccountProvider),
      AccountReach.unlisted => () => unawaited(ref.read(relayAccountProvider.notifier).refresh()),
      _ => null,
    };
    return Row(
      key: ValueKey('account-reach-${reach.name}'),
      children: [
        if (reach == AccountReach.preparing) ...[
          const SizedBox.square(dimension: 13, child: CircularProgressIndicator(strokeWidth: 1.8)),
          const SizedBox(width: 9),
        ],
        Expanded(
          child: Text(text, style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary, height: 1.45)),
        ),
        if (retry != null) ...[
          const SizedBox(width: 8),
          DesktopHover(
            key: const ValueKey('account-reach-retry'),
            onTap: retry,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
              child: Text(
                l10n.commonRetry,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: theme.colorScheme.primary,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}
