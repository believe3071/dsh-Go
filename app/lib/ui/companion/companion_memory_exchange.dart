import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/l10n.dart';
import '../common/app_dialog.dart';

/// Transfer only text, never row identities, evidence, or instructions to
/// overwrite a memory. Every imported line still goes through the editor.
List<String> _lines(String input, List<MemoryRow> Function() readCards) {
  final Object? data;
  try {
    data = jsonDecode(input);
  } on FormatException {
    return const [];
  }
  final entries = switch (data) {
    final List entries => entries,
    final Map map when map.keys.any(const {'memories', 'items', 'gists'}.contains) => [
      for (final key in const ['memories', 'items', 'gists'])
        if (map[key] case final List values) ...values,
    ],
    _ => [data],
  };
  final seen = {for (final card in readCards()) normalizeMemoryText(card['text']! as String)};
  final result = <String>[];
  for (final entry in entries) {
    if (entry is Map &&
        (entry['collection'] == 'recent' ||
            entry['topic_mode'] == 'never' ||
            entry['status'] == 'withdrawn' ||
            entry['eligible'] == false ||
            (entry['source'] is Map && entry['source']['kind'] == 'notice'))) {
      continue;
    }
    final value = switch (entry) {
      final String text || {'text': final String text} || {'summary': final String text} => text.trim(),
      _ => '',
    };
    if (value.isNotEmpty && seen.add(normalizeMemoryText(value))) result.add(value);
  }
  return result;
}

List<String> _export(List<MemoryRow> cards) {
  final now = DateTime.now().millisecondsSinceEpoch;
  return [
    for (final card in cards)
      if (card['collection'] != 'recent' && card['status'] == 'current' && isMemoryContextEligible(card, nowMs: now))
        card['text']! as String,
  ];
}

Future<String?> exchangeCompanionMemory(BuildContext context, List<MemoryRow> Function() readCards) {
  var input = '', copied = false;
  String? error;
  List<String>? selection;
  return showAppDialog<String>(
    context: context,
    builder: (dialog) => StatefulBuilder(
      builder: (dialog, refresh) {
        final l10n = dialog.l10n;
        final items = selection;
        return AlertDialog(
          title: Text(l10n.companionMemoryExchange),
          scrollable: true,
          content: items == null
              ? Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(l10n.companionMemoryExchangeHint),
                    TextField(
                      minLines: 2,
                      maxLines: 4,
                      onChanged: (text) => input = text,
                      decoration: InputDecoration(
                        hintText: '{"memories":[{"text":"…"}]}',
                        errorText: error,
                        errorMaxLines: 3,
                      ),
                    ),
                    TextButton(
                      onPressed: () async {
                        final texts = _export(readCards());
                        final json = jsonEncode({
                          'memories': [
                            for (final text in texts) {'text': text},
                          ],
                        });
                        try {
                          await Clipboard.setData(ClipboardData(text: json));
                          if (dialog.mounted) refresh(() => copied = true);
                        } on PlatformException {
                          if (dialog.mounted) refresh(() => error = l10n.commonFailedTryAgain);
                        }
                      },
                      child: Text(copied ? l10n.commonCopied : l10n.companionMemoryCopyJson),
                    ),
                  ],
                )
              : SizedBox(
                  width: 380,
                  height: 300,
                  child: ListView.builder(
                    itemCount: items.length,
                    itemBuilder: (_, i) => ListTile(
                      title: Text(items[i], maxLines: 3, overflow: TextOverflow.ellipsis),
                      onTap: () => Navigator.pop(dialog, items[i]),
                    ),
                  ),
                ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialog), child: Text(l10n.commonCancel)),
            if (items == null)
              FilledButton(
                onPressed: () {
                  final values = _lines(input, readCards);
                  if (values.length == 1) return Navigator.pop(dialog, values.single);
                  refresh(() {
                    if (values.isEmpty) {
                      error = l10n.companionMemoryInvalidJson;
                    } else {
                      selection = values;
                    }
                  });
                },
                child: Text(l10n.commonContinue),
              ),
          ],
        );
      },
    ),
  );
}
