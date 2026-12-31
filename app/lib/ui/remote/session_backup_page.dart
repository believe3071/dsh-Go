import 'dart:async';
import 'dart:io' show FileSystemException;

import 'package:dsh_client/dsh_client.dart' show DshRemoteException;
import 'package:dsh_remote/dsh_remote.dart'
    show
        RemoteHostSession,
        RemoteTunnelCarrier,
        RemoteSessionTransfer,
        SessionTransferCancelledException,
        SessionImportOutcomeUnknownException,
        RemoteRpcException,
        SessionImportResult,
        Workspace,
        SessionSummary;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../remote/relay/dsh_remote_backend.dart';
import '../../remote/session_backup/backup_store.dart';
import '../../state/hosts_state.dart';
import '../../state/connection_state.dart' show hostNameProvider;
import '../../state/read_list_identity.dart';
import '../../state/sessions_state.dart';
import '../../state/session_backup_state.dart';
import '../../state/workspaces_state.dart';
import '../common/app_dialog.dart';
import '../settings/settings_widgets.dart';
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import 'offline_chat_page.dart';

class SessionBackupPage extends ConsumerStatefulWidget {
  const SessionBackupPage({super.key});

  @override
  ConsumerState<SessionBackupPage> createState() => _SessionBackupPageState();
}

class _SessionBackupPageState extends ConsumerState<SessionBackupPage> {
  String? _workspaceId;
  String? _sessionId = '*';
  bool _onlyNew = false;
  bool _busy = false;
  bool _cancelled = false;
  bool _committing = false;
  String? _message;
  String? _hostKey;
  String? _owner;

  Future<BackupPeer> _peer() async {
    final selected = ref.read(activeHostProvider);
    final backend = ref.read(relayBackendProvider);
    final host = ref.read(relayAccountProvider).value?.hostById(selected.id);
    if (backend is! DshRemoteRelayBackend || selected.kind != HostKind.relay || host?.fingerprint == null) {
      throw StateError('BACKUP_HOST_UNAVAILABLE');
    }
    final user = await backend.account.currentUser();
    if (user == null) throw StateError('BACKUP_HOST_UNAVAILABLE');
    return BackupPeer(
      server: user.serverUrl.toString(),
      hostId: host!.id,
      hostName: host.name,
      fingerprint: host.fingerprint!,
      deviceId: user.deviceId,
    );
  }

  bool _stopped(RemoteHostSession session) {
    if (_cancelled || !mounted || session.isClosed) return true;
    final carrier = ref.read(readListLiveConnectionProvider)?.client.carrier;
    return carrier is! RemoteTunnelCarrier || !identical(carrier.session, session);
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _cancelled = false;
      _message = null;
    });
    try {
      await action();
    } on SessionTransferCancelledException {
      if (mounted) _message = context.l10n.backupCancelled;
    } on SessionImportOutcomeUnknownException {
      if (mounted) _message = context.l10n.backupUnknown;
    } catch (error) {
      final code = switch (error) {
        RemoteRpcException() => error.code,
        DshRemoteException() => error.code,
        FileSystemException() => 'BACKUP_STORAGE_ERROR',
        StateError() => error.message.toString(),
        _ => 'BACKUP_UNREADABLE',
      };
      if (mounted) _message = context.l10n.backupFailed(code);
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _committing = false;
        });
      }
    }
  }

  Future<bool> _confirm(String text) async =>
      await showAppDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          content: Text(text),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: Text(context.l10n.commonCancel)),
            TextButton(onPressed: () => Navigator.pop(context, true), child: Text(context.l10n.commonConfirm)),
          ],
        ),
      ) ??
      false;

  Future<void> _syncOffline(
    OfflineSource source,
    SessionBackupStore store, {
    required String hostName,
    required String workspaceId,
    required String sessionId,
    required String title,
  }) => _run(() async {
    final generation = source.client.mux.generation;
    final chat = await store.syncOffline(
      source.client,
      owner: source.owner,
      hostName: hostName,
      workspaceId: workspaceId,
      sessionId: sessionId,
      title: title,
      current: () =>
          mounted &&
          !_cancelled &&
          ref.read(offlineSourceProvider) == source &&
          identical(source.client.mux.generation, generation),
    );
    if (mounted) _message = chat == null ? context.l10n.viewShareEmpty : context.l10n.backupOfflineUpdated;
  });

  Future<void> _backup(
    RemoteHostSession session,
    Workspace workspace,
    List<SessionSummary> summaries,
    String sessionId,
    SessionBackupStore store,
  ) => _run(() async {
    final peer = await _peer();
    if (!mounted || _stopped(session)) throw const SessionTransferCancelledException();
    final transfer = RemoteSessionTransfer(session);
    final export = await transfer.openExport(
      workspaceId: sessionId == '*' ? workspace.workspaceId : null,
      sessionId: sessionId == '*' ? null : sessionId,
    );
    var count = 0;
    final known = <(String, int), SessionBackup>{
      if (_onlyNew)
        for (final b in store.backups.reversed)
          if (b.source.hostIdentity == peer.hostIdentity && b.workspaceId == workspace.workspaceId)
            (b.sessionId, b.throughSeq): b,
    };
    try {
      for (final entry in export.sessions) {
        if (_stopped(session)) throw const SessionTransferCancelledException();
        final saved = known[(entry.sessionId, entry.throughSeq)];
        if (saved != null && await store.hasVerifiedData(saved)) {
          if (_stopped(session)) throw const SessionTransferCancelledException();
          continue;
        }
        final data = await transfer.readSession(export, entry, isCancelled: () => _stopped(session));
        final title = summaries.where((e) => e.sessionId == entry.sessionId).firstOrNull?.title;
        await store.add(
          SessionBackup(
            id: newBackupId(),
            source: peer,
            workspaceId: workspace.workspaceId,
            sessionId: entry.sessionId,
            title: title ?? entry.sessionId,
            throughSeq: entry.throughSeq,
            createdAt: DateTime.now(),
            totalBytes: data.totalBytes,
            sha256: data.sha256,
          ),
          data,
        );
        count++;
        if (mounted) setState(() => _message = context.l10n.backupSaved(count));
      }
      if (mounted) {
        _message = count == 0 && export.sessions.isNotEmpty
            ? context.l10n.backupNoNewMessages
            : context.l10n.backupSaved(count);
      }
    } finally {
      // Closing a read-only export cannot invalidate already verified backups.
      try {
        await transfer.closeExport(export);
      } on RemoteRpcException {
        if (mounted) _message = context.l10n.backupSavedCloseFailed(count);
      }
    }
  });

  Future<void> _restore(
    RemoteHostSession session,
    Workspace workspace,
    SessionBackup backup,
    SessionBackupStore store,
  ) => _run(() async {
    final target = await _peer();
    if (!mounted || _stopped(session)) throw const SessionTransferCancelledException();
    final unresolved = store.restores
        .where((e) => e.backupId == backup.id && e.pending && e.target.hostIdentity == target.hostIdentity)
        .firstOrNull;
    if (unresolved != null) {
      _message = _resultText(context.l10n, unresolved);
      return;
    }
    if (!await _confirm(context.l10n.backupRestoreConfirm(backup.title, workspace.title))) return;
    if (!mounted || _stopped(session)) throw const SessionTransferCancelledException();
    final data = await store.read(backup);
    final pending = BackupRestore(
      backupId: backup.id,
      target: target,
      workspaceId: workspace.workspaceId,
      batchId: newBackupId(),
      requestId: newBackupId(),
    );
    var recorded = false;
    SessionImportResult result;
    try {
      result = await RemoteSessionTransfer(session).restore(
        data,
        workspaceId: workspace.workspaceId,
        batchId: pending.batchId,
        sourceSessionId: backup.sessionId,
        requestId: pending.requestId,
        beforeCommit: () async {
          await store.saveRestore(pending);
          recorded = true;
          if (mounted) setState(() => _committing = true);
        },
        isCancelled: () => _stopped(session),
      );
    } on SessionImportOutcomeUnknownException {
      rethrow;
    } catch (error) {
      if (!recorded) rethrow;
      if (pending.partialFailure(error) case final partial?) return _recordResult(partial, store);
      await store.forgetRestore(pending);
      rethrow;
    }
    await _recordResult(pending.completed(result), store);
    if (mounted && !_stopped(session)) unawaited(ref.read(sessionsProvider.notifier).refresh());
  });

  Future<void> _check(RemoteHostSession session, BackupRestore pending, SessionBackupStore store) => _run(() async {
    final target = await _peer();
    if (!mounted || _stopped(session)) throw const SessionTransferCancelledException();
    if (target.identity != pending.target.identity) {
      _message = context.l10n.backupOriginalDevice;
      return;
    }
    final SessionImportResult? result;
    try {
      result = await RemoteSessionTransfer(session).status(batchId: pending.batchId, requestId: pending.requestId);
    } on RemoteRpcException catch (error) {
      final partial = pending.partialFailure(error);
      if (partial == null) rethrow;
      return _recordResult(partial, store);
    }
    if (result == null) {
      if (mounted) _message = context.l10n.backupUnknown;
      return;
    }
    await _recordResult(pending.completed(result), store);
  });

  String _resultText(L10n l10n, BackupRestore restore) {
    if (restore.sessionId case final id?) {
      return restore.workspaceAttached == true ? l10n.backupRestored(id) : l10n.backupRestoredDetached(id);
    }
    if (restore.partialSessionId case final id?) return l10n.backupPartial(id);
    return l10n.backupUnknown;
  }

  Future<void> _recordResult(BackupRestore restore, SessionBackupStore store) async {
    try {
      await store.saveRestore(restore);
      if (mounted && !restore.pending) _message = _resultText(context.l10n, restore);
    } catch (_) {
      // Even a partial session ID must remain visible if saving it fails.
      if (mounted) _message = '${_resultText(context.l10n, restore)}\n${context.l10n.backupRecordFailed}';
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final selected = ref.watch(activeHostProvider);
    final session = ref.watch(sessionBackupSessionProvider).value;
    final source = ref.watch(offlineSourceProvider);
    final hostName = ref.watch(hostNameProvider(selected)) ?? l10n.commonRemoteHost;
    final storeAsync = ref.watch(sessionBackupStoreProvider);
    final store = storeAsync.value;
    final registry = ref.watch(workspacesProvider);
    final list = ref.watch(sessionsProvider);
    // Riverpod can retain a previous host's rows while the new list loads.
    final summaries = list.isLoading ? const <SessionSummary>[] : list.asData?.value ?? const <SessionSummary>[];
    // The same host label and session id may belong to a newly signed-in
    // account. A temporary disconnect alone must not change the selection.
    if (_hostKey != selected.encode() || (source != null && _owner != null && source.owner != _owner)) {
      if (_hostKey != null) _sessionId = null;
      _hostKey = selected.encode();
      _workspaceId = null;
      _owner = null;
    }
    _owner ??= source?.owner;
    final workspaces = registry.ready ? registry.workspaces : const <Workspace>[];
    // Pin the initial workspace. A refreshed list may change order or lose the selected destination.
    _workspaceId ??= workspaces.firstOrNull?.workspaceId;
    final workspace = registry.ready ? registry.byId(_workspaceId) : null;
    final sessions = summaries
        .where(
          (s) =>
              !s.isSubagent &&
              s.parentSessionId == null &&
              !s.blank &&
              (workspace?.sessionIds.contains(s.sessionId) ?? false),
        )
        .toList();
    // A selection that disappears during a refresh must not expand to the whole workspace.
    final selectedChat = sessions.where((s) => s.sessionId == _sessionId).firstOrNull;
    final transfer = session == null ? null : RemoteSessionTransfer(session);
    final canExport = transfer?.canExport == true;
    final sessionId = canExport && _sessionId == '*' ? '*' : selectedChat?.sessionId;
    final pending = store?.restores.where((e) => e.pending).toList() ?? const <BackupRestore>[];
    return PopScope(
      canPop: !_busy,
      child: AppPage.list(
        title: l10n.backupTitle,
        subtitle: Text(l10n.backupHint),
        children: [
          if (storeAsync.isLoading) const LinearProgressIndicator(),
          if (storeAsync.hasError)
            ListTile(
              title: Text(l10n.backupStorageFailed),
              trailing: TextButton(
                onPressed: () => ref.invalidate(sessionBackupStoreProvider),
                child: Text(l10n.commonRetry),
              ),
            ),
          SettingsSection(
            title: hostName,
            children: [
              if (session == null && source == null) ListTile(title: Text(l10n.backupConnectHost)),
              if (workspaces.isEmpty && (session != null || source != null)) ListTile(title: Text(l10n.backupNoWorkspace)),
              if (workspaces.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: DropdownButton<String>(
                    isExpanded: true,
                    value: workspace?.workspaceId,
                    hint: Text(l10n.shellPanelWorkspace),
                    items: [
                      for (final w in workspaces)
                        DropdownMenuItem(
                          value: w.workspaceId,
                          child: Text(w.title, overflow: TextOverflow.ellipsis),
                        ),
                    ],
                    onChanged: _busy
                        ? null
                        : (value) => setState(() {
                            if (value != _workspaceId) _sessionId = '*';
                            _workspaceId = value;
                          }),
                  ),
                ),
              if ((canExport || source != null) && workspace != null) ...[
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: DropdownButton<String>(
                    isExpanded: true,
                    value: sessionId,
                    hint: Text(l10n.shellSelectChats),
                    items: [
                      if (canExport) DropdownMenuItem(value: '*', child: Text(l10n.backupWorkspace)),
                      for (final s in sessions)
                        DropdownMenuItem(
                          value: s.sessionId,
                          child: Text(s.title ?? s.sessionId, overflow: TextOverflow.ellipsis),
                        ),
                    ],
                    onChanged: _busy ? null : (value) => setState(() => _sessionId = value ?? '*'),
                  ),
                ),
                if (source != null)
                  SettingsTile(
                    icon: AppIcons.offline,
                    title: l10n.backupOfflineSave,
                    subtitle: l10n.backupOfflineHint,
                    onTap: _busy || store == null || selectedChat == null
                        ? null
                        : () => unawaited(_syncOffline(
                            source,
                            store,
                            hostName: hostName,
                            workspaceId: workspace.workspaceId,
                            sessionId: selectedChat.sessionId,
                            title: selectedChat.title ?? selectedChat.sessionId,
                          )),
                  ),
              ],
              if (canExport && workspace != null) ...[
                SettingsSwitchTile(
                  title: l10n.backupOnlyNew,
                  value: _onlyNew,
                  onChanged: _busy ? null : (v) => setState(() => _onlyNew = v),
                ),
                SettingsTile(
                  icon: AppIcons.save,
                  title: l10n.backupToPhone,
                  onTap: _busy || store == null || sessionId == null
                      ? null
                      : () => unawaited(_backup(session!, workspace, summaries, sessionId, store)),
                ),
              ],
              if (session != null && !canExport) ListTile(title: Text(l10n.backupExportUnsupported)),
            ],
          ),
          if (_busy || _message != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (_busy) const LinearProgressIndicator(),
                  if (_message != null) SelectableText(_message!),
                  if (_busy)
                    TextButton(
                      onPressed: _committing ? null : () => setState(() => _cancelled = true),
                      child: Text(l10n.commonCancel),
                    ),
                ],
              ),
            ),
          if (store != null && store.offlineChats.isNotEmpty)
            SettingsSection(
              title: l10n.backupOfflineTitle,
              children: [
                for (final chat in store.offlineChats)
                  OfflineChatRow(
                    chat: chat,
                    store: store,
                    busy: _busy,
                    onUpdate: source == null || source.owner != chat.owner
                        ? null
                        : () => unawaited(_syncOffline(
                            source,
                            store,
                            hostName: hostName,
                            workspaceId: chat.workspaceId,
                            sessionId: chat.sessionId,
                            title: chat.title,
                          )),
                    onDelete: () async {
                      if (await _confirm(l10n.backupOfflineDelete) && mounted) {
                        await _run(() => store.deleteOffline(chat));
                      }
                    },
                  ),
              ],
            ),
          if (pending.isNotEmpty)
            SettingsSection(
              title: l10n.backupPending,
              children: [
                for (final p in pending)
                  ListTile(
                    title: Text(p.target.hostName),
                    subtitle: p.partialSessionId == null
                        ? Text(l10n.backupUnknown)
                        : SelectableText(_resultText(l10n, p)),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        TextButton(
                          onPressed: _busy || session == null ? null : () => unawaited(_check(session, p, store!)),
                          child: Text(l10n.backupCheck),
                        ),
                        IconButton(
                          tooltip: l10n.backupAcknowledge,
                          icon: const Icon(AppIcons.done),
                          onPressed: _busy
                              ? null
                              : () => unawaited(
                                  _run(() async {
                                    if (await _confirm(l10n.backupAcknowledgeConfirm)) await store!.forgetRestore(p);
                                  }),
                                ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          SettingsSection(
            title: l10n.backupOnPhone,
            children: [
              if (store != null && store.backups.isEmpty) ListTile(title: Text(l10n.backupEmpty)),
              if (store != null)
                for (final b in store.backups)
                  ListTile(
                    title: Text(b.title, maxLines: 2, overflow: TextOverflow.ellipsis),
                    subtitle: SelectableText(
                      [
                        '${b.source.hostName} · ${MaterialLocalizations.of(context).formatShortDate(b.createdAt.toLocal())}',
                        for (final r in store.restores.where((r) => r.backupId == b.id).take(1))
                          if (!r.pending) _resultText(l10n, r),
                      ].join('\n'),
                    ),
                    trailing: PopupMenuButton<String>(
                      enabled: !_busy,
                      onSelected: (value) {
                        if (value == 'restore' && session != null && workspace != null) {
                          unawaited(_restore(session, workspace, b, store));
                        }
                        if (value == 'delete') {
                          unawaited(
                            _run(() async {
                              if (!await _confirm(l10n.backupDeleteConfirm)) return;
                              Feel.thud();
                              await store.delete(b);
                            }),
                          );
                        }
                      },
                      itemBuilder: (_) => [
                        PopupMenuItem(
                          value: 'restore',
                          enabled: transfer?.canImport == true && workspace != null,
                          child: Text(l10n.backupRestore),
                        ),
                        const PopupMenuDivider(),
                        PopupMenuItem(value: 'delete', child: Text(l10n.commonDelete)),
                      ],
                    ),
                    onTap: _busy || transfer?.canImport != true || workspace == null
                        ? null
                        : () => unawaited(_restore(session!, workspace, b, store)),
                  ),
            ],
          ),
          if (store != null && store.backups.isNotEmpty && session != null && transfer?.canImport != true)
            Padding(padding: const EdgeInsets.all(16), child: Text(l10n.backupImportUnsupported)),
        ],
      ),
    );
  }
}
