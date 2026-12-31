import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/update_state.dart';
import '../../update/update_config.dart';
import '../common/app_sheet.dart';
import '../common/sheet_title_bar.dart';
import '../theme/app_icons.dart';

String updateSourceLabel(BuildContext context, UpdateSources sources, UpdateSourcePreference preference) {
  final l10n = context.l10n;
  if (preference.id == 'official') return l10n.updateSourceOfficial;
  return preference.proxy(sources)?.label ?? l10n.updateSourceAutomatic;
}

Future<void> showUpdateSources(BuildContext context) =>
    showAppSheet<void>(context, isScrollControlled: true, builder: (_) => const _UpdateSourceSheet());

class _UpdateSourceSheet extends ConsumerStatefulWidget {
  const _UpdateSourceSheet();

  @override
  ConsumerState<_UpdateSourceSheet> createState() => _UpdateSourceSheetState();
}

class _UpdateSourceSheetState extends ConsumerState<_UpdateSourceSheet> {
  late final _initial = ref.read(appUpdateProvider).sourcePreference;
  late String _id = _initial.id;
  late final _address = TextEditingController(text: _initial.customPrefix);
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _address.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final prefix = _id == 'custom' ? normalizeUpdateProxy(_address.text) : _initial.customPrefix;
    if (_id == 'custom' && prefix == null) {
      setState(() => _error = context.l10n.updateSourceInvalid);
      return;
    }
    setState(() => _saving = true);
    final saved = await ref
        .read(appUpdateProvider.notifier)
        .setDownloadSource(UpdateSourcePreference(id: _id, customPrefix: prefix));
    if (!mounted) return;
    if (saved && ModalRoute.of(context)?.isCurrent == true) {
      Navigator.pop(context);
    } else {
      setState(() {
        _saving = false;
        _error = saved ? null : context.l10n.commonSaveFailedRetry;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final options = {
      'auto': l10n.updateSourceAutomatic,
      'official': l10n.updateSourceOfficial,
      for (final mirror in ref.watch(updateSourcesProvider).accelerators) mirror.id: mirror.label,
      'custom': l10n.updateSourceCustom,
    };
    return SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SheetTitleBar(l10n.updateSourceTitle, maxLines: null),
              for (final item in options.entries)
                Semantics(
                  checked: item.key == _id,
                  inMutuallyExclusiveGroup: true,
                  child: ListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 20),
                    leading: Icon(item.key == _id ? AppIcons.radioOn : AppIcons.radioOff),
                    title: Text(item.value),
                    selected: item.key == _id,
                    onTap: _saving
                        ? null
                        : () => setState(() {
                            _id = item.key;
                            _error = null;
                          }),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_id == 'custom') ...[
                      TextField(
                        controller: _address,
                        keyboardType: TextInputType.url,
                        autocorrect: false,
                        enableSuggestions: false,
                        enabled: !_saving,
                        decoration: InputDecoration(
                          labelText: l10n.updateSourceAddress,
                          hintText: 'https://proxy.example/',
                        ),
                        onChanged: (_) {
                          if (_error != null) setState(() => _error = null);
                        },
                      ),
                      const SizedBox(height: 12),
                    ],
                    if (_error case final message?)
                      Text(message, style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error)),
                    if (_id != 'auto' && _id != 'official')
                      Text(l10n.updateSourceHint, style: theme.textTheme.bodySmall),
                    const SizedBox(height: 12),
                    FilledButton(onPressed: _saving ? null : _save, child: Text(l10n.commonDone)),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
