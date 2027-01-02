// What a device is, in a line under its name; what it has and can build is a tap away.

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';

import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../common/expand_reveal.dart';
import '../common/keyboard_press.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';

const _names = {
  'web': 'Web',
  'android': 'Android',
  'ios': 'iOS',
  'macos': 'macOS',
  'windows': 'Windows',
  'linux': 'Linux',
  'docker': 'Docker',
  'node': 'Node',
  'python': 'Python',
  'flutter': 'Flutter',
  'dart': 'Dart',
  'java': 'Java',
  'go': 'Go',
  'rust': 'Rust',
  'git': 'Git',
  'xcode': 'Xcode',
};

/// 「macOS 27 · 8 核 · 24 GB」.
String hiveDeviceSpec(L10n l10n, HiveDeviceCard card) => [
  ?card.os?.replaceFirst(RegExp(r'(?<=\d)\.0$'), ''),
  if (card.cores case final cores?) l10n.hiveCardCores(cores),
  if (card.memoryGb case final memory?) '$memory GB',
].join(' · ');

class HiveDeviceSpec extends StatefulWidget {
  const HiveDeviceSpec({super.key, required this.card});

  final HiveDeviceCard card;

  @override
  State<HiveDeviceSpec> createState() => _HiveDeviceSpecState();
}

class _HiveDeviceSpecState extends State<HiveDeviceSpec> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n, theme = Theme.of(context), colors = DshColors.of(context), card = widget.card;
    final quiet = AppType.tabular(theme.textTheme.bodySmall!.copyWith(color: theme.colorScheme.onSurfaceVariant));
    final builds = [for (final build in card.builds) _names[build] ?? build];
    final tools = [
      for (final MapEntry(key: tool, value: version) in card.tools.entries)
        // The patch is nobody's concern here.
        '${_names[tool] ?? tool} ${RegExp(r'^\d+\.\d+').stringMatch(version) ?? version}',
    ];
    final spec = hiveDeviceSpec(l10n, card), more = builds.isNotEmpty || tools.isNotEmpty;
    Widget line(IconData icon, String label, List<String> names) => Semantics(
      label: '$label：${names.join('，')}',
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.only(top: 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 7,
          children: [
            SizedBox(
              height: MediaQuery.textScalerOf(context).scale(quiet.fontSize!) * quiet.height!,
              child: Icon(icon, size: 13, color: colors.textTertiary),
            ),
            Expanded(
              // Without signs between them: a line would end in one.
              child: Wrap(spacing: 12, children: [for (final name in names) Text(name, style: quiet)]),
            ),
          ],
        ),
      ),
    );
    final details = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (builds.isNotEmpty) line(AppIcons.artifacts, l10n.hiveCardBuilds, builds),
        if (tools.isNotEmpty) line(AppIcons.tool, l10n.hiveCardTools, tools),
      ],
    );
    if (spec.isEmpty) return details;
    final toggle = more ? feelTap(() => setState(() => _open = !_open)) : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          button: more,
          expanded: more ? _open : null,
          child: KeyboardPress(
            onPress: toggle,
            shape: const RoundedSuperellipseBorder(borderRadius: BorderRadius.all(Radius.circular(AppShape.xs))),
            gap: 3,
            child: GestureDetector(
              key: const ValueKey('hive-device-spec'),
              behavior: HitTestBehavior.opaque,
              onTap: toggle,
              child: Row(
                spacing: 5,
                children: [
                  Flexible(
                    child: Text(spec, maxLines: 1, overflow: TextOverflow.ellipsis, style: quiet),
                  ),
                  if (more)
                    AnimatedRotation(
                      turns: _open ? 0.5 : 0,
                      duration: AppMotion.of(context, AppMotion.collapse),
                      curve: AppMotion.collapseCurve,
                      child: Icon(AppIcons.expand, size: 11, color: colors.textTertiary),
                    ),
                ],
              ),
            ),
          ),
        ),
        ExpandReveal(open: _open, child: details),
      ],
    );
  }
}
