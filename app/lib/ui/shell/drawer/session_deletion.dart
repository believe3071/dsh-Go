// Permanent deletion is separate from archive and never has an undo window.
import 'dart:async';

import 'package:dsh_client/dsh_client.dart' show SessionSummary;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../feel/feel.dart';
import '../../../l10n/l10n.dart';
import '../../../state/drawer_view_state.dart';
import '../../../state/session_deletion_state.dart';
import '../../../state/sessions_state.dart';
import '../../common/app_dialog.dart';
import '../../theme/app_icons.dart';
import '../../theme/motion.dart';
import '../sessions_drawer.dart' show sessionTitle;

/// A disabled destructive control always explains why it cannot be used.
///
/// Three distinct situations, three different answers: still finding out
/// ("checking" / "temporarily unavailable"), the Host's own refusal, and a
/// deletion that is fine to offer. "Not answered yet" is never reported as
/// "this host does not support it".
String? sessionDeletionDisabledReason(
  BuildContext context, {
  required AsyncValue<SessionDeletionSupport> available,
  required bool busy,
  required Iterable<SessionSummary> sessions,
  required Iterable<String> ids,
}) {
  final l10n = context.l10n;
  if (busy) return l10n.shellDeletingChats;
  if (available.hasError) return l10n.shellDeleteUnavailable;
  if (available.isLoading) return l10n.shellDeleteChecking;
  // Exhaustive on purpose: a new capability state must decide its copy here,
  // and "not asked yet" can never quietly borrow the Host's refusal.
  final String? capability = switch (available.value) {
    null || SessionDeletionSupport.unknown =>
      // No live connection or no ready mux generation: nothing was asked, so
      // say "try again once connected", not "unsupported".
      l10n.shellDeleteUnavailable,
    SessionDeletionSupport.supported => null,
    SessionDeletionSupport.unsupported => l10n.shellDeleteUnsupported,
  };
  if (capability != null) return capability;
  final rows = {for (final row in sessions) row.sessionId: row};
  if (ids.any((id) => rows[id] == null)) return l10n.shellDeleteInventoryChanged;
  if (ids.any((id) => rows[id]!.running)) return l10n.shellDeleteRunning;
  return null;
}

class SessionDeleteTile extends ConsumerWidget {
  const SessionDeleteTile({
    super.key,
    required this.ids,
    required this.onTap,
    required this.owner,
    this.archived = false,
  });

  final List<String> ids;
  final VoidCallback onTap;
  final SessionDeletionOwner? owner;

  /// Validate against the live archive instead of the drawer's visible rows.
  final bool archived;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scope = ref.watch(drawerScopeProvider);
    final reason = sessionDeletionDisabledReason(
      context,
      available: ref.watch(sessionDeletionAvailableProvider),
      busy: ref.watch(sessionDeletionBusyProvider),
      sessions: archived
          ? ref.read(sessionsProvider.notifier).archivedSessions
          : scope?.sessions ?? const <SessionSummary>[],
      ids: ids,
    );
    final current = owner?.isCurrent(ref) == true;
    final enabled = current && reason == null && scope?.readOnly == false;
    final color = Theme.of(context).colorScheme.error;
    return ListTile(
      key: const ValueKey('session-delete-action'),
      enabled: enabled,
      leading: Icon(AppIcons.delete, color: enabled ? color : null),
      title: Text(context.l10n.shellDeletePermanently, style: TextStyle(color: enabled ? color : null)),
      subtitle: Text(!current ? context.l10n.shellDeleteOwnerChanged : reason ?? context.l10n.shellDeleteNoUndo),
      onTap: enabled ? onTap : null,
    );
  }
}

Future<void> deleteSelectionFlow(BuildContext context, WidgetRef ref) async {
  final chosen = ref.read(drawerSelectionProvider);
  if (chosen == null || chosen.isEmpty) return;
  final owner = captureSessionDeletionOwner(ref);
  if (owner == null) return;
  try {
    await deleteSessionsFlow(context, ref, chosen.toList(), owner: owner, selection: chosen);
  } finally {
    owner.close();
  }
}

/// [owner] must predate every sheet in the intent (including a row's action
/// sheet). Its irrevocable lease prevents A -> B -> A from reviving consent.
Future<void> deleteSessionsFlow(
  BuildContext context,
  WidgetRef ref,
  List<String> ids, {
  required SessionDeletionOwner owner,
  Set<String>? selection,
  bool archived = false,
}) async {
  if (ids.isEmpty || !owner.isCurrent(ref)) return;
  final scope = ref.read(drawerScopeProvider);
  if (scope == null || scope.readOnly) return;
  final rows = archived ? ref.read(sessionsProvider.notifier).archivedSessions : scope.sessions;
  final reason = sessionDeletionDisabledReason(
    context,
    available: ref.read(sessionDeletionAvailableProvider),
    busy: ref.read(sessionDeletionBusyProvider),
    sessions: rows,
    ids: ids,
  );
  if (reason != null) return;
  final titles = {for (final row in rows) row.sessionId: sessionTitle(row)};
  final versions = ref.read(drawerReplyVersionsProvider);
  final selected = ids.toSet();
  final selectedGroups = {for (final id in selected) versions?.drawerGroupId(id) ?? id};
  // Freeze the actual sibling IDs being offered. A new fork arriving while
  // this dialog is open must never join a previously displayed selection.
  final others = [
    if (!archived && versions != null)
      for (final id in titles.keys)
        if (!selected.contains(id) && selectedGroups.contains(versions.drawerGroupId(id))) id,
  ];
  var includeOthers = false;
  final confirmed = await showAppDialog<List<String>>(
    context: context,
    builder: (dialog) => StatefulBuilder(
      builder: (dialog, setState) => Consumer(
        builder: (context, ref, _) {
          final targets = includeOthers ? [...ids, ...others] : ids;
          // Rebuild on capability/connection changes. Check the lease again
          // synchronously before returning the exact IDs the user confirmed.
          final available = ref.watch(sessionDeletionAvailableProvider);
          final busy = ref.watch(sessionDeletionBusyProvider);
          final scope = ref.watch(drawerScopeProvider);
          final sameSelection = selection == null || identical(ref.watch(drawerSelectionProvider), selection);
          final reason = !sameSelection
              ? context.l10n.viewUiExpired
              : sessionDeletionDisabledReason(
                  context,
                  available: available,
                  busy: busy,
                  sessions: archived
                      ? ref.read(sessionsProvider.notifier).archivedSessions
                      : scope?.sessions ?? const <SessionSummary>[],
                  ids: targets,
                );
          final current = owner.isCurrent(ref);
          return AlertDialog(
            key: const ValueKey('session-delete-confirmation'),
            title: Text(
              targets.length == 1
                  ? context.l10n.shellDeleteChatConfirmation(titles[targets.single] ?? targets.single)
                  : context.l10n.shellDeleteChatsConfirmation(targets.length),
            ),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (current && others.isNotEmpty)
                    CheckboxListTile(
                      key: const ValueKey('session-delete-include-versions'),
                      contentPadding: EdgeInsets.zero,
                      controlAffinity: ListTileControlAffinity.leading,
                      value: includeOthers,
                      title: Text(context.l10n.shellDeleteOtherVersions),
                      subtitle: Text([for (final id in others) titles[id]!].join('\n')),
                      onChanged: (value) => setState(() => includeOthers = value == true),
                    ),
                  Text(
                    current
                        ? [
                            if (others.isNotEmpty && !includeOthers) context.l10n.shellDeleteSelectedVersions,
                            context.l10n.shellDeleteWarning,
                            ?reason,
                          ].join('\n\n')
                        : context.l10n.shellDeleteOwnerChanged,
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(dialog), child: Text(context.l10n.commonCancel)),
              FilledButton(
                key: const ValueKey('session-delete-confirm'),
                style: FilledButton.styleFrom(backgroundColor: Theme.of(context).colorScheme.error),
                onPressed: current && reason == null && scope?.readOnly == false
                    ? () => Navigator.pop(dialog, owner.isCurrent(ref) ? targets : null)
                    : null,
                child: Text(context.l10n.shellDeletePermanently),
              ),
            ],
          );
        },
      ),
    ),
  );
  if (!context.mounted || confirmed == null || !owner.isCurrent(ref)) return;
  // Do not reinterpret an old selection as a newly created selection with the
  // same IDs while the confirmation was open.
  if (selection != null && !identical(ref.read(drawerSelectionProvider), selection)) return;
  // One thud for the lot, however many were picked.
  Feel.thud();
  final navigator = Navigator.of(context, rootNavigator: true);
  final progress = DialogRoute<void>(
    context: context,
    barrierDismissible: false,
    builder: (context) => PopScope(
      canPop: false,
      child: AlertDialog(
        key: const ValueKey('session-delete-progress'),
        content: Row(
          children: [
            const SizedBox.square(dimension: 24, child: CircularProgressIndicator(strokeWidth: 2)),
            const SizedBox(width: 16),
            Expanded(child: Text(context.l10n.shellDeletingChats)),
          ],
        ),
      ),
    ),
  );
  unawaited(navigator.push(progress));
  List<String> deleted;
  Map<String, String> failures;
  Map<String, String> blockers = const {};
  try {
    final result = await ref
        .read(sessionDeletionProvider.notifier)
        .delete(confirmed, owner: owner, archivedOnly: archived);
    if (!context.mounted || result.retired || !owner.isCurrent(ref)) return;
    deleted = result.deleted;
    failures = result.failures;
    blockers = result.blockers;
  } catch (_) {
    if (!context.mounted || !owner.isCurrent(ref)) return;
    deleted = const [];
    failures = {for (final id in confirmed) id: 'failed'};
  } finally {
    // Remove only our own route, never a host switcher's or another dialog.
    if (navigator.mounted && progress.isActive) navigator.removeRoute(progress);
  }
  if (!context.mounted || !owner.isCurrent(ref)) return;
  if (selection != null) {
    if (!identical(ref.read(drawerSelectionProvider), selection)) return;
    final notifier = ref.read(drawerSelectionProvider.notifier);
    final retry = failures.keys.toSet();
    if (includeOthers && retry.isNotEmpty) {
      // A surviving version can become the new visible row. Never carry a
      // hidden sibling into the user's next bulk action.
      retry.retainAll(drawerSelectableIds(ref.read(drawerBlocksProvider(null)) ?? const []));
    }
    if (retry.isEmpty) {
      notifier.end();
    } else {
      notifier.setAll(retry);
    }
    if (!context.mounted || !owner.isCurrent(ref)) return;
    final current = ref.read(drawerSelectionProvider);
    final selectionChanged = retry.isEmpty
        ? current != null
        : current == null || current.length != retry.length || !current.containsAll(retry);
    if (selectionChanged) return;
  }
  if (failures.isEmpty) {
    _showDeletionReceipt(context, deleted.length);
    return;
  }
  await showAppDialog<void>(
    context: context,
    builder: (dialog) => AlertDialog(
      key: const ValueKey('session-delete-failures'),
      title: Text(context.l10n.shellDeletePartial(deleted.length, failures.length)),
      content: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final entry in failures.entries)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Text(
                  '${titles[entry.key] ?? entry.key}\n${entry.key}\n${sessionDeletionFailureText(context, entry.value, blockers[entry.key])} (${entry.value})',
                ),
              ),
          ],
        ),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(dialog), child: Text(context.l10n.commonDone))],
    ),
  );
}

// This receipt belongs at the top: a bottom snackbar covers the composer
// as soon as the person closes the drawer to continue chatting.
void _showDeletionReceipt(BuildContext context, int count) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) return;
  messenger
    ..clearMaterialBanners()
    ..removeCurrentMaterialBanner();
  final reduced = AppMotion.reduced(context);
  var current = true;
  late final ScaffoldFeatureController<MaterialBanner, MaterialBannerClosedReason> receipt;
  void close() {
    if (!current || !messenger.mounted) return;
    if (reduced) {
      messenger.removeCurrentMaterialBanner();
    } else {
      receipt.close();
    }
  }

  // ScaffoldMessenger already animates the banner height. Fade the text and
  // action with that exact animation so interruption and timeout stay in sync.
  Widget fade(Widget child) => reduced || MediaQuery.accessibleNavigationOf(context)
      ? child
      : Builder(
          builder: (context) => FadeTransition(
            opacity: context.findAncestorWidgetOfExactType<MaterialBanner>()!.animation!,
            child: child,
          ),
        );

  receipt = messenger.showMaterialBanner(
    MaterialBanner(
      content: fade(_DeletionReceiptText(text: context.l10n.shellChatsDeleted(count), onTimeout: close)),
      actions: [fade(TextButton(onPressed: close, child: Text(context.l10n.commonClose)))],
    ),
  );
  unawaited(receipt.closed.then((_) => current = false));
}

class _DeletionReceiptText extends StatefulWidget {
  const _DeletionReceiptText({required this.text, required this.onTimeout});

  final String text;
  final VoidCallback onTimeout;

  @override
  State<_DeletionReceiptText> createState() => _DeletionReceiptTextState();
}

class _DeletionReceiptTextState extends State<_DeletionReceiptText> {
  late final Timer _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer(const Duration(seconds: 4), widget.onTimeout);
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Text(widget.text);
}

String sessionDeletionFailureText(BuildContext context, String code, [String? blocker]) => switch (code) {
  'session-related' when blocker == 'schedule' => context.l10n.shellDeleteSchedule,
  'session-related' when blocker == 'subagent' => context.l10n.shellDeleteSubagent,
  'session-active' when blocker == 'goal' => context.l10n.shellDeleteGoal,
  'session-active' => context.l10n.shellDeleteRunning,
  'session-related' => context.l10n.shellDeleteRelated,
  'writer-held' => context.l10n.shellDeleteWriterHeld,
  'storage-full' => context.l10n.shellDeleteStorageFull,
  'storage-denied' => context.l10n.shellDeleteStorageDenied,
  'not-found' => context.l10n.shellDeleteNotFound,
  'unavailable' => context.l10n.shellDeleteUnavailable,
  'connection-lost' => context.l10n.shellDeleteConnectionLost,
  'busy' => context.l10n.shellDeletingChats,
  'archive-pending' => context.l10n.shellDeleteArchivePending,
  'inventory-changed' => context.l10n.shellDeleteInventoryChanged,
  'protocol-error' => context.l10n.shellDeleteProtocolError,
  'not-attempted' => context.l10n.shellDeleteNotAttempted,
  _ => context.l10n.shellDeleteFailed,
};
