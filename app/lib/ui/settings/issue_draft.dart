import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../diagnostics/redact.dart';
import '../../l10n/l10n.dart';
import '../../state/app_info.dart';
import '../../state/star_prompt.dart' show starLinkOpenerProvider;
import '../common/app_dialog.dart';
import '../common/brief_notice.dart';
import '../common/list_page_row.dart';
import '../theme/app_icons.dart';

/// A local, editable template. No diagnostic logs, account or host details
/// are attached, and no GitHub credentials are needed.
class IssueDraftRow extends ConsumerWidget {
  const IssueDraftRow({super.key, required this.platform});

  final String platform;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    return ListPageRow(
      icon: AppIcons.feedback,
      title: l10n.diagnosticsIssueDraft,
      subtitle: l10n.diagnosticsIssueDraftHint,
      onTap: () async {
        var draft = '${l10n.diagnosticsIssueDraftTemplate}\n${AppInfo.name} ${AppInfo.version} · $platform';
        var failed = false;
        final open = await showAppDialog<bool>(
          context: context,
          builder: (dialog) => StatefulBuilder(
            builder: (context, refresh) {
              Future<void> copy({required bool open}) async {
                final submitted = draft;
                final text = redactDiagnostics(submitted, truncateLongLines: false);
                try {
                  await Clipboard.setData(ClipboardData(text: text));
                } on PlatformException {
                  if (context.mounted) refresh(() => failed = true);
                  return;
                }
                if (dialog.mounted && draft == submitted && ModalRoute.of(dialog)?.isCurrent == true) {
                  Navigator.of(dialog).pop(open);
                }
              }

              return AlertDialog(
                scrollable: true,
                title: Text(l10n.diagnosticsIssueDraft),
                content: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(AppInfo.officialRepo),
                    const SizedBox(height: 12),
                    TextFormField(
                      initialValue: draft,
                      minLines: 4,
                      maxLines: 12,
                      decoration: InputDecoration(errorText: failed ? l10n.commonFailedTryAgain : null),
                      onChanged: (value) => draft = value,
                    ),
                  ],
                ),
                actions: [
                  TextButton(onPressed: () => Navigator.of(dialog).pop(), child: Text(l10n.commonCancel)),
                  TextButton(onPressed: () => copy(open: true), child: Text(l10n.diagnosticsIssueCopyAndOpen)),
                  FilledButton(onPressed: () => copy(open: false), child: Text(l10n.commonCopy)),
                ],
              );
            },
          ),
        );
        if (open == null || !context.mounted) return;
        // The draft stays on the clipboard. No title, body or other user
        // information goes into the URL or the browser history.
        final opened =
            !open || await ref.read(starLinkOpenerProvider)(Uri.parse('${AppInfo.officialRepoUrl}/issues/new'));
        if (context.mounted) {
          showBriefNotice(
            context,
            opened ? l10n.commonCopied : '${l10n.commonCopied} · ${l10n.stateBrowserOpenFailed}',
          );
        }
      },
    );
  }
}
