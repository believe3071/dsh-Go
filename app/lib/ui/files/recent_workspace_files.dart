import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/workspace_state.dart';
import '../common/action_capsule.dart';
import '../session/workspace_files.dart' show FilePreviewPage;
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'files_page.dart' show fitTail;

void openWorkspaceVisit(BuildContext context, WidgetRef ref, WorkspaceVisit visit, {int? bytes}) {
  ref.read(workspaceVisitsProvider.notifier).opened(visit);
  final path = workspaceHostPath(visit.root, visit.relative);
  unawaited(Navigator.of(context).push(FilePreviewPage.route(sessionId: visit.sessionId, path: path, bytes: bytes)));
}

/// The same short list in Files and the conversation's + panel.
class RecentWorkspaceFiles extends ConsumerWidget {
  const RecentWorkspaceFiles({super.key, required this.sessionId, required this.onOpen, this.showHidden = true});

  final String sessionId;
  final ValueChanged<WorkspaceVisit> onOpen;
  final bool showHidden;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final visits = ref
        .watch(recentWorkspaceFilesProvider(sessionId))
        .where((v) => showHidden || !v.relative.split('/').any((part) => part.startsWith('.')));
    if (visits.isEmpty) return const SizedBox.shrink();
    final l10n = context.l10n;
    const width = 188.0;
    final style = ActionCapsule.labelStyle(context);
    final scaler = MediaQuery.textScalerOf(context);
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(
        spacing: 8,
        children: [
          Text(
            l10n.fileRecentlyViewed,
            style: Theme.of(context).textTheme.labelMedium?.copyWith(color: DshColors.of(context).textTertiary),
          ),
          for (final file in visits)
            Tooltip(
              message: file.relative,
              excludeFromSemantics: true,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: width + 2 * ActionCapsule.inset),
                child: ActionCapsule(
                  key: ValueKey('workspace-recent-${file.relative}'),
                  label: fitTail(file.relative, width, style, scaler),
                  semanticLabel: file.relative,
                  onTap: () => onOpen(file),
                ),
              ),
            ),
          IconButton(
            tooltip: l10n.fileClearRecentlyViewed,
            icon: const Icon(AppIcons.clearAll, size: 18),
            onPressed: () => ref.read(workspaceVisitsProvider.notifier).clear(sessionId),
          ),
        ],
      ),
    );
  }
}
