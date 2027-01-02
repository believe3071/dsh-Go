import 'dart:async';

import 'package:dsh_remote/dsh_remote.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../feel/feel.dart';
import '../../../l10n/l10n.dart';
import '../../../state/agent_backend_state.dart';
import '../../../state/agent_live_state.dart';
import '../../../state/remote_attention_state.dart';
import '../../../state/remote_web_state.dart';
import '../../../state/sessions_state.dart';
import '../../common/app_sheet.dart' show SheetGroup;
import '../../common/brief_notice.dart';
import '../../common/empty_view.dart';
import '../../common/list_page_row.dart' show ListPageRow;
import '../../common/overview_card.dart' show OverviewChevron;
import '../../common/pressable.dart';
import '../../common/status_dot.dart';
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import '../page_frame.dart';
import 'drawer_actions.dart' show copySessionId;

bool _current(WidgetRef ref, RemoteHostSession session) =>
    identical(liveRemoteSession(ref.read(remoteAttentionConnectionProvider), RemoteAttentionInbox.capability), session);

typedef _InboxTarget = ({RemoteAttentionItem item, AgentLiveSession? agent});

class RemoteAttentionRow extends ConsumerWidget {
  const RemoteAttentionRow({super.key, required this.onClose});

  final VoidCallback onClose;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final session = ref.watch(remoteAttentionSessionProvider);
    if (session == null) return const SizedBox.shrink();
    final l = context.l10n;
    final data = ref.watch(remoteAttentionItemsProvider(session));
    final items = data.asData?.value;
    final waiting = items?.where((item) => item.waiting).length ?? 0;
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    Future<void> open() async {
      final target = await Navigator.of(context).push<_InboxTarget>(MaterialPageRoute(builder: (_) => _Inbox(session)));
      if (target == null || !context.mounted || !_current(ref, session)) return;
      if (target.agent case final agent?) {
        unawaited(ref.read(agentBackendChoiceProvider.notifier).select(agent.backendId));
        final summary = AgentSessionSummary(
          id: agent.sessionId,
          cwd: agent.cwd,
          title: agent.title ?? target.item.title,
          model: agent.model,
        );
        unawaited(ref.read(agentChatProvider.notifier).resume(summary, attachOnly: true));
      } else {
        // Selecting the focused DSH chat won't fire the shell's usual
        // on-change listener when an external engine is open.
        if (ref.read(activeAgentBackendProvider) != null) {
          unawaited(ref.read(agentBackendChoiceProvider.notifier).select(null));
        }
        ref.read(currentSessionProvider.notifier).select(target.item.sessionId);
      }
      onClose();
    }

    final marker = waiting > 0
        ? Text(
            '${l.remoteAttentionPending} $waiting',
            style: AppType.tabular(
              theme.textTheme.labelMedium!.copyWith(color: colors.warning, fontWeight: FontWeight.w500),
            ),
          )
        : data.hasError
        ? Icon(AppIcons.warning, size: 16, color: colors.warning)
        : items != null && items.isNotEmpty
        ? Text(
            '${items.length}',
            style: AppType.tabular(theme.textTheme.bodySmall!.copyWith(color: colors.textTertiary)),
          )
        : null;

    // A row on the list's own grid: the title on the 20 line, and at the end
    // the one quiet marker a conversation row has.
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 0, 10, 4),
      child: Semantics(
        button: true,
        child: Pressable(
          scale: 0.985,
          behavior: HitTestBehavior.translucent,
          child: Material(
            type: MaterialType.transparency,
            child: InkWell(
              customBorder: Squircle.border(AppShape.md),
              splashFactory: rowSplash(context),
              onTap: feelTap(() => unawaited(open())),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 44),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  child: Row(
                    spacing: 10,
                    children: [
                      Expanded(
                        child: Text(
                          l.remoteAttentionTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyLarge?.copyWith(
                            fontSize: 15,
                            height: 1.4,
                            color: theme.colorScheme.onSurface,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                      ?marker,
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Inbox extends ConsumerWidget {
  const _Inbox(this.session);

  final RemoteHostSession session;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = context.l10n;
    if (ref.watch(remoteAttentionSessionProvider) != session) {
      return AppPage.list(
        title: l.remoteAttentionTitle,
        children: [EmptyView(icon: AppIcons.offline, title: l.remoteAttentionChanged)],
      );
    }
    final provider = remoteAttentionItemsProvider(session);
    final data = ref.watch(provider);
    final unread = data.asData?.value.where((item) => item.unread).toList();
    return AppPage.list(
      title: l.remoteAttentionTitle,
      actions: [
        if (unread != null && unread.length > 1)
          GlassIconButton(
            icon: AppIcons.markAllRead,
            tooltip: l.remoteForumMarkAllRead,
            onPressed: () => _read(context, ref, unread),
          ),
      ],
      children: data.when(
        loading: () => [
          const Padding(
            padding: EdgeInsets.only(top: 48),
            child: Center(child: SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2))),
          ),
        ],
        error: (_, _) => [
          EmptyView(
            icon: AppIcons.offline,
            title: l.commonFailedTryAgain,
            actionLabel: l.commonRetry,
            onAction: () => ref.invalidate(provider),
          ),
        ],
        data: (items) => [
          if (items.isEmpty)
            EmptyView(icon: AppIcons.mail, title: l.remoteAttentionEmpty)
          else
            SheetGroup(children: [for (final item in items) _tile(context, ref, item)]),
        ],
      ),
    );
  }

  Future<void> _read(BuildContext context, WidgetRef ref, List<RemoteAttentionItem> items) async {
    if (!_current(ref, session)) return;
    try {
      await session.markAttentionResultsRead(items);
    } on Object {
      if (context.mounted && _current(ref, session)) showBriefNotice(context, context.l10n.commonFailedTryAgain);
    }
  }

  // Remote prefixes its IDs with the adapter. The agent Host supplies the
  // actual start directory; an inbox workspace label is only a display name.
  AgentLiveSession? _liveAgent(WidgetRef ref, RemoteAttentionItem item) {
    if (item.mode != 'agent') return null;
    final prefix = switch (item.backend) {
      'codex' => 'codex',
      'acp' => item.adapter,
      _ => null,
    };
    if (prefix == null) return null;
    final backend = item.backend == 'acp' ? 'acp:$prefix' : prefix;
    final live = ref.watch(agentLiveProvider).asData?.value;
    return live?.where((s) => s.backendId == backend && '$prefix:${s.sessionId}' == item.sessionId).firstOrNull;
  }

  Widget _tile(BuildContext context, WidgetRef ref, RemoteAttentionItem item) {
    final l = context.l10n;
    final (status, tone) = switch (item.status) {
      AttentionStatus.question => (l.activityWaitingAnswer, StatusTone.warn),
      AttentionStatus.approval => (l.activityWaitingApproval, StatusTone.warn),
      AttentionStatus.running => (l.commonRunning, StatusTone.busy),
      AttentionStatus.failedUnread => (l.commonFailed, StatusTone.error),
      AttentionStatus.completedUnread => (l.commonCompleted, StatusTone.ok),
    };
    final backend = switch (item.backend) {
      'harness' => 'DSH',
      'codex' => 'Codex',
      'acp' => item.adapter ?? 'ACP',
      'ds-bot' => 'DS Bot',
      _ => item.backend,
    };
    final agent = _liveAgent(ref, item);
    final canOpen = agent != null || item.isDshChat && session.hasDsh;
    final info = [status, backend, if (item.workspace?.isNotEmpty ?? false) item.workspace].join(' · ');
    return _InboxRow(
      key: ValueKey(item.id),
      title: item.title.isEmpty ? l.commonUntitledChat : item.title,
      tone: tone,
      info: info,
      summary: item.summary,
      onTap: canOpen
          ? () {
              if (_current(ref, session)) Navigator.pop(context, (item: item, agent: agent));
            }
          : null,
      actions: [
        if (item.unread) (AppIcons.done, l.remoteAttentionRead, () => _read(context, ref, [item])),
        if (!canOpen || agent != null)
          (
            AppIcons.copy,
            l.shellCopySessionId,
            () {
              if (_current(ref, session)) unawaited(copySessionId(context, item.sessionId));
            },
          ),
      ],
    );
  }
}

/// [ListPageRow]'s grid with a second detail line and keys before the chevron:
/// the title, 「● 状态 · 来源 · 工作区」, then the summary.
class _InboxRow extends StatelessWidget {
  const _InboxRow({
    super.key,
    required this.title,
    required this.tone,
    required this.info,
    required this.summary,
    required this.onTap,
    required this.actions,
  });

  final String title;
  final StatusTone tone;
  final String info;
  final String? summary;
  final VoidCallback? onTap;
  final List<(IconData, String, VoidCallback)> actions;

  static const _key = 40.0;
  static const _glyph = 18.0;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final detail = theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary);
    return InkWell(
      onTap: feelTap(onTap),
      splashFactory: rowSplash(context),
      child: Padding(
        padding: EdgeInsetsDirectional.only(
          start: ListPageRow.horizontal,
          top: 10,
          // The last key's glyph, not its box, ends on the row's 16 edge.
          end: onTap != null
              ? ListPageRow.trailingPad
              : actions.isEmpty
              ? ListPageRow.horizontal
              : ListPageRow.horizontal - (_key - _glyph) / 2,
          bottom: 10,
        ),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyLarge?.copyWith(
                      fontSize: 15,
                      height: 1.4,
                      color: theme.colorScheme.onSurface,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Row(
                    spacing: 6,
                    children: [
                      StatusDot(tone: tone, size: 6),
                      Expanded(
                        child: Text(info, maxLines: 1, overflow: TextOverflow.ellipsis, style: detail),
                      ),
                    ],
                  ),
                  if (summary case final summary? when summary.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(summary, maxLines: 3, overflow: TextOverflow.ellipsis, style: detail),
                  ],
                ],
              ),
            ),
            if (actions.isNotEmpty) const SizedBox(width: 4),
            for (final (icon, tooltip, onPressed) in actions)
              IconButton(
                icon: Icon(icon, size: _glyph),
                tooltip: tooltip,
                color: colors.textTertiary,
                style: IconButton.styleFrom(
                  fixedSize: const Size.square(_key),
                  minimumSize: const Size.square(_key),
                  padding: EdgeInsets.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: onPressed,
              ),
            if (onTap != null) ...[const SizedBox(width: 4), const OverviewChevron()],
          ],
        ),
      ),
    );
  }
}
