import 'package:flutter/material.dart';

import '../../../l10n/l10n.dart';
import '../../common/app_dialog.dart';
import '../../settings/settings_widgets.dart';
import '../../theme/app_icons.dart';

/// Playwright runs on the selected host. Paths are argv entries, never shell text.
class PlaywrightTemplate extends StatelessWidget {
  const PlaywrightTemplate({super.key, required this.onFill});

  final ValueChanged<List<String>>? onFill;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final fill = onFill;
    return SettingsTile(
      key: const ValueKey('mcp-playwright'),
      icon: AppIcons.browser,
      title: l10n.mcpPlaywrightTemplate,
      subtitle: l10n.mcpPlaywrightHint,
      onTap: fill == null ? null : () => fill(const ['--headless', '--isolated']),
      trailing: IconButton(
        key: const ValueKey('mcp-playwright-options'),
        tooltip: 'Playwright MCP · ${l10n.commonSettings}',
        icon: const Icon(AppIcons.configure),
        onPressed: fill == null ? null : () => _configure(context, fill),
      ),
    );
  }

  Future<void> _configure(BuildContext context, ValueChanged<List<String>> fill) async {
    final l10n = context.l10n;
    var browser = '';
    var profile = '';
    var output = '';
    final args = await showAppDialog<List<String>>(
      context: context,
      builder: (dialog) => AlertDialog(
        scrollable: true,
        title: const Text('Playwright MCP'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            DropdownButtonFormField<String>(
              initialValue: browser,
              decoration: InputDecoration(labelText: l10n.agentCmdBrowser),
              items: [
                DropdownMenuItem(value: '', child: Text(l10n.commonDefault)),
                const DropdownMenuItem(value: 'chrome', child: Text('Chrome')),
                const DropdownMenuItem(value: 'firefox', child: Text('Firefox')),
                const DropdownMenuItem(value: 'webkit', child: Text('WebKit')),
                const DropdownMenuItem(value: 'msedge', child: Text('Edge')),
              ],
              onChanged: (v) => browser = v!,
            ),
            const SizedBox(height: 16),
            TextField(
              key: const ValueKey('mcp-playwright-profile'),
              autocorrect: false,
              enableSuggestions: false,
              decoration: InputDecoration(labelText: l10n.mcpPlaywrightProfile),
              onChanged: (value) => profile = value.trim(),
            ),
            const SizedBox(height: 6),
            Text(l10n.mcpPlaywrightProfileHint, style: Theme.of(context).textTheme.bodySmall),
            const SizedBox(height: 16),
            TextField(
              key: const ValueKey('mcp-playwright-output'),
              autocorrect: false,
              enableSuggestions: false,
              decoration: InputDecoration(labelText: l10n.mcpPlaywrightOutput, hintText: './browser-output'),
              onChanged: (value) => output = value.trim(),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog), child: Text(l10n.commonCancel)),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, [
              '--headless',
              if (browser.isNotEmpty) ...['--browser', browser],
              if (profile.isEmpty) '--isolated' else ...['--user-data-dir', profile],
              if (output.isNotEmpty) ...['--output-dir', output],
            ]),
            child: Text(l10n.commonConfirm),
          ),
        ],
      ),
    );
    if (args != null && context.mounted) fill(args);
  }
}
