// The quiet action capsules of a toolbar row: the filter capsule's fill
// (capsule_chip.dart) on something that is pressed rather than chosen.

import 'package:flutter/material.dart';

import '../../feel/feel.dart';
import 'pressable.dart';

Color _fill(BuildContext context) {
  final theme = Theme.of(context);
  return theme.brightness == Brightness.dark
      ? Colors.white.withValues(alpha: 0.07)
      : theme.colorScheme.onSurface.withValues(alpha: 0.05);
}

/// 一行里的文字操作:淡底胶囊,只有字,不带图标。彼此间距 8,和
/// [ActionCapsuleKey] 同高。
class ActionCapsule extends StatelessWidget {
  const ActionCapsule({super.key, required this.label, required this.onTap, this.trailing, this.semanticLabel});

  final String label;
  final VoidCallback onTap;

  /// A small mark after the label: the ✕ of a filter that a tap clears.
  final IconData? trailing;

  /// Read instead of [label].
  final String? semanticLabel;

  static const height = 34.0;
  static const inset = 14.0;
  static const gap = 8.0;

  static TextStyle labelStyle(BuildContext context) {
    final theme = Theme.of(context);
    return theme.textTheme.labelLarge!.copyWith(fontSize: 13, color: theme.colorScheme.onSurfaceVariant);
  }

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    label: semanticLabel ?? label,
    onTap: onTap,
    excludeSemantics: true,
    child: Pressable(
      behavior: HitTestBehavior.translucent,
      child: Material(
        color: _fill(context),
        shape: const StadiumBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: feelTap(onTap),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: height),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: inset, vertical: 6),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 6,
                children: [
                  Flexible(
                    child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: labelStyle(context)),
                  ),
                  if (trailing case final icon?)
                    Icon(icon, size: 14, color: Theme.of(context).colorScheme.onSurfaceVariant),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

/// 同一行里只用图形就说得清的操作(查找、日历):同底色的圆键。
class ActionCapsuleKey extends StatelessWidget {
  const ActionCapsuleKey({super.key, required this.icon, required this.tooltip, required this.onTap});

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: tooltip,
    excludeFromSemantics: true,
    child: Semantics(
      button: true,
      label: tooltip,
      onTap: onTap,
      excludeSemantics: true,
      child: Pressable(
        behavior: HitTestBehavior.translucent,
        child: Material(
          color: _fill(context),
          shape: const CircleBorder(),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: feelTap(onTap),
            child: SizedBox.square(
              dimension: ActionCapsule.height,
              child: Icon(icon, size: 18, color: Theme.of(context).colorScheme.onSurfaceVariant),
            ),
          ),
        ),
      ),
    ),
  );
}
