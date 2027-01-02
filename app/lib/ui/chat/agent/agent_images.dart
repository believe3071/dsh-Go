import 'dart:async';
import 'dart:typed_data';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/l10n.dart';
import '../../../state/agent_backend_state.dart';
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import '../artifact_preview.dart' show ImageViewerPage, openPreview;
import '../widgets/image_actions.dart' show showImageActions;
import '../widgets/image_gallery.dart' show ViewerImage;
import '../widgets/image_shelf.dart';
import '../widgets/picture_flight.dart' show standingSize;
import '../widgets/stream_row.dart' show StreamThread;

/// The Host registers image references on the live instance, not on the
/// conversation. A restarted process can reuse both conversation and image IDs.
final agentImageProvider = FutureProvider.autoDispose.family<Uint8List?, (String, String)>((ref, key) async {
  final (session, _, connected) = ref.watch(
    agentChatProvider.select((v) => (v.session?.key, v.session?.instanceId, v.connected)),
  );
  if (session != key.$1 || !connected) return null;
  ref.watch(agentBackendsConnectionProvider.select((connection) => connection?.client));
  final bytes = await ref.read(agentChatProvider.notifier).image(key.$2);
  if (bytes == null || !ref.mounted) return null;
  ref.keepAlive();
  return Uint8List.fromList(bytes);
});

/// An agent message's pictures; a tap opens them with the rest of its turn's.
class AgentImageStrip extends ConsumerStatefulWidget {
  const AgentImageStrip({super.key, required this.images, this.ofTurn});

  final List<AgentImage> images;

  /// Every picture of the turn [images] are in; null: these alone.
  final List<AgentImage> Function()? ofTurn;

  @override
  ConsumerState<AgentImageStrip> createState() => _AgentImageStripState();
}

class _AgentImageStripState extends ConsumerState<AgentImageStrip> {
  final _shelf = GlobalKey<ImageShelfState>();

  Object _tag(AgentImage image) => (this, image.id);

  @override
  Widget build(BuildContext context) {
    final (session, asleep, opening, connected, unanswered) = ref.watch(
      agentChatProvider.select(
        (v) => (v.session?.key, v.asleep && v.error == null, v.opening, v.connected, v.unanswered),
      ),
    );
    if (!connected) return Text(context.l10n.chatReconnecting);
    if (session == null) {
      if (opening) return Text(context.l10n.agentOpeningSession);
      // A disk preview has descriptors only. Leave starting the agent to an
      // explicit action, just like the wake button above the composer.
      return Align(
        alignment: AlignmentDirectional.centerStart,
        child: asleep && !unanswered && ref.watch(agentBackendsConnectionProvider) != null
            ? TextButton.icon(
                icon: const Icon(AppIcons.image),
                label: Text(context.l10n.agentWakeForImages),
                onPressed: () => unawaited(ref.read(agentChatProvider.notifier).wake()),
              )
            : Text(unanswered ? context.l10n.commonNotConnected : context.l10n.agentAsleep),
      );
    }
    final images = widget.images;
    return ImageShelf(
      key: _shelf,
      compact: context.findAncestorWidgetOfExactType<StreamThread>() != null,
      count: images.length,
      sizeOf: (index) => _sizeOf(images[index]),
      itemBuilder: (context, index, room) => _Tile(
        session: session,
        image: images[index],
        room: room,
        heroTag: _tag(images[index]),
        onTap: () => _open(session, images[index], room),
      ),
    );
  }

  void _open(String session, AgentImage tapped, ShelfRoom room) {
    final container = ProviderScope.containerOf(context, listen: false);
    final dpr = MediaQuery.devicePixelRatioOf(context);
    String? instance() => container.read(agentChatProvider).session?.instanceId;
    final opened = instance();
    final own = {for (final (index, image) in widget.images.indexed) image.id: index};
    final images = widget.ofTurn?.call() ?? widget.images;
    unawaited(
      openPreview(
        context,
        ImageViewerPage.gallery(
          images: [
            for (final image in images)
              () {
                final provider = agentImageProvider((session, image.id));
                final held = container.exists(provider) ? container.read(provider).value : null;
                final name = image.name ?? '${image.id}.png';
                final tag = own.containsKey(image.id) ? _tag(image) : null;
                final preview = tag == null || held == null ? null : shelfImage(MemoryImage(held), room, dpr);
                return held == null
                    ? ViewerImage.lazy(
                        name: name,
                        heroTag: tag,
                        size: _sizeOf(image),
                        load: () async {
                          final bytes = await container.read(provider.future);
                          // A restarted Agent gives the same IDs to other pictures.
                          if (instance() != opened) throw StateError('agent restarted');
                          return MemoryImage(bytes!);
                        },
                        onRetry: () => container.invalidate(provider),
                      )
                    : ViewerImage(
                        name: name,
                        image: MemoryImage(held),
                        heroTag: tag,
                        size: _sizeOf(image) ?? (preview == null ? null : standingSize(preview)),
                        preview: preview,
                      );
              }(),
          ],
          initial: images.indexWhere((image) => image.id == tapped.id),
          onShown: (index) {
            if (own[images[index].id] case final at?) _shelf.currentState?.reveal(at);
          },
        ),
      ),
    );
  }
}

Size? _sizeOf(AgentImage image) => switch (image) {
  AgentImage(:final width?, :final height?) when width > 0 && height > 0 => Size(width.toDouble(), height.toDouble()),
  _ => null,
};

class _Tile extends ConsumerWidget {
  const _Tile({
    required this.session,
    required this.image,
    required this.room,
    required this.heroTag,
    required this.onTap,
  });

  final String session;
  final AgentImage image;
  final ShelfRoom room;
  final Object heroTag;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final provider = agentImageProvider((session, image.id));
    final bytes = ref.watch(provider);
    final data = bytes.isLoading ? null : bytes.value;
    final name = image.name ?? '${image.id}.png';
    return ImageTile(
      name: name,
      image: data == null ? null : MemoryImage(data),
      room: room,
      natural: _sizeOf(image),
      heroTag: heroTag,
      placeholder: bytes.isLoading
          ? null
          : IconButton(
              tooltip: context.l10n.commonRetry,
              icon: Icon(AppIcons.imageBroken, color: DshColors.of(context).textTertiary),
              onPressed: () => ref.invalidate(provider),
            ),
      onTap: data == null ? null : onTap,
      onLongPress: data == null
          ? null
          : () => showImageActions(context, image: MemoryImage(data), load: () async => data, name: name),
    );
  }
}
