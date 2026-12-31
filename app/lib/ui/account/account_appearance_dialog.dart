import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/account_appearance_state.dart';
import '../../state/account_state.dart';
import '../../state/agent_avatar_state.dart' show avatarThumbnail;
import '../common/app_dialog.dart';
import '../theme/app_icons.dart';
import 'account_widgets.dart';

Future<void> editAccountAppearance(BuildContext context, AccountProfile profile, AccountAppearance appearance) =>
    showAppDialog<void>(context: context, builder: (_) => _AccountAppearanceDialog(profile, appearance));

class _AccountAppearanceDialog extends ConsumerStatefulWidget {
  const _AccountAppearanceDialog(this.profile, this.initial);
  final AccountAppearance initial;
  final AccountProfile profile;

  @override
  ConsumerState<_AccountAppearanceDialog> createState() => _AccountAppearanceDialogState();
}

class _AccountAppearanceDialogState extends ConsumerState<_AccountAppearanceDialog> {
  late final _appearance = accountAppearanceProvider(widget.profile.id!);
  late String _nickname = widget.initial.nickname ?? '';
  late Uint8List? _avatar = widget.initial.avatar;
  bool _busy = false;
  String? _error;

  Future<void> _pick() async {
    setState(() => _busy = true);
    try {
      final file = await FilePicker.pickFile(type: FileType.image);
      if (file == null || !mounted) return;
      _avatar = await avatarThumbnail(await file.readAsBytes());
      _error = null;
    } catch (_) {
      if (mounted) _error = context.l10n.agentCustomAvatarFailed;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _save() async {
    setState(() => _busy = true);
    final name = _nickname.trim();
    try {
      await ref
          .read(_appearance.notifier)
          .save(AccountAppearance(nickname: name.isEmpty ? null : name, avatar: _avatar));
      if (mounted) Navigator.pop(context);
    } catch (_) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = context.l10n.commonSaveFailedRetry;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return AlertDialog(
      scrollable: true,
      title: Text(l10n.engineAccountAppearance),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          AccountAvatar(
            profile: widget.profile,
            appearance: AccountAppearance(avatar: _avatar),
          ),
          TextButton.icon(
            onPressed: _busy ? null : _pick,
            icon: const Icon(AppIcons.camera),
            label: Text(l10n.agentCustomAvatarPick),
          ),
          if (_avatar != null)
            TextButton(
              onPressed: _busy ? null : () => setState(() => _avatar = null),
              child: Text(l10n.agentCustomAvatarReset),
            ),
          TextFormField(
            initialValue: _nickname,
            enabled: !_busy,
            onChanged: (value) => _nickname = value,
            decoration: InputDecoration(labelText: l10n.engineAccountNickname, hintText: widget.profile.displayName),
          ),
          const SizedBox(height: 12),
          Text(l10n.engineAccountAppearanceHint, style: Theme.of(context).textTheme.bodySmall),
          if (_error case final error?) Text(error, style: TextStyle(color: Theme.of(context).colorScheme.error)),
        ],
      ),
      actions: [
        TextButton(onPressed: _busy ? null : () => Navigator.pop(context), child: Text(l10n.commonCancel)),
        FilledButton(onPressed: _busy ? null : _save, child: Text(l10n.commonSave)),
      ],
    );
  }
}
