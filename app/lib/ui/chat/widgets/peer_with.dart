// What comes with the words of another agent: what the person said, how far it may go, whether
// the conversation before it can be read, and files.

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/l10n.dart';
import '../../../state/artifacts.dart' show artifactKindOf;
import '../../../state/handed_files.dart';
import '../../common/keyboard_press.dart';
import '../../common/pressable.dart';
import '../../session/workspace_files.dart' show formatBytes;
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import '../render/markdown_image.dart' show MarkdownImageScope;
import 'artifact_card.dart' show artifactIcon;
import 'open_file.dart';
import 'stream_row.dart';

String peerAllowLabel(L10n l10n, PeerAllow allow) => switch (allow) {
  PeerAllow.look => l10n.peersLook,
  PeerAllow.change => l10n.peersChange,
  PeerAllow.publish => l10n.peersPublish,
};

/// The marks of what comes with the words and its text stand in two columns, here and in [PeerFiles].
const _mark = 16.0, _gap = 8.0;

const _ring = RoundedSuperellipseBorder(borderRadius: BorderRadius.all(Radius.circular(AppShape.xs)));

/// What the person said, by their own mark. The first lines of it; a tap shows the rest.
class PeerOwnWords extends StatefulWidget {
  const PeerOwnWords(this.text, {super.key});

  final String text;

  @override
  State<PeerOwnWords> createState() => _PeerOwnWordsState();
}

class _PeerOwnWordsState extends State<PeerOwnWords> {
  static const _lines = 3;
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    // One step under the agent's words, like a quote in a bubble.
    final style = AppType.chatBody(context, scale: 14 / 16, color: scheme.onSurface);
    return LayoutBuilder(
      builder: (context, box) {
        final painter = TextPainter(
          text: TextSpan(text: widget.text, style: style),
          maxLines: _lines,
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
        )..layout(maxWidth: box.maxWidth - _mark - _gap);
        final long = painter.didExceedMaxLines, line = painter.preferredLineHeight;
        painter.dispose();
        final row = Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              height: line,
              child: Icon(AppIcons.account, size: _mark, color: scheme.onSurfaceVariant),
            ),
            const SizedBox(width: _gap),
            Flexible(
              child: Text(
                widget.text,
                maxLines: _open ? null : _lines,
                overflow: _open ? null : TextOverflow.ellipsis,
                style: style,
              ),
            ),
            if (long) ...[
              const SizedBox(width: 4),
              SizedBox(
                height: line,
                child: StreamChevron(open: _open),
              ),
            ],
          ],
        );
        void toggle() => setState(() => _open = !_open);
        return Semantics(
          label: context.l10n.peersOwnWords,
          button: long,
          expanded: long ? _open : null,
          child: long
              ? KeyboardPress(
                  onPress: toggle,
                  shape: _ring,
                  gap: 4,
                  child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: toggle, child: row),
                )
              : row,
        );
      },
    );
  }
}

/// The files that came with the words, a line each: kind, name and size. A tap shows one.
class PeerFiles extends StatelessWidget {
  const PeerFiles(this.files, {super.key});

  final List<PeerFileItem> files;

  @override
  Widget build(BuildContext context) =>
      Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [for (final file in files) _PeerFileRow(file)]);
}

class _PeerFileRow extends ConsumerWidget {
  const _PeerFileRow(this.file);

  final PeerFileItem file;

  static final _absolute = RegExp(r'^(?:[/~\\]|[A-Za-z]:)');

  VoidCallback? _open(BuildContext context, WidgetRef ref) {
    if (file.ref case final id?) {
      final load = ref.watch(handedFileProvider(id)).value;
      return load == null
          ? null
          : () => unawaited(openHeldFile(context, id: 'hand-$id', name: file.name, bytes: file.size ?? 0, load: load));
    }
    // One this agent sent off is still where it took it from.
    final scope = MarkdownImageScope.maybeOf(context), session = scope?.sessionId;
    final path = switch (file.path) {
      final path? when !_absolute.hasMatch(path) && scope?.baseDir != null => '${scope!.baseDir}/$path',
      final path => path,
    };
    return session == null || path == null ? null : () => unawaited(openSessionFile(context, session, path));
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context), muted = theme.colorScheme.onSurfaceVariant, open = _open(context, ref);
    final style = AppType.chatBody(context, scale: 14 / 16);
    final row = Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Icon(artifactIcon(artifactKindOf(file.name)), size: _mark, color: muted),
          const SizedBox(width: _gap),
          Expanded(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Expanded(child: _Name(file.name, style: style)),
                if (file.size case final size?) ...[
                  const SizedBox(width: 12),
                  Text(
                    formatBytes(size),
                    style: AppType.tabular(
                      theme.textTheme.bodySmall!.copyWith(color: DshColors.of(context).textTertiary),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
    return open == null
        ? row
        : KeyboardPress(
            onPress: open,
            shape: _ring,
            gap: 4,
            child: Pressable(onTap: open, semanticLabel: file.name, child: row),
          );
  }
}

/// A file's name on one line. A long one gives way before its ending, which says what it is.
class _Name extends StatelessWidget {
  const _Name(this.name, {required this.style});

  final String name;
  final TextStyle style;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final painter = TextPainter(
        maxLines: 1,
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
      );
      bool fits(String text) {
        painter
          ..text = TextSpan(text: text, style: style)
          ..layout();
        return painter.width <= box.maxWidth;
      }

      var shown = name;
      if (!fits(name)) {
        final chars = name.characters, dot = name.lastIndexOf('.');
        final ending = dot < 0 ? 0 : name.substring(dot).characters.length;
        final tail = chars.takeLast(ending > 8 ? 0 : ending + 3);
        var low = 0, high = chars.length - tail.length;
        while (low < high) {
          final middle = (low + high + 1) ~/ 2;
          fits('${chars.take(middle)}…$tail') ? low = middle : high = middle - 1;
        }
        shown = '${chars.take(low)}…$tail';
      }
      painter.dispose();
      return Text(shown, semanticsLabel: name, maxLines: 1, overflow: TextOverflow.ellipsis, style: style);
    },
  );
}
