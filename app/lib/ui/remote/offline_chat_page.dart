import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../remote/session_backup/backup_store.dart';
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';

String _when(BuildContext context, DateTime time) {
  final local = time.toLocal();
  final labels = MaterialLocalizations.of(context);
  return '${labels.formatShortDate(local)} ${labels.formatTimeOfDay(TimeOfDay.fromDateTime(local))}';
}

class OfflineChatRow extends StatelessWidget {
  const OfflineChatRow({
    super.key,
    required this.chat,
    required this.store,
    required this.busy,
    required this.onUpdate,
    required this.onDelete,
  });

  final OfflineChat chat;
  final SessionBackupStore store;
  final bool busy;
  final VoidCallback? onUpdate;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) => ListTile(
    title: Text(chat.title, maxLines: 2, overflow: TextOverflow.ellipsis),
    subtitle: Text('${chat.hostName} · ${_when(context, chat.savedAt)} · ${context.l10n.viewShareMessageCount(chat.count)}'),
    trailing: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (onUpdate != null)
          IconButton(
            tooltip: context.l10n.commonUpdate,
            icon: const Icon(AppIcons.refresh),
            onPressed: busy ? null : onUpdate,
          ),
        IconButton(
          tooltip: context.l10n.commonDelete,
          icon: const Icon(AppIcons.delete),
          onPressed: busy ? null : onDelete,
        ),
      ],
    ),
    onTap: busy
        ? null
        : () => Navigator.of(context).push(
            MaterialPageRoute<void>(builder: (_) => _OfflineChatPage(chat: chat, store: store)),
          ),
  );
}

class _OfflineChatPage extends StatefulWidget {
  const _OfflineChatPage({required this.chat, required this.store});
  final OfflineChat chat;
  final SessionBackupStore store;

  @override
  State<_OfflineChatPage> createState() => _OfflineChatPageState();
}

class _OfflineChatPageState extends State<_OfflineChatPage> {
  late final _messages = widget.store.readOffline(widget.chat);
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final chat = widget.chat;
    return FutureBuilder(
      future: _messages,
      builder: (context, snapshot) {
        final messages = snapshot.data;
        final matches = _query.isEmpty
            ? messages
            : messages?.where((m) => m.text.toLowerCase().contains(_query)).toList();
        return AppPage(
          title: chat.title,
          subtitle: Text('${l10n.backupOfflineTitle} · ${chat.hostName} · ${_when(context, chat.savedAt)}'),
          slivers: [
            if (snapshot.connectionState != ConnectionState.done)
              const SliverToBoxAdapter(child: LinearProgressIndicator())
            else if (matches == null)
              SliverToBoxAdapter(child: ListTile(title: Text(l10n.backupOfflineFailed)))
            else ...[
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: TextField(
                    decoration: InputDecoration(hintText: l10n.backupOfflineSearch, prefixIcon: const Icon(AppIcons.search)),
                    onChanged: (text) => setState(() => _query = text.trim().toLowerCase()),
                  ),
                ),
              ),
              if (matches.isEmpty) SliverToBoxAdapter(child: ListTile(title: Text(l10n.backupOfflineNoMatch))),
              SliverList.builder(
                itemCount: matches.length,
                itemBuilder: (context, i) {
                  final message = matches[i];
                  final who = message.user ? l10n.viewShareYou : l10n.backupOfflineAssistant;
                  return Padding(
                    padding: const EdgeInsets.fromLTRB(24, 20, 24, 6),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '$who · ${_when(context, message.time)}',
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: message.user ? theme.colorScheme.primary : theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 6),
                        // No Markdown loaders or active-host actions in an offline copy.
                        SelectableText(message.text, style: theme.textTheme.bodyLarge),
                      ],
                    ),
                  );
                },
              ),
            ],
          ],
        );
      },
    );
  }
}
