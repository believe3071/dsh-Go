// Another computer on this computer's DSH Remote account, on 设备: control it, or have it in the hive.

import 'package:dsh_client/dsh_client.dart' show RemoteAccountHost;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/computers_state.dart';
import '../../state/connection_state.dart';
import '../../state/hosts_state.dart';
import '../../ui/common/status_dot.dart';
import '../../ui/remote/host_status.dart';
import '../../ui/theme/app_icons.dart';
import '../../ui/theme/theme.dart';
import 'account_reach.dart';
import 'desktop_bits.dart';

class AccountComputerRow extends ConsumerWidget {
  const AccountComputerRow({
    super.key,
    required this.host,
    required this.inHive,
    required this.hiveBusy,
    required this.onHive,
    required this.onRemove,
    required this.opening,
    required this.onControl,
  });

  final RemoteAccountHost host;
  final bool inHive;
  final bool hiveBusy;
  final VoidCallback onHive;
  final VoidCallback onRemove;

  /// The computer whose key is being checked before the first connection, this one or another.
  final HostRef? opening;

  /// Null while any computer is being opened: the later answer would win.
  final ValueChanged<HostRef>? onControl;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n, theme = Theme.of(context), colors = DshColors.of(context), scheme = theme.colorScheme;
    final active = ref.watch(activeHostProvider);
    final listed = ref.watch(relayAccountProvider).value?.hosts ?? const <RelayHost>[];
    final relay = listed.where((h) => h.id == host.id).firstOrNull;
    // Known to the host alone (the app signed out, say), it can still be the one in use.
    final computer = accountComputer(
      relay ??
          RelayHost(
            id: host.id,
            name: host.name,
            online: host.online,
            platform: host.platform,
            identityKey: host.identityKey,
          ),
      ref.watch(computersProvider).computers,
      listed,
      active,
    );
    final inUse = active == computer.target;
    final online = relay?.online ?? host.online;
    final controllable = computer.reachable && (relay != null || computer.target.kind == HostKind.computer);
    final name = ref.watch(hostNameProvider(HostRef.relay(host.id))) ?? host.name;
    final status = inUse ? watchHostStatus(ref, active) : computer.status;
    final about = [
      status.label,
      if (host.platform.isNotEmpty) RelayHost.platformLabel(host.platform),
      if (inHive) l10n.desktopRemoteInHive,
      if (host.harnessVersion case final v? when v.isNotEmpty) 'Harness $v',
    ].join(' · ');
    final buttonStyle = ButtonStyle(
      minimumSize: const WidgetStatePropertyAll(Size(0, 32)),
      padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 14)),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      visualDensity: VisualDensity.standard,
      shape: const WidgetStatePropertyAll(SquircleBorder(borderRadius: AppShape.radiusSm)),
      textStyle: WidgetStatePropertyAll(theme.textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w600)),
    );
    const spinner = SizedBox.square(dimension: 13, child: CircularProgressIndicator(strokeWidth: 1.8));
    final actions = [
      if (inUse && watchHostRetry(ref, active))
        DesktopKey(
          key: ValueKey('devices-remote-host-reconnect-${host.id}'),
          icon: AppIcons.reconnecting,
          tooltip: l10n.remoteReconnect,
          onPressed: () => ref.read(remoteConnectionProvider(active).notifier).retry(),
        ),
      if (inHive || online)
        TextButton(
          key: ValueKey('devices-remote-host-action-${host.id}'),
          style: buttonStyle.copyWith(
            foregroundColor: WidgetStatePropertyAll(scheme.onSurfaceVariant),
            padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 10)),
            textStyle: WidgetStatePropertyAll(theme.textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w500)),
          ),
          onPressed: hiveBusy ? null : onHive,
          child: hiveBusy
              ? spinner
              : Text(inHive ? l10n.desktopSshLeaveHive : l10n.desktopRemoteJoinHive),
        )
      else if (!inUse)
        DesktopKey(
          key: ValueKey('devices-remote-host-remove-${host.id}'),
          icon: AppIcons.remove,
          tooltip: l10n.remoteRemoveHost,
          onPressed: hiveBusy ? null : onRemove,
        ),
      if (inUse)
        FilledButton.tonal(
          key: ValueKey('devices-remote-host-back-${host.id}'),
          // The tonal fill would sink into the tinted row.
          style: buttonStyle.copyWith(
            backgroundColor: WidgetStatePropertyAll(DshSurfaces.of(context).pill.fill),
            foregroundColor: WidgetStatePropertyAll(scheme.primary),
          ),
          onPressed: onControl == null ? null : () => onControl!(HostRef.thisComputer),
          child: Text(l10n.desktopBackToThisComputer),
        )
      else if (controllable)
        FilledButton(
          key: ValueKey('devices-remote-host-control-${host.id}'),
          style: buttonStyle,
          onPressed: onControl == null ? null : () => onControl!(computer.target),
          child: opening == computer.target ? spinner : Text(l10n.desktopControl, semanticsLabel: '${l10n.desktopControl} $name'),
        ),
    ];
    final words = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Flexible(
              child: Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium?.copyWith(
                  fontWeight: FontWeight.w500,
                  color: online || inUse ? scheme.onSurface : scheme.onSurfaceVariant,
                ),
              ),
            ),
            if (inUse) ...[
              const SizedBox(width: 8),
              Text(
                l10n.desktopControlling,
                key: const ValueKey('devices-remote-host-in-use'),
                style: theme.textTheme.labelSmall?.copyWith(color: scheme.primary, fontWeight: FontWeight.w600),
              ),
            ],
          ],
        ),
        const SizedBox(height: 1),
        Text(
          about,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodySmall?.copyWith(
            color: status.tone == StatusTone.error ? colors.danger : colors.textTertiary,
          ),
        ),
      ],
    );
    return AnimatedContainer(
      key: ValueKey('devices-remote-host-${host.id}'),
      duration: AppMotion.of(context, AppMotion.quick),
      curve: AppMotion.std,
      constraints: const BoxConstraints(minHeight: 52),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: inUse
          ? remoteComputerDecoration(context)
          : const BoxDecoration(borderRadius: AppShape.radiusSm, border: Border.fromBorderSide(_noLine)),
      child: LayoutBuilder(
        builder: (context, box) {
          final glyph = ComputerGlyph(icon: AppIcons.computer, tone: status.tone, dim: !online && !inUse);
          if (box.maxWidth >= 400) {
            return Row(
              children: [
                glyph,
                const SizedBox(width: 12),
                Expanded(child: words),
                for (final action in actions) ...[const SizedBox(width: 6), action],
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  glyph,
                  const SizedBox(width: 12),
                  Expanded(child: words),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(alignment: WrapAlignment.end, spacing: 6, runSpacing: 6, children: actions),
            ],
          );
        },
      ),
    );
  }

  static const _noLine = BorderSide(color: Colors.transparent, width: 0.75);
}
