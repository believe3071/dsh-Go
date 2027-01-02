import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/l10n.dart';
import '../../../media/gallery.dart' show imageProviderBytes;
import '../../../state/artifact_files.dart';
import '../../../state/artifacts.dart';
import '../../../state/attachments.dart';
import '../../../state/chat_state.dart';
import '../../../state/draft_store.dart' show chatDraftOwnerProvider;
import '../../../state/sessions_state.dart';
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import '../artifact_preview.dart' show ArtifactPreviewPage, ImageViewerPage, openPreview;
import '../render/markdown_image.dart' show MarkdownImageScope, maxMarkdownImageBytes, workspaceImagePath;
import '../tool_view.dart';
import 'image_actions.dart' show showImageActions;
import 'image_gallery.dart' show ViewerImage;
import 'image_shelf.dart';
import 'picture_flight.dart' show standingSize;
import 'stream_row.dart' show StreamThread;

/// One authoritative image carried by a succeeded tool call: either a durable
/// [ImageAttachment] from `resultParts` or a legacy `read_image` path.
@immutable
final class ToolImageRef {
  const ToolImageRef.attachment(ImageAttachment this.attachment, {this.tool}) : path = null;
  const ToolImageRef.workspacePath(String this.path, {this.tool}) : attachment = null;

  final ImageAttachment? attachment;
  final String? path;

  /// The call that brought it.
  final ToolChatItem? tool;

  String get dedupeKey => attachment != null ? 'a:${attachment!.attachmentId}' : 'p:$path';

  Size? get size => switch (attachment) {
    ImageAttachment(:final width?, :final height?) when width > 0 && height > 0 => Size(
      width.toDouble(),
      height.toDouble(),
    ),
    _ => null,
  };
}

/// Collects authoritative images from succeeded tools in call order, skipping
/// generated-media calls (`dsh-go/media`, already surfaced as `MediaCard`) and
/// deduplicating repeated attachment ids or paths.
///
/// Inspects `resultParts` directly without parsing tool arguments except for
/// legacy path-only `read_image` calls.
List<ToolImageRef> collectToolImageRefs(Iterable<ToolChatItem> tools) {
  final refs = <ToolImageRef>[];
  final seen = <String>{};
  for (final tool in tools) {
    if (tool.status != ToolStatus.succeeded) continue;
    if (toolMedia(tool) != null) continue;
    var hadAttachment = false;
    for (final part in tool.resultParts) {
      if (part is! ImagePart) continue;
      final attachment = part.attachment;
      if (attachment.attachmentId.isEmpty) continue;
      hadAttachment = true;
      final ref = ToolImageRef.attachment(attachment, tool: tool);
      if (seen.add(ref.dedupeKey)) refs.add(ref);
    }
    if (!hadAttachment && tool.name == 'read_image') {
      final path = ToolView.of(tool).imagePath;
      if (path != null && path.isNotEmpty) {
        final ref = ToolImageRef.workspacePath(path, tool: tool);
        if (seen.add(ref.dedupeKey)) refs.add(ref);
      }
    }
  }
  return refs;
}

/// The images of one call, under its row or in its details.
class ToolImages extends StatelessWidget {
  const ToolImages({super.key, required this.view});

  final ToolView view;

  @override
  Widget build(BuildContext context) => ToolImageStrip(
    images: [
      for (final attachment in view.images) ToolImageRef.attachment(attachment, tool: view.item),
      if (view.imagePath case final path?) ToolImageRef.workspacePath(path, tool: view.item),
    ],
  );
}

/// How many pictures the strip under a folded header holds.
class ToolImageCount extends StatelessWidget {
  const ToolImageCount(this.count, {super.key});

  final int count;

  @override
  Widget build(BuildContext context) {
    final color = DshColors.of(context).textTertiary;
    return Semantics(
      label: context.l10n.chatImageCount(count),
      excludeSemantics: true,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(AppIcons.image, size: 14, color: color),
          const SizedBox(width: 3),
          Text('$count', style: AppType.tabular(AppType.monoLabel(color: color))),
        ],
      ),
    );
  }
}

/// Tool pictures in the conversation ([ImageShelf]). Each is read when it comes near the
/// screen; a tap opens every picture of the same turn, starting at that one.
class ToolImageStrip extends ConsumerStatefulWidget {
  const ToolImageStrip({super.key, required this.images});

  final List<ToolImageRef> images;

  @override
  ConsumerState<ToolImageStrip> createState() => _ToolImageStripState();
}

class _ToolImageStripState extends ConsumerState<ToolImageStrip> {
  final _shelf = GlobalKey<ImageShelfState>();

  /// Of pictures that came without a size, as decoded.
  final _sizes = <String, Size>{};

  /// The same picture can be on screen in two places: tags belong to this strip alone.
  Object _tag(ToolImageRef image) => (this, image.dedupeKey);

  ({String? sessionId, int? turn, MarkdownImageScope? scope}) _where() {
    final scope = MarkdownImageScope.maybeOf(context);
    return (
      sessionId: scope == null ? ref.read(currentSessionProvider) : scope.sessionId,
      turn: scope?.turn,
      scope: scope,
    );
  }

  String _resolve(String rawPath, String sessionId, MarkdownImageScope? scope) {
    final chat = chatProvider(sessionId);
    final header = ref.exists(chat) ? ref.read(chat.notifier).header : null;
    final knownSessions = ref.exists(sessionsProvider) ? ref.read(sessionsProvider).value : null;
    final cwd = header?.cwd ?? knownSessions?.where((s) => s.sessionId == sessionId).firstOrNull?.cwd;
    return workspaceImagePath(
      rawPath,
      baseDir: scope?.baseDir,
      cwd: cwd,
      local: ref.read(artifactFilesFor(sessionId)).isLocal,
    );
  }

  /// All pictures of the turn these belong to; just these where no open chat holds the turn.
  List<ToolImageRef> _ofTurn(String sessionId, int? turn) {
    final own = widget.images;
    if (turn == null || !ref.exists(chatProvider(sessionId))) return own;
    final chat = ref.read(chatProvider(sessionId));
    final trace = chat.turns.where((trace) => trace.turn == turn).firstOrNull;
    if (trace == null) return own;
    final all = collectToolImageRefs([
      for (final item in chat.items)
        if (item is ToolChatItem)
          if (item.seq case final seq? when seq > trace.startSeq && (trace.endSeq == null || seq < trace.endSeq!)) item,
    ]);
    final keys = {for (final image in all) image.dedupeKey};
    return own.every((image) => keys.contains(image.dedupeKey)) ? all : own;
  }

  void _open(ToolImageRef tapped, ShelfRoom room) {
    final (:sessionId, :turn, :scope) = _where();
    if (sessionId == null) return;
    final images = _ofTurn(sessionId, turn);
    Artifact artifact(String path) =>
        Artifact(path: path, origin: ArtifactOrigin.linked, turn: turn ?? 0, snapshotImage: turn != null);
    final container = ProviderScope.containerOf(context, listen: false);
    final dpr = MediaQuery.devicePixelRatioOf(context);

    /// What the tile of a file shows.
    ImageProvider? shown(String path) {
      AsyncValue<ImageProvider?>? held;
      if (turn == null) {
        final thumbnail = artifactThumbnailProvider((sessionId, path));
        if (container.exists(thumbnail)) held = container.read(thumbnail);
      } else {
        final thumbnail = turnArtifactThumbnailProvider((sessionId, path, turn));
        if (container.exists(thumbnail)) held = container.read(thumbnail);
      }
      return held?.value == null ? null : shelfImage(held!.value!, room, dpr);
    }

    if (images.length == 1 && tapped.path != null) {
      final path = _resolve(tapped.path!, sessionId, scope);
      final image = shown(path);
      unawaited(
        openPreview(
          context,
          ArtifactPreviewPage(
            sessionId: sessionId,
            artifact: artifact(path),
            places: [if (image != null) (tag: _tag(tapped), shown: image)],
          ),
        ),
      );
      return;
    }
    // The container is captured above: this row may unmount while the viewer is open.
    final owner = container.read(chatDraftOwnerProvider);
    bool sameOwner() => container.read(chatDraftOwnerProvider) == owner;
    final fallbackName = context.l10n.chatFile;
    final own = {for (final (index, image) in widget.images.indexed) image.dedupeKey: index};

    ViewerImage entry(ToolImageRef image) {
      final tag = own.containsKey(image.dedupeKey) ? _tag(image) : null;
      final caption = switch (image.tool) {
        final tool? => _stepName(tool),
        null => null,
      };
      if (image.attachment case final attachment?) {
        final name = attachment.name ?? fallbackName;
        final provider = sessionImageProvider((sessionId, attachment));
        final held = container.exists(provider) ? container.read(provider).value : null;
        if (held != null) {
          final original = MemoryImage(held);
          final preview = tag == null ? null : shelfImage(original, room, dpr);
          return ViewerImage(
            name: name,
            image: original,
            heroTag: tag,
            caption: caption,
            size: image.size ?? (preview == null ? null : standingSize(preview)),
            preview: preview,
          );
        }
        return ViewerImage.lazy(
          name: name,
          heroTag: tag,
          caption: caption,
          size: image.size,
          load: () async {
            if (!sameOwner()) throw StateError(appL10n.pluginsOperationHostChanged);
            return MemoryImage(await container.read(provider.future));
          },
          onRetry: () {
            if (!sameOwner()) return;
            final current = container.read(provider);
            if (current.hasError && !current.isLoading) container.invalidate(provider);
          },
        );
      }
      final path = _resolve(image.path!, sessionId, scope);
      final preview = tag == null ? null : shown(path);
      return ViewerImage.lazy(
        name: baseName(path),
        heroTag: tag,
        caption: caption,
        preview: preview,
        size: preview == null ? null : standingSize(preview),
        load: () async {
          if (!sameOwner()) throw StateError(appL10n.pluginsOperationHostChanged);
          final file = await container
              .read(artifactFilesFor(sessionId))
              .materialize(sessionId, artifact(path), maxBytes: maxMarkdownImageBytes);
          return FileImage(file);
        },
      );
    }

    unawaited(
      openPreview(
        context,
        ImageViewerPage.gallery(
          images: images.map(entry).toList(growable: false),
          initial: images.indexWhere((image) => image.dedupeKey == tapped.dedupeKey),
          onShown: (index) {
            if (own[images[index].dedupeKey] case final at?) _shelf.currentState?.reveal(at);
          },
        ),
      ),
    );
  }

  static String _stepName(ToolChatItem tool) {
    final view = ToolView.of(tool);
    final summary = view.pluginTitle ?? view.foldedSummary;
    return summary.isEmpty || summary.startsWith(view.verb)
        ? (summary.isEmpty ? view.verb : summary)
        : '${view.verb} · $summary';
  }

  @override
  Widget build(BuildContext context) {
    final images = widget.images;
    if (images.isEmpty) return const SizedBox.shrink();
    final scope = MarkdownImageScope.maybeOf(context);
    final sessionId = scope == null ? ref.watch(currentSessionProvider) : scope.sessionId;
    if (sessionId == null) return Text(context.l10n.chatImageOffline);
    return ImageShelf(
      key: _shelf,
      compact: context.findAncestorWidgetOfExactType<StreamThread>() != null,
      count: images.length,
      sizeOf: (index) => images[index].size ?? _sizes[images[index].dedupeKey],
      itemBuilder: (context, index, room) {
        final image = images[index];
        return _ToolTile(
          key: ValueKey(image.dedupeKey),
          sessionId: sessionId,
          turn: scope?.turn,
          image: image,
          path: image.path == null ? null : _resolve(image.path!, sessionId, scope),
          room: room,
          heroTag: _tag(image),
          onSize: (size) => _sizes[image.dedupeKey] = size,
          onTap: () => _open(image, room),
        );
      },
    );
  }
}

class _ToolTile extends ConsumerWidget {
  const _ToolTile({
    super.key,
    required this.sessionId,
    required this.turn,
    required this.image,
    required this.path,
    required this.room,
    required this.heroTag,
    required this.onSize,
    required this.onTap,
  });

  final String sessionId;
  final int? turn;
  final ToolImageRef image;

  /// [ToolImageRef.path] as the Host knows it.
  final String? path;
  final ShelfRoom room;
  final Object heroTag;
  final ValueChanged<Size> onSize;
  final VoidCallback onTap;

  /// The thumbnail, and whether it is still on its way.
  (ImageProvider?, bool) _watch(WidgetRef ref) {
    if (image.attachment case final attachment?) {
      if (attachment.attachmentId.isEmpty || (attachment.bytes ?? 0) > maxThumbnailBytes) return (null, false);
      final read = ref.watch(sessionImageProvider((sessionId, attachment)));
      final bytes = read.value;
      return (bytes != null && bytes.length <= maxThumbnailBytes ? MemoryImage(bytes) : null, read.isLoading);
    }
    final read = switch (turn) {
      null => ref.watch(artifactThumbnailProvider((sessionId, path!))),
      final turn => ref.watch(turnArtifactThumbnailProvider((sessionId, path!, turn))),
    };
    return (read.value, read.isLoading);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final (provider, loading) = _watch(ref);
    final name = image.attachment?.name ?? (path == null ? context.l10n.chatFile : baseName(path!));
    return ImageTile(
      name: name,
      image: provider,
      room: room,
      natural: image.size,
      heroTag: heroTag,
      onSize: onSize,
      // No thumbnail (too large, a format the Host can't shrink): the original may still open.
      placeholder: path == null || loading
          ? null
          : TextButton.icon(
              icon: const Icon(AppIcons.image),
              label: Text(context.l10n.chatImageTapToView),
              onPressed: onTap,
            ),
      onTap: onTap,
      onLongPress: provider == null
          ? null
          : () => showImageActions(context, image: provider, load: () => imageProviderBytes(provider), name: name),
    );
  }
}
