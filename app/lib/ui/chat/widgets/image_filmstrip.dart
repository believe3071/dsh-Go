import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../../../desktop/platform.dart';
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';

/// The viewer's pictures in small along the bottom; the one shown is ringed and kept centred.
class ImageFilmstrip extends StatefulWidget {
  const ImageFilmstrip({
    super.key,
    required this.count,
    required this.index,
    required this.onSelect,
    required this.itemBuilder,
  });

  final int count;
  final int index;
  final ValueChanged<int> onSelect;
  final IndexedWidgetBuilder itemBuilder;

  static double get height => isDesktop ? 60 : 48;

  /// A picture filling its frame; [image] null while there is none.
  static Widget picture(BuildContext context, ImageProvider? image) {
    const blank = Center(child: Icon(AppIcons.image, size: 18, color: Colors.white38));
    if (image == null) return blank;
    // Twice the frame: a wide picture is cut to a square.
    final side = (height * 2 * math.max(MediaQuery.devicePixelRatioOf(context), 2)).ceil();
    return Image(
      image: ResizeImage(image, width: side, height: side, policy: ResizeImagePolicy.fit),
      fit: BoxFit.cover,
      gaplessPlayback: true,
      errorBuilder: (_, _, _) => blank,
    );
  }

  @override
  State<ImageFilmstrip> createState() => _ImageFilmstripState();
}

class _ImageFilmstripState extends State<ImageFilmstrip> {
  static const _gap = 6.0;
  static const _side = 12.0;

  ScrollController? _scroll;
  double _width = 0;

  double get _extent => ImageFilmstrip.height + _gap;

  double _centred(int index) {
    final longest = math.max(0.0, widget.count * _extent + 2 * _side - _width);
    return (_side + (index + 0.5) * _extent - _width / 2).clamp(0.0, longest);
  }

  @override
  void didUpdateWidget(ImageFilmstrip old) {
    super.didUpdateWidget(old);
    final scroll = _scroll;
    if (old.index == widget.index || scroll == null || !scroll.hasClients) return;
    final duration = AppMotion.of(context, AppMotion.standard);
    if (duration == Duration.zero) return scroll.jumpTo(_centred(widget.index));
    scroll.animateTo(_centred(widget.index), duration: duration, curve: AppMotion.glide);
  }

  @override
  void dispose() {
    _scroll?.dispose();
    super.dispose();
  }

  Widget _frame(BuildContext context, int index) {
    final selected = index == widget.index;
    final duration = AppMotion.of(context, AppMotion.quick);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: _gap / 2),
      child: Semantics(
        button: true,
        selected: selected,
        label: '${index + 1} / ${widget.count}',
        excludeSemantics: true,
        onTap: () => widget.onSelect(index),
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            onTap: () => widget.onSelect(index),
            child: AnimatedOpacity(
              opacity: selected ? 1 : 0.5,
              duration: duration,
              child: AnimatedContainer(
                duration: duration,
                foregroundDecoration: ShapeDecoration(
                  shape: AppShape.outlined(
                    selected ? Colors.white : Colors.white24,
                    radius: AppShape.sm,
                    width: selected ? 2 : 0.5,
                  ),
                ),
                decoration: ShapeDecoration(color: Colors.white10, shape: Squircle.border(AppShape.sm)),
                child: Squircle.clip(
                  radius: AppShape.sm,
                  child: SizedBox.expand(child: widget.itemBuilder(context, index)),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => SizedBox(
    height: ImageFilmstrip.height,
    child: LayoutBuilder(
      builder: (context, constraints) {
        if (_scroll != null && constraints.maxWidth != _width) {
          // The window was resized: the picture on screen stays in the middle.
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && _scroll!.hasClients) _scroll!.jumpTo(_centred(widget.index));
          });
        }
        _width = constraints.maxWidth;
        final scroll = _scroll ??= ScrollController(initialScrollOffset: _centred(widget.index));
        final spare = math.max(_side, (_width - widget.count * _extent) / 2);
        return ScrollConfiguration(
          behavior: ScrollConfiguration.of(context)
              .copyWith(dragDevices: PointerDeviceKind.values.toSet(), scrollbars: false),
          child: ListView.builder(
            controller: scroll,
            scrollDirection: Axis.horizontal,
            padding: EdgeInsets.symmetric(horizontal: spare),
            itemExtent: _extent,
            itemCount: widget.count,
            itemBuilder: _frame,
          ),
        );
      },
    ),
  );
}
