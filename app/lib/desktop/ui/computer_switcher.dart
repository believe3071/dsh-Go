// Which computer the window is working with, at the foot of the sidebar, and the popover over it that
// switches: this computer, those on its DSH Remote account, paired ones and SSH hosts.
//
// ```
//   ╭──────────────────────────╮
//   │ ▭ 书房电脑               │
//   │   这台电脑 · 2 台设备在线 │
//   │ 同账号的其他电脑          │
//   │ ▭ 家里的服务器         ✓ │
//   │   已连接 · Linux         │
//   │ ─────────────────────── │
//   │ ⚙ 管理设备               │
//   ╰──────────────────────────╯
//   [ ▭ 家里的服务器  ⌄ ]  ⠿ ⚙
//     远程 · 已连接
// ```

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../remote/direct/direct_host.dart';
import '../../state/computers_state.dart';
import '../../state/connection_state.dart';
import '../../state/direct_hosts_state.dart';
import '../../state/hosts_state.dart';
import '../../state/unified_hosts.dart';
import '../../ui/common/status_dot.dart';
import '../../ui/remote/host_key_dialog.dart';
import '../../ui/remote/host_status.dart';
import '../../ui/theme/app_icons.dart';
import '../../ui/theme/theme.dart';
import '../this_computer.dart';
import 'account_reach.dart';
import 'desktop_bits.dart';

/// This computer's host as its row tells it.
({String name, StatusTone tone, String? trouble}) _watchHere(BuildContext context, WidgetRef ref) {
  final l10n = context.l10n;
  final (phase, name) = ref.watch(thisComputerProvider.select((c) => (c.phase, c.gateway?.name ?? '')));
  final (tone, trouble) = switch (phase) {
    ThisComputerPhase.starting => (StatusTone.busy, l10n.desktopStarting),
    ThisComputerPhase.failed => (StatusTone.error, l10n.desktopFailed),
    ThisComputerPhase.ready => (StatusTone.ok, null),
  };
  return (name: name.isEmpty ? l10n.desktopThisComputer : name, tone: tone, trouble: trouble);
}

bool _isHere(HostRef host) => host.isLocal || host.isThisComputer;

/// The row itself: [iconLeft] keeps its icon on the sidebar's line, folded or not.
class ComputerSwitcher extends ConsumerWidget {
  const ComputerSwitcher({
    super.key,
    required this.words,
    required this.iconLeft,
    required this.onSwitched,
    required this.onManage,
  });

  /// How much of the words shows: 0 with the sidebar folded.
  final double words;
  final double iconLeft;

  /// Another computer was picked and is the one in use.
  final VoidCallback onSwitched;
  final VoidCallback onManage;

  void _open(BuildContext context, WidgetRef ref) {
    final box = context.findRenderObject()! as RenderBox, navigator = Navigator.of(context, rootNavigator: true);
    // From the row, which stays: the popover may be closed while a computer's key is being checked.
    Future<bool> pick(HostRef host) async {
      final ok = await activateHost(context, ref, host);
      if (ok && context.mounted) onSwitched();
      return ok;
    }

    Future<void> retry(HostRef host) async {
      if (await activateHost(context, ref, host) && context.mounted) {
        ref.read(remoteConnectionProvider(host).notifier).retry();
      }
    }

    unawaited(
      navigator.push(
        _SwitcherRoute(
          anchor: box.localToGlobal(Offset.zero) & box.size,
          duration: AppMotion.of(context, AppMotion.quick),
          reverseDuration: AppMotion.of(context, AppMotion.press),
          label: context.l10n.desktopSwitchComputer,
          closeLabel: context.l10n.commonClose,
          themes: InheritedTheme.capture(from: context, to: navigator.context),
          child: _SwitcherPanel(onPick: pick, onRetry: retry, onManage: onManage),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n, theme = Theme.of(context), colors = DshColors.of(context), scheme = theme.colorScheme;
    final active = ref.watch(activeHostProvider), remote = !_isHere(active);
    final String name, line, label;
    final StatusTone tone;
    if (remote) {
      final status = watchHostStatus(ref, active);
      name = ref.watch(hostNameProvider(active)) ?? l10n.commonRemoteHost;
      tone = status.tone;
      line = '${l10n.remoteRemoteLabel} · ${status.label}';
      label = l10n.desktopSwitcherRemote(name, status.label);
    } else {
      final here = _watchHere(context, ref);
      name = here.name;
      tone = here.tone;
      line = here.trouble ?? l10n.desktopThisComputer;
      label = l10n.desktopSwitcherHere(name, here.trouble ?? l10n.desktopOnline);
    }
    final open = words > 0;
    return Tooltip(
      message: open ? '' : '$name · $line',
      excludeFromSemantics: true,
      child: DesktopHover(
        key: const ValueKey('desktop-computer-switcher'),
        onTap: () => _open(context, ref),
        semanticLabel: label,
        rest: remote ? remoteComputerFill(context) : null,
        border: remote ? remoteComputerLine(context) : null,
        child: ExcludeSemantics(
          child: Stack(
            children: [
              Positioned(
                left: iconLeft,
                top: 0,
                bottom: 0,
                child: Center(
                  child: ComputerGlyph(
                    icon: hostKindIcon(remote ? active.kind : HostKind.computer),
                    tone: tone,
                    tint: remote ? scheme.primary : scheme.onSurfaceVariant,
                  ),
                ),
              ),
              if (open)
                Positioned(
                  left: iconLeft + 20 + 11,
                  right: 6,
                  top: 0,
                  bottom: 0,
                  child: Opacity(
                    opacity: words,
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                name,
                                maxLines: 1,
                                softWrap: false,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w500),
                              ),
                              Text(
                                line,
                                maxLines: 1,
                                softWrap: false,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: tone == StatusTone.error
                                      ? colors.danger
                                      : remote
                                      ? scheme.primary
                                      : colors.textTertiary,
                                ),
                              ),
                            ],
                          ),
                        ),
                        Icon(AppIcons.dropdown, size: 14, color: remote ? scheme.primary : colors.textTertiary),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A route rather than an overlay: focus stays inside, Esc and a click beside it close it, and focus
/// goes back to the row.
class _SwitcherRoute extends PopupRoute<void> {
  _SwitcherRoute({
    required this.anchor,
    required Duration duration,
    required Duration reverseDuration,
    required this.label,
    required String closeLabel,
    required this.themes,
    required this.child,
  }) : transitionDuration = duration,
       reverseTransitionDuration = reverseDuration,
       barrierLabel = closeLabel;

  static const _width = 312.0, _gap = 6.0;

  /// Room kept above for the title bar.
  static const _top = 48.0;

  final Rect anchor;
  final String label;
  final CapturedThemes themes;
  final Widget child;

  @override
  final Duration transitionDuration;
  @override
  final Duration reverseTransitionDuration;
  @override
  final String barrierLabel;
  @override
  Color? get barrierColor => null;
  @override
  bool get barrierDismissible => true;

  @override
  Widget buildPage(BuildContext context, Animation<double> animation, Animation<double> secondaryAnimation) {
    final window = MediaQuery.sizeOf(context);
    return Stack(
      children: [
        Positioned(
          left: anchor.left,
          bottom: window.height - anchor.top + _gap,
          width: math.min(_width, window.width - anchor.left * 2),
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: anchor.top - _gap - _top),
            child: themes.wrap(
              Semantics(
                scopesRoute: true,
                namesRoute: true,
                explicitChildNodes: true,
                label: label,
                child: child,
              ),
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    final shown = CurvedAnimation(parent: animation, curve: AppMotion.enter, reverseCurve: AppMotion.exit);
    return FadeTransition(
      opacity: shown,
      child: AnimatedBuilder(
        animation: shown,
        child: child,
        builder: (context, child) => Transform.translate(offset: Offset(0, 6 * (1 - shown.value)), child: child),
      ),
    );
  }
}

class _SwitcherPanel extends ConsumerStatefulWidget {
  const _SwitcherPanel({required this.onPick, required this.onRetry, required this.onManage});

  /// Whether it is the one in use now.
  final Future<bool> Function(HostRef host) onPick;
  final Future<void> Function(HostRef host) onRetry;
  final VoidCallback onManage;

  @override
  ConsumerState<_SwitcherPanel> createState() => _SwitcherPanelState();
}

class _SwitcherPanelState extends ConsumerState<_SwitcherPanel> {
  /// Picked, its key being checked.
  HostRef? _opening;
  bool _failed = false;

  Future<void> _pick(HostRef host) async {
    setState(() {
      _opening = host;
      _failed = false;
    });
    var ok = false, failed = false;
    try {
      ok = await widget.onPick(host);
    } catch (_) {
      failed = true;
    }
    if (!mounted) return;
    if (ok) return Navigator.pop(context);
    setState(() {
      _opening = null;
      _failed = failed;
    });
  }

  Future<void> _retry(HostRef host) async {
    setState(() => _failed = false);
    try {
      await widget.onRetry(host);
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n, theme = Theme.of(context), colors = DshColors.of(context);
    watchRelayPresence(context, ref);
    final active = ref.watch(activeHostProvider);
    final reach = watchAccountReach(ref);
    final known = ref.watch(relayAccountProvider).value?.hosts ?? const <RelayHost>[];
    final listed = [
      ...known,
      // The one in use keeps its row when the account's list cannot be read.
      if (active.kind == HostKind.relay && !known.any((h) => h.id == active.id))
        RelayHost(id: active.id, name: active.name ?? l10n.commonRemoteHost, online: false),
    ];
    final computers = ref.watch(computersProvider).computers;
    final paired = [
      for (final c in computers)
        if (matchingRelayHost(c, listed) == null) c,
    ];
    final ssh = ref.watch(hostsProvider).ssh;
    final direct = ref.watch(directHostsProvider).value ?? const <DirectHost>[];
    final alone = listed.isEmpty && computers.isEmpty && ssh.isEmpty && direct.isEmpty;
    // Sign-in that was never wanted is not worth a word once there is another computer to pick.
    final note =
        reach != null &&
        (alone || const {AccountReach.preparing, AccountReach.failed, AccountReach.unlisted}.contains(reach));
    final online = ref.watch(thisComputerProvider.select((c) => c.gateway?.devices.where((d) => d.online).length ?? 0));
    final here = _watchHere(context, ref);
    Widget heading(String text) => Padding(
      padding: const EdgeInsets.fromLTRB(10, 10, 10, 4),
      child: Semantics(
        header: true,
        child: Text(
          text,
          style: theme.textTheme.labelSmall?.copyWith(color: colors.textTertiary, fontWeight: FontWeight.w500),
        ),
      ),
    );
    return GlassSurface(
      key: const ValueKey('desktop-computer-popover'),
      tier: GlassTier.sheet,
      borderRadius: AppShape.radiusMd,
      child: Material(
        type: MaterialType.transparency,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(5),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _Trouble(onRetry: _retry),
                    if (_failed)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
                        child: Text(
                          l10n.desktopRemoteActionFailed,
                          style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error),
                        ),
                      ),
                    _ComputerRow(
                      host: HostRef.thisComputer,
                      onPick: _opening == null ? _pick : null,
                      opening: _opening == HostRef.thisComputer,
                      name: here.name,
                      about: [
                        if (here.name != l10n.desktopThisComputer) l10n.desktopThisComputer,
                        here.trouble ?? (online > 0 ? l10n.desktopDevicesOnline(online) : l10n.desktopNoDeviceOnline),
                      ].join(' · '),
                      tone: here.tone,
                      active: _isHere(active),
                    ),
                    if (listed.isNotEmpty) heading(l10n.desktopRemoteSiblingHosts),
                    for (final h in listed)
                      () {
                        final computer = accountComputer(h, computers, listed, active);
                        return _ComputerRow(
                          host: computer.target,
                          onPick: _opening == null ? _pick : null,
                          opening: _opening == computer.target,
                          name: ref.watch(hostNameProvider(HostRef.relay(h.id))) ?? h.name,
                          about: h.platform == null ? '' : RelayHost.platformLabel(h.platform!),
                          status: computer.status,
                          active: active == computer.target,
                          enabled: computer.reachable,
                        );
                      }(),
                    if (paired.isNotEmpty) heading(l10n.desktopPairedComputers),
                    for (final c in paired)
                      _ComputerRow(
                        host: HostRef.computer(c.id),
                        onPick: _opening == null ? _pick : null,
                        opening: _opening == HostRef.computer(c.id),
                        name: c.name,
                        about: unifiedComputerSubtitle(c, l10n: l10n),
                        active: active == HostRef.computer(c.id),
                      ),
                    if (ssh.isNotEmpty) heading(l10n.desktopSshTitle),
                    for (final h in ssh)
                      _ComputerRow(
                        host: HostRef.ssh(h.id),
                        onPick: _opening == null ? _pick : null,
                        opening: _opening == HostRef.ssh(h.id),
                        name: h.name,
                        about: h.address,
                        status: watchInactiveSsh(ref, h.id),
                        active: active == HostRef.ssh(h.id),
                      ),
                    if (direct.isNotEmpty) heading('DSH Web'),
                    for (final h in direct)
                      _ComputerRow(
                        host: HostRef.direct(h.id),
                        onPick: _opening == null ? _pick : null,
                        opening: _opening == HostRef.direct(h.id),
                        name: h.name,
                        about: h.url.host,
                        active: active == HostRef.direct(h.id),
                      ),
                    if (note)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(10, 8, 6, 8),
                        child: AccountReachNote(reach: reach),
                      ),
                  ],
                ),
              ),
            ),
            Divider(height: 1, thickness: 0.5, color: DshSurfaces.of(context).card.hairline),
            Padding(
              padding: const EdgeInsets.all(5),
              child: DesktopHover(
                key: const ValueKey('desktop-computer-manage'),
                onTap: () {
                  Navigator.pop(context);
                  widget.onManage();
                },
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  child: Row(
                    children: [
                      SizedBox(width: 20, child: Icon(AppIcons.configure, size: 17, color: colors.textTertiary)),
                      const SizedBox(width: 12),
                      Expanded(child: Text(l10n.desktopManageDevices, style: theme.textTheme.bodyMedium)),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Why the computer in use is not answering, and another try.
class _Trouble extends ConsumerWidget {
  const _Trouble({required this.onRetry});

  final Future<void> Function(HostRef host) onRetry;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n, theme = Theme.of(context), colors = DshColors.of(context);
    final active = ref.watch(activeHostProvider);
    final String text;
    final VoidCallback? retry;
    if (_isHere(active)) {
      if (ref.watch(thisComputerProvider.select((c) => c.phase)) != ThisComputerPhase.failed) {
        return const SizedBox.shrink();
      }
      text = l10n.desktopFailedText;
      retry = () => unawaited(ref.read(thisComputerProvider.notifier).retry());
    } else {
      final link = ref.watch(hostLinkStatusProvider(active)).value ?? HostLinkStatus.idle;
      final failed = link.phase == HostLinkPhase.failed;
      if (!failed && link.phase != HostLinkPhase.reconnecting) return const SizedBox.shrink();
      text = link.error?.message ?? link.summary;
      // A changed key is confirmed again on the way ([activateHost]); an SSH host's in its own form.
      retry = link.canRetry || failed && active.kind == HostKind.relay
          ? () => unawaited(onRetry(active))
          : null;
    }
    return Container(
      key: const ValueKey('desktop-computer-trouble'),
      margin: const EdgeInsets.only(bottom: 5),
      padding: const EdgeInsets.fromLTRB(10, 8, 6, 8),
      decoration: BoxDecoration(color: desktopWell(context), borderRadius: AppShape.radiusSm),
      child: Row(
        children: [
          SizedBox(width: 20, child: Icon(AppIcons.warning, size: 16, color: colors.warning)),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              text,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant, height: 1.4),
            ),
          ),
          if (retry != null) ...[
            const SizedBox(width: 6),
            DesktopHover(
              key: const ValueKey('desktop-computer-retry'),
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
      ),
    );
  }
}

class _ComputerRow extends ConsumerWidget {
  const _ComputerRow({
    required this.host,
    required this.name,
    required this.about,
    required this.active,
    required this.onPick,
    this.opening = false,
    this.status,
    this.tone,
    this.enabled = true,
  });

  final HostRef host;
  final String name;
  final String about;
  final bool active;

  /// Null while any computer is being opened: the later answer would win.
  final ValueChanged<HostRef>? onPick;
  final bool opening;

  /// What is known without connecting; the one in use tells how its connection is.
  final HostStatusView? status;

  /// For this computer, whose [about] has its state in it.
  final StatusTone? tone;
  final bool enabled;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context), colors = DshColors.of(context), scheme = theme.colorScheme;
    final view = active && !host.isThisComputer ? watchHostStatus(ref, host) : status;
    final line = [?view?.label, if (about.isNotEmpty) about].join(' · ');
    final usable = enabled || active;
    return Semantics(
      inMutuallyExclusiveGroup: true,
      enabled: usable,
      child: DesktopHover(
        key: ValueKey('desktop-computer-${host.kind.name}-${host.id}'),
        onTap: usable && onPick != null ? () => active ? Navigator.pop(context) : onPick!(host) : null,
        selected: active,
        semanticLabel: line.isEmpty ? name : '$name，$line',
        rest: active ? (host.isThisComputer ? desktopWell(context) : remoteComputerFill(context)) : null,
        child: ExcludeSemantics(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            child: Row(
              children: [
                ComputerGlyph(icon: hostKindIcon(host.kind), tone: tone ?? view?.tone, dim: !usable),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                          color: usable ? scheme.onSurface : colors.textTertiary,
                        ),
                      ),
                      if (line.isNotEmpty)
                        Text(
                          line,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall?.copyWith(color: colors.textTertiary),
                        ),
                    ],
                  ),
                ),
                if (active || opening) ...[
                  const SizedBox(width: 8),
                  SizedBox.square(
                    dimension: 17,
                    child: opening
                        ? const Padding(padding: EdgeInsets.all(2), child: CircularProgressIndicator(strokeWidth: 1.8))
                        : Icon(AppIcons.selected, size: 17, color: scheme.primary),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
