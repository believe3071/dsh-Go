import 'dart:async';

import 'package:dsh_remote/dsh_remote.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/l10n.dart';
import '../../../state/agent_backend_state.dart';
import '../../../state/agent_live_state.dart';
import '../../../state/remote_attention_state.dart';
import '../../../state/remote_web_state.dart';
import '../../../state/sessions_state.dart';
import '../../common/brief_notice.dart';
import '../../theme/app_icons.dart';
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
    return ListTile(
      dense: true,
      leading: const Icon(AppIcons.mail, size: 20),
      title: Text(l.remoteAttentionTitle, maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: waiting > 0
          ? Badge(label: Text('${l.remoteAttentionPending} $waiting'))
          : data.hasError
          ? const Icon(AppIcons.warning)
          : Text(items == null ? '…' : '${items.length}'),
      onTap: () async {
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
      },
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
      return AppPage.list(title: l.remoteAttentionTitle, children: [Text(l.remoteAttentionChanged)]);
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
        loading: () => [const Center(child: CircularProgressIndicator())],
        error: (_, _) => [
          Text(l.commonFailedTryAgain),
          TextButton(onPressed: () => ref.invalidate(provider), child: Text(l.commonRetry)),
        ],
        data: (items) => [
          if (items.isEmpty) Text(l.remoteAttentionEmpty),
          for (final item in items) _tile(context, ref, item),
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
    final (status, icon) = switch (item.status) {
      AttentionStatus.question => (l.activityWaitingAnswer, AppIcons.question),
      AttentionStatus.approval => (l.activityWaitingApproval, AppIcons.toConfirm),
      AttentionStatus.running => (l.commonRunning, AppIcons.running),
      AttentionStatus.failedUnread => (l.commonFailed, AppIcons.error),
      AttentionStatus.completedUnread => (l.commonCompleted, AppIcons.completed),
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
    return ListTile(
      key: ValueKey(item.id),
      contentPadding: EdgeInsets.zero,
      leading: Icon(icon),
      title: Text(item.title.isEmpty ? l.commonUntitledChat : item.title, maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(info),
          if (item.summary case final summary? when summary.isNotEmpty)
            Text(summary, maxLines: 3, overflow: TextOverflow.ellipsis),
        ],
      ),
      onTap: canOpen
          ? () {
              if (_current(ref, session)) Navigator.pop(context, (item: item, agent: agent));
            }
          : null,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (item.unread)
            IconButton(
              icon: const Icon(AppIcons.done),
              tooltip: l.remoteAttentionRead,
              onPressed: () => _read(context, ref, [item]),
            ),
          if (!canOpen || agent != null)
            IconButton(
              icon: const Icon(AppIcons.copy),
              tooltip: l.shellCopySessionId,
              onPressed: () {
                if (_current(ref, session)) unawaited(copySessionId(context, item.sessionId));
              },
            ),
          if (canOpen) const Icon(AppIcons.disclosure),
        ],
      ),
    );
  }
}
