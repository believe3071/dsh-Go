import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';

import '../../../l10n/l10n.dart';
import '../../common/app_dialog.dart';

typedef _Choice = ({String name, McpServerDraft? draft, bool disabled});

bool _disabled(Map raw) => raw['disabled'] == true || raw['enabled'] == false;

/// Pasted values are new input. They must not acquire the stored credential
/// references that an edit of an existing Host entry can reuse.
List<_Choice> _parseMcpJson(String source) {
  final root = jsonDecode(source);
  if (root is! Map<String, Object?>) throw const FormatException();
  final entries = root['mcpServers'] ?? root['servers'] ?? root;
  if (entries is! Map<String, Object?> || entries.isEmpty) throw const FormatException();
  if (entries['command'] is String || entries['url'] is String) {
    final draft = _draft(entries['name'] ?? '', entries);
    return [(name: draft.name, draft: draft, disabled: false)];
  }
  // A list from another client can contain transports we can't import.
  // Keep those rows visible without blocking unrelated servers.
  return entries.entries.map((entry) {
    final raw = entry.value;
    try {
      return (name: entry.key, draft: _draft(entry.key, raw), disabled: false);
    } on FormatException {
      final disabled = raw is Map && _disabled(raw);
      return (name: entry.key, draft: null, disabled: disabled);
    }
  }).toList();
}

McpServerDraft _draft(Object? name, Object? raw) {
  if (name is! String || raw is! Map<String, Object?>) throw const FormatException();
  final type = raw['transport'] ?? raw['type'];
  final command = raw['command'];
  final url = raw['url'];
  if (_disabled(raw) || raw.containsKey('oauth')) {
    throw const FormatException();
  }
  if (command is String && url == null && (type == null || type == 'stdio')) {
    final args = raw['args'] ?? const [];
    final cwd = raw['cwd'] ?? '';
    if (args is! List || args.any((arg) => arg is! String) || cwd is! String) throw const FormatException();
    return McpServerDraft(
      name: name,
      transport: McpTransport.stdio,
      command: command,
      args: args.cast<String>(),
      env: _values(raw['env']),
      cwd: cwd,
    );
  }
  if (url is String && command == null && (type == null || type == 'http' || type == 'streamable-http')) {
    return McpServerDraft(name: name, url: url, headers: _values(raw['headers']));
  }
  throw const FormatException();
}

List<McpDraftRow> _values(Object? raw) {
  if (raw == null) return const [];
  if (raw is! Map<String, Object?> || raw.values.any((v) => v is! String)) throw const FormatException();
  return [for (final e in raw.entries) McpDraftRow(key: e.key, value: e.value as String, secret: e.value != '')];
}

Future<McpServerDraft?> showMcpJsonImport(BuildContext context) {
  final l10n = context.l10n;
  var text = '';
  var invalid = false;
  var choices = const <_Choice>[];
  return showAppDialog<McpServerDraft>(
    context: context,
    builder: (dialog) => StatefulBuilder(
      builder: (context, setState) {
        void parse() {
          try {
            final drafts = _parseMcpJson(text);
            if (drafts.length == 1 && drafts.single.draft != null) {
              Navigator.pop(dialog, drafts.single.draft);
              return;
            }
            FocusScope.of(context).unfocus();
            setState(() => choices = drafts);
          } on FormatException {
            setState(() => invalid = true);
          }
        }

        return AlertDialog(
          scrollable: true,
          title: Text(l10n.mcpJsonImport),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(l10n.mcpJsonHint),
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('mcp-json'),
                autocorrect: false,
                enableSuggestions: false,
                enableIMEPersonalizedLearning: false,
                minLines: 3,
                maxLines: 6,
                decoration: InputDecoration(
                  hintText: '{"mcpServers": {"docs": {"url": "https://example.com/mcp"}}}',
                  errorText: invalid ? l10n.mcpJsonInvalid : null,
                  errorMaxLines: 4,
                ),
                onChanged: (value) {
                  text = value;
                  if (invalid || choices.isNotEmpty) {
                    setState(() {
                      invalid = false;
                      choices = const [];
                    });
                  }
                },
              ),
              for (final choice in choices)
                ListTile(
                  enabled: choice.draft != null,
                  title: Text(choice.name),
                  subtitle: Text(switch (choice.draft?.transport) {
                    McpTransport.stdio => l10n.mcpTransportStdio,
                    McpTransport.streamableHttp => l10n.mcpTransportHttp,
                    null => choice.disabled ? l10n.mcpImportDisabled : l10n.mcpJsonInvalid,
                  }),
                  onTap: choice.draft == null ? null : () => Navigator.pop(dialog, choice.draft),
                ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialog), child: Text(l10n.commonCancel)),
            if (choices.isEmpty) FilledButton(onPressed: parse, child: Text(l10n.commonContinue)),
          ],
        );
      },
    ),
  );
}
