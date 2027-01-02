// From a picture on screen to the message being written about it.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../../l10n/l10n.dart';
import '../../../state/attachments.dart';
import '../../common/brief_notice.dart';
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import 'image_actions.dart' show ImageBytes;
import 'image_markup.dart';

/// Takes a picture into a composer; false when it has no room for it.
typedef ImageAsk = bool Function(DraftAttachment picture);

/// The composer that takes pictures of the conversation below.
class ImageAskScope extends InheritedWidget {
  const ImageAskScope({super.key, required this.ask, this.home, required super.child});

  /// Puts a picture in the composer and the caret beside it, unsent. Null: nothing can be
  /// sent here (a read-only conversation).
  final ImageAsk? ask;

  /// The conversation's own route, seen from a page opened over it.
  final Route<Object?>? home;

  static ImageAsk? of(BuildContext context) => context.getInheritedWidgetOfExactType<ImageAskScope>()?.ask;

  /// [page], opened from [from] on a route of its own, with the same composer.
  static Widget carry(BuildContext from, Widget page) => switch (from.getInheritedWidgetOfExactType<ImageAskScope>()) {
    ImageAskScope(:final ask?, :final home) => ImageAskScope(ask: ask, home: home ?? ModalRoute.of(from), child: page),
    _ => page,
  };

  /// Back to the composer, past a document the picture was opened from.
  static void leave(BuildContext context) {
    final home = context.getInheritedWidgetOfExactType<ImageAskScope>()!.home;
    Navigator.of(context).popUntil((route) => route == home || route.isFirst);
  }

  @override
  bool updateShouldNotify(ImageAskScope old) => false;
}

/// The viewer's two ways on from a picture: mark it up, or ask about it as it is. Either
/// closes the viewer once the picture is in the composer.
class ImageAskKeys extends StatelessWidget {
  const ImageAskKeys({super.key, required this.name, required this.load});

  static const height = 40.0;

  final String name;
  final ImageBytes load;

  Future<void> _go(BuildContext context, {required bool mark}) async {
    final ask = ImageAskScope.of(context)!;
    final DraftAttachment original;
    try {
      original = DraftAttachment.sniff(name, await load());
    } catch (_) {
      if (context.mounted) showBriefNotice(context, context.l10n.chatReadImageFailed);
      return;
    }
    // Left, or a second tap already went on: another pop would close the conversation itself.
    if (!context.mounted || ModalRoute.isCurrentOf(context) != true) return;
    final taken = mark
        ? await Navigator.of(context).push<DraftAttachment>(
                MaterialPageRoute(
                  fullscreenDialog: true,
                  builder: (_) => ImageMarkupPage(source: original, submit: ask),
                ),
              ) !=
              null
        : ask(original);
    if (taken && context.mounted) ImageAskScope.leave(context);
  }

  @override
  Widget build(BuildContext context) => Row(
    mainAxisAlignment: MainAxisAlignment.center,
    spacing: 8,
    children: [
      _AskKey(
        icon: AppIcons.markUp,
        label: context.l10n.chatImageMarkUp,
        onTap: () => unawaited(_go(context, mark: true)),
      ),
      _AskKey(icon: AppIcons.chat, label: context.l10n.chatImageAsk, onTap: () => unawaited(_go(context, mark: false))),
    ],
  );
}

class _AskKey extends StatelessWidget {
  const _AskKey({required this.icon, required this.label, required this.onTap});

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Flexible(
      child: Semantics(
        button: true,
        label: label,
        excludeSemantics: true,
        onTap: onTap,
        child: SizedBox(
          height: ImageAskKeys.height,
          child: GlassSurface(
            tier: GlassTier.chrome,
            stadium: true,
            onTap: onTap,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 18, color: theme.colorScheme.onSurface),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelLarge?.copyWith(color: theme.colorScheme.onSurface),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
