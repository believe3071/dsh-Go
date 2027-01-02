// What agents settled on for later, a line each, as those at work have theirs: who is to do it,
// what, and when. A tap lays it out whole, with the way to take it back.
//
// ```
//  ⬡  跑一遍回归测试，有问题就修                明天 09:00
//     Codex · 书房电脑
// ```

import 'dart:async';
import 'dart:math';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart' show DateFormat;

import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../state/hive_later.dart';
import '../../state/hive_state.dart';
import '../common/fluid_bits.dart';
import '../common/keyboard_press.dart';
import '../common/pressable.dart';
import '../common/smooth_size.dart';
import '../features/feature_format.dart' show formatWhen;
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'hive_bits.dart';
import 'hive_comb.dart';
import 'hive_items.dart';
import 'hive_tint.dart';

/// What [later] waits for, in as few words as it takes: 「14:30」, 「明天 09:00」, 「等 Codex 做完」.
String hiveLaterWhen(L10n l10n, HiveLater later, int now) {
  if (later.at case final at?) {
    final time = DateTime.fromMillisecondsSinceEpoch(at), today = DateTime.fromMillisecondsSinceEpoch(now);
    return DateUtils.isSameDay(time, today)
        ? DateFormat.Hm(l10n.localeName).format(time)
        : formatWhen(time, now: today);
  }
  if (later.after case final after?) {
    final agent = after.split(RegExp('[/@]')).first;
    final name = hiveAgentName(agent, later.afterLabel.isEmpty ? agent : later.afterLabel);
    return l10n.hiveLaterAfter(hiveNameAmong(l10n, name));
  }
  return later.event ?? '';
}

const _ring = RoundedSuperellipseBorder(borderRadius: BorderRadius.all(Radius.circular(AppShape.sm)));

class HiveLaterList extends StatefulWidget {
  const HiveLaterList({super.key, required this.items, required this.now, this.onCancel, this.shown = 4});

  /// As `hiveLaterListed` gives them.
  final List<HiveLaterItem> items;
  final int now;

  /// Takes it back; null when it cannot be done from here.
  final Future<bool> Function()? Function(HiveLaterItem item)? onCancel;
  final int shown;

  @override
  State<HiveLaterList> createState() => _HiveLaterListState();
}

class _HiveLaterListState extends State<HiveLaterList> {
  bool _all = false;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n, theme = Theme.of(context), ink = DshColors.of(context).textTertiary;
    final more = widget.items.length - widget.shown;
    void flip() {
      Feel.tick();
      setState(() => _all = !_all);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        HiveItems(
          items: [
            for (final item in _all ? widget.items : widget.items.take(widget.shown))
              (id: item.id, child: _Row(item: item, now: widget.now, onCancel: widget.onCancel?.call(item))),
          ],
        ),
        if (more > 0)
          Semantics(
            button: true,
            child: KeyboardPress(
              onPress: flip,
              shape: _ring,
              child: Pressable(
                key: const ValueKey('hive-later-more'),
                onTap: flip,
                behavior: HitTestBehavior.opaque,
                child: Padding(
                  // In line with the words above.
                  padding: const EdgeInsetsDirectional.only(start: _Row.mark + _Row.gap, top: 6, bottom: 10),
                  child: Row(
                    spacing: 5,
                    children: [
                      Text(
                        _all ? l10n.roomLess : l10n.hiveAsksMore(more),
                        style: theme.textTheme.bodySmall?.copyWith(color: ink),
                      ),
                      Icon(_all ? AppIcons.collapse : AppIcons.expand, size: 11, color: ink),
                    ],
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _Row extends StatefulWidget {
  const _Row({required this.item, required this.now, required this.onCancel});

  static const mark = 38.0, gap = 12.0;

  final HiveLaterItem item;
  final int now;
  final Future<bool> Function()? onCancel;

  @override
  State<_Row> createState() => _RowState();
}

class _RowState extends State<_Row> {
  bool _open = false, _cancelling = false;

  Future<void> _cancel() async {
    if (_cancelling) return;
    setState(() => _cancelling = true);
    // Taken: it stays so until the Host has told, and the line goes.
    if (!await widget.onCancel!() && mounted) setState(() => _cancelling = false);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n, theme = Theme.of(context), scheme = theme.colorScheme, colors = DshColors.of(context);
    final item = widget.item, later = item.later, done = item.state == HiveLaterState.done;
    final (time, ink) = switch (item.state) {
      HiveLaterState.sent => (l10n.hiveLaterGoing, colors.textTertiary),
      HiveLaterState.failed => (l10n.commonFailed, colors.warning),
      HiveLaterState.interrupted => (l10n.hiveLaterInterrupted, colors.warning),
      HiveLaterState.done => (l10n.commonCompleted, colors.textTertiary),
      _ => (hiveLaterWhen(l10n, later, widget.now), colors.textTertiary),
    };
    final who = [item.name, if (item.elsewhere) ?item.place].where((each) => each.isNotEmpty).join(' · ');
    final quiet = theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant);
    final scaler = MediaQuery.textScalerOf(context);
    double high(TextStyle style) => scaler.scale(style.fontSize!) * style.height!;
    final lines = high(theme.textTheme.bodyMedium!) + 3 + high(quiet!);
    void toggle() => setState(() => _open = !_open);
    return LayoutBuilder(
      builder: (context, box) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: SmoothSize(
          duration: AppMotion.of(context, AppMotion.collapse),
          curve: AppMotion.collapseCurve,
          alignment: Alignment.topCenter,
          clipBehavior: Clip.none,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Semantics(
                button: true,
                expanded: _open,
                label: [headlineOf(later.text), who, time].join('，'),
                excludeSemantics: true,
                onTap: toggle,
                child: KeyboardPress(
                  onPress: toggle,
                  shape: _ring,
                  gap: 4,
                  child: Pressable(
                    onTap: toggle,
                    behavior: HitTestBehavior.opaque,
                    child: AnimatedOpacity(
                      opacity: done ? 0.55 : 1,
                      duration: AppMotion.of(context, AppMotion.standard),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: _Row.gap,
                        children: [
                          // Beside the two lines, and there it stays when the first is laid out whole.
                          SizedBox(
                            height: max(_Row.mark, lines),
                            child: Center(
                              child: HiveComb(
                                agent: item.agent,
                                name: item.name,
                                level: item.state == HiveLaterState.sent ? 0.1 : 0,
                                size: _Row.mark,
                              ),
                            ),
                          ),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              spacing: 3,
                              children: [
                                Row(
                                  crossAxisAlignment: CrossAxisAlignment.baseline,
                                  textBaseline: TextBaseline.alphabetic,
                                  spacing: 12,
                                  children: [
                                    Expanded(
                                      child: Text(
                                        _open ? later.text : headlineOf(later.text),
                                        maxLines: _open ? 12 : 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: theme.textTheme.bodyMedium,
                                      ),
                                    ),
                                    if (done)
                                      Icon(AppIcons.done, size: 13, color: HiveTint.of(context).honeyInk)
                                    else
                                      ConstrainedBox(
                                        constraints: BoxConstraints(maxWidth: box.maxWidth * 0.4),
                                        child: Text(
                                          time,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: AppType.tabular(theme.textTheme.labelMedium!.copyWith(color: ink)),
                                        ),
                                      ),
                                  ],
                                ),
                                Text(who, maxLines: 1, overflow: TextOverflow.ellipsis, style: quiet),
                                if (_open)
                                  if (later.why case final why? when item.broken)
                                    Text(why, maxLines: 3, overflow: TextOverflow.ellipsis, style: quiet),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              if (_open && item.open && widget.onCancel != null)
                Padding(
                  padding: const EdgeInsetsDirectional.only(start: _Row.mark + _Row.gap, top: 8),
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: HiveKey(
                      key: ValueKey('hive-later-cancel-${item.id}'),
                      label: l10n.commonCancel,
                      leading: _cancelling ? QuietArc(size: 13, color: scheme.onSurfaceVariant) : null,
                      onTap: () => unawaited(_cancel()),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
