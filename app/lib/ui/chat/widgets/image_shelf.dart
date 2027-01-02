// Pictures in a conversation, whole and large enough to read: one alone at its own shape,
// several side by side at one height, scrolled sideways.

import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../../../desktop/platform.dart';
import '../../../l10n/l10n.dart';
import '../../common/edge_fade.dart';
import '../../shell/page_frame.dart' show GlassIconButton;
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import 'picture_flight.dart';

/// The room a picture has: [height] is exact in a row of several, the most for one alone.
typedef ShelfRoom = ({double width, double height, bool row});

class ImageShelf extends StatefulWidget {
  const ImageShelf({
    super.key,
    required this.count,
    required this.sizeOf,
    required this.itemBuilder,
    this.compact = false,
  });

  final int count;

  /// Natural size in pixels; null while unknown.
  final Size? Function(int index) sizeOf;
  final Widget Function(BuildContext context, int index, ShelfRoom room) itemBuilder;

  /// One of many steps, each with a picture of its own: even one alone is no taller than a row,
  /// and none is read before it comes near the screen (the steps are all built at once).
  final bool compact;

  static const gap = 8.0;

  static bool _roomy(BuildContext context) => isDesktop || MediaQuery.sizeOf(context).shortestSide >= 600;

  static double rowHeight(BuildContext context) => _roomy(context) ? 200 : 150;
  static double singleHeight(BuildContext context) => _roomy(context) ? 360 : 280;

  @override
  State<ImageShelf> createState() => ImageShelfState();
}

class ImageShelfState extends State<ImageShelf> {
  final _scroll = ScrollController();
  bool _hovered = false;
  ShelfRoom? _room;
  late bool _near = !widget.compact;
  final _tiles = <int, GlobalKey>{};

  @override
  void initState() {
    super.initState();
    if (!_near) _look();
  }

  /// Within a screen of what is in view? Asked again after every frame until it is: that
  /// follows a scroll as well as steps folding above, and schedules no frame itself.
  void _look() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (!mounted) return;
    final box = context.findRenderObject()! as RenderBox;
    final view = Scrollable.maybeOf(context, axis: Axis.vertical)?.context.findRenderObject() as RenderBox?;
    if (view != null) {
      final top = box.localToGlobal(Offset.zero, ancestor: view).dy;
      if (top > view.size.height * 2 || top + box.size.height < -view.size.height) return _look();
    }
    setState(() => _near = true);
  });

  Widget _item(BuildContext context, int index, ShelfRoom room) => KeyedSubtree(
    key: _tiles.putIfAbsent(index, GlobalKey.new),
    child: _near
        ? widget.itemBuilder(context, index, room)
        : ImageTile(name: context.l10n.chatImage, image: null, room: room, natural: widget.sizeOf(index)),
  );

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(ImageShelf oldWidget) {
    super.didUpdateWidget(oldWidget);
    // A run still taking screenshots: the newest stays in sight, unless the person went back.
    if (widget.count <= oldWidget.count || !_scroll.hasClients || _scroll.position.extentAfter > 1) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scroll.hasClients) _glide(_scroll.position.maxScrollExtent);
    });
  }

  void _glide(double to) {
    final position = _scroll.position;
    final target = to.clamp(position.minScrollExtent, position.maxScrollExtent);
    final duration = AppMotion.of(context, AppMotion.standard);
    if (duration == Duration.zero) return position.jumpTo(target);
    position.animateTo(target, duration: duration, curve: AppMotion.glide);
  }

  /// Brings picture [index] into the middle, for the viewer to close into.
  void reveal(int index) {
    final room = _room;
    if (room == null || !_scroll.hasClients) return;
    var start = 0.0;
    for (var i = 0; i < index; i++) {
      start += shelfBox(widget.sizeOf(i), room).width + ImageShelf.gap;
    }
    final position = _scroll.position;
    final middle = start + shelfBox(widget.sizeOf(index), room).width / 2 - position.viewportDimension / 2;
    position.jumpTo(middle.clamp(position.minScrollExtent, position.maxScrollExtent));
    // Exactly, once it is laid out: the sizes before it may have been guesses.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final tile = _tiles[index]?.currentContext?.findRenderObject();
      if (mounted && tile != null) position.ensureVisible(tile, alignment: 0.5);
    });
  }

  Widget _arrow({required bool start}) => ListenableBuilder(
    listenable: _scroll,
    builder: (context, _) {
      final position = _scroll.hasClients && _scroll.position.haveDimensions ? _scroll.position : null;
      final more = position != null && (start ? position.extentBefore : position.extentAfter) > 1;
      final shown = _hovered && more;
      return Align(
        alignment: start ? Alignment.centerLeft : Alignment.centerRight,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: IgnorePointer(
            ignoring: !shown,
            child: AnimatedOpacity(
              opacity: shown ? 1 : 0,
              duration: AppMotion.of(context, AppMotion.quick),
              child: GlassIconButton(
                size: 36,
                iconSize: 18,
                grouped: false,
                icon: start ? AppIcons.pagePrevious : AppIcons.pageNext,
                tooltip: start ? context.l10n.chatImagePrevious : context.l10n.chatImageNext,
                onPressed: () => _glide(position!.pixels + (start ? -0.8 : 0.8) * position.viewportDimension),
              ),
            ),
          ),
        ),
      );
    },
  );

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final width = constraints.maxWidth;
      if (widget.count == 1) {
        final ShelfRoom room = (
          width: width,
          height: widget.compact ? ImageShelf.rowHeight(context) : ImageShelf.singleHeight(context),
          row: false,
        );
        return Align(alignment: AlignmentDirectional.centerStart, heightFactor: 1, child: _item(context, 0, room));
      }
      final height = ImageShelf.rowHeight(context);
      // A little short of the width: the next picture's edge says there is more.
      final room = _room = (width: math.max(width - 32, 120.0), height: height, row: true);
      Widget list = HorizontalEdgeFade(
        child: ScrollConfiguration(
          behavior: ScrollConfiguration.of(context)
              .copyWith(dragDevices: PointerDeviceKind.values.toSet(), scrollbars: false),
          child: ListView.separated(
            controller: _scroll,
            scrollDirection: Axis.horizontal,
            padding: EdgeInsets.zero,
            itemCount: widget.count,
            separatorBuilder: (_, _) => const SizedBox(width: ImageShelf.gap),
            itemBuilder: (context, index) => _item(context, index, room),
          ),
        ),
      );
      if (isDesktop) {
        list = MouseRegion(
          onEnter: (_) => setState(() => _hovered = true),
          onExit: (_) => setState(() => _hovered = false),
          child: Stack(fit: StackFit.expand, children: [list, _arrow(start: true), _arrow(start: false)]),
        );
      }
      return SizedBox(height: height, child: list);
    },
  );
}

/// The box a picture of [natural] size gets in [room]; a 4:3 one while it is unknown.
Size shelfBox(Size? natural, ShelfRoom room) {
  final known = natural != null && natural.width > 0 && natural.height > 0;
  final aspect = known ? natural.width / natural.height : 4 / 3;
  if (room.row) return Size((room.height * aspect).clamp(56.0, room.width), room.height);
  if (!known) return Size(math.min(room.width, 186), 140);
  final scale = math.min(1.0, math.min(room.width / natural.width, room.height / natural.height));
  return Size(
    (natural.width * scale).clamp(48.0, math.max(48.0, room.width)),
    (natural.height * scale).clamp(48.0, room.height),
  );
}

/// [image] decoded about as large as [room] shows it. On a 1x screen twice that: the small
/// print of a screenshot breaks up when the decoder itself shrinks it all the way.
ImageProvider shelfImage(ImageProvider image, ShelfRoom room, double dpr) {
  final scale = math.max(dpr, 2);
  return ResizeImage(
    image,
    width: (room.width * scale).ceil().clamp(1, 2048),
    height: (room.height * scale).ceil().clamp(1, 2048),
    policy: ResizeImagePolicy.fit,
  );
}

/// One picture of a shelf: never cropped, on the code wells' tone.
class ImageTile extends StatelessWidget {
  const ImageTile({
    super.key,
    required this.name,
    required this.image,
    required this.room,
    this.natural,
    this.heroTag,
    this.placeholder,
    this.onSize,
    this.onTap,
    this.onLongPress,
  });

  final String name;
  final ImageProvider? image;
  final ShelfRoom room;
  final Size? natural;
  final Object? heroTag;

  /// In place of the picture glyph when no [image] is coming, or it can't be decoded.
  final Widget? placeholder;

  /// Told the picture's shape once it is decoded.
  final ValueChanged<Size>? onSize;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final dsh = DshColors.of(context);
    final hasWallpaper = DshSurfaces.maybeOf(context)?.hasWallpaper ?? false;
    final box = shelfBox(natural, room);
    final glyph = Icon(AppIcons.image, size: 24, color: dsh.textTertiary);
    Widget blank(Widget child) => SizedBox.fromSize(
      size: box,
      child: Center(child: child),
    );
    Widget picture;
    if (image case final image?) {
      final shown = shelfImage(image, room, MediaQuery.devicePixelRatioOf(context));
      picture = Image(
        image: shown,
        fit: BoxFit.contain,
        gaplessPlayback: true,
        errorBuilder: (_, _, _) => blank(placeholder ?? glyph),
        frameBuilder: (_, child, frame, synchronous) {
          if (frame == null && !synchronous) return blank(glyph);
          if (onSize case final tell?) {
            if (standingSize(shown) case final size?) tell(size);
          }
          return child;
        },
      );
      picture = natural == null
          ? ConstrainedBox(
              constraints: BoxConstraints(minWidth: 48, minHeight: 48, maxWidth: room.width, maxHeight: room.height),
              child: picture,
            )
          : SizedBox.fromSize(size: box, child: picture);
    } else {
      picture = blank(placeholder ?? glyph);
    }
    picture = Squircle.clip(radius: AppShape.md, child: picture);
    if (image != null) picture = PictureSpot(tag: heroTag, child: picture);
    return Semantics(
      image: true,
      button: onTap != null,
      label: name,
      excludeSemantics: placeholder == null,
      onTap: onTap,
      onLongPress: onLongPress,
      child: MouseRegion(
        cursor: onTap == null ? MouseCursor.defer : SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          onLongPress: onLongPress,
          child: DecoratedBox(
            decoration: ShapeDecoration(
              color: hasWallpaper ? dsh.codeWellHeader.withValues(alpha: 0.72) : dsh.codeWellHeader,
              shape: Squircle.border(AppShape.md),
            ),
            child: DecoratedBox(
              position: DecorationPosition.foreground,
              decoration: ShapeDecoration(
                shape: AppShape.outlined(
                  hasWallpaper ? dsh.codeWellBorder.withValues(alpha: 0.55) : dsh.codeWellBorder,
                  radius: AppShape.md,
                  width: 0.5,
                ),
              ),
              child: picture,
            ),
          ),
        ),
      ),
    );
  }
}
