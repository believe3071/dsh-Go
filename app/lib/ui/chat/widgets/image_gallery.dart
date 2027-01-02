import 'dart:math' as math;
import 'dart:ui' show lerpDouble;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../desktop/platform.dart';
import '../../../feel/feel.dart';
import '../../../l10n/l10n.dart';
import '../../shell/page_frame.dart' show GlassIconButton;
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';

/// A full-resolution picture, optionally read only when its page is built.
@immutable
class ViewerImage {
  const ViewerImage({
    required this.name,
    required ImageProvider this.image,
    this.heroTag,
    this.caption,
    this.preview,
    this.size,
  }) : load = null,
       onRetry = null;

  const ViewerImage.lazy({
    required this.name,
    required Future<ImageProvider> Function() this.load,
    this.heroTag,
    this.onRetry,
    this.caption,
    this.preview,
    this.size,
  }) : image = null;

  final String name;
  final ImageProvider? image;
  final Future<ImageProvider> Function()? load;

  /// Discard a source's cached failure on explicit retry, before the next load.
  final VoidCallback? onRetry;
  final Object? heroTag;

  /// Where it comes from: the step that made it.
  final String? caption;

  /// The smaller copy already on screen, drawn until the original is decoded.
  final ImageProvider? preview;

  /// Natural size in pixels, when known: [preview] then stands exactly where the original will.
  final Size? size;
}

/// Turns the pages of an [ImagePager] from outside it (a filmstrip).
class ImagePagerController {
  _ImagePagerState? _pager;

  void show(int index) => _pager?._show(index);
}

/// A gallery's gesture layer. Each page starts fitted; enlarged pictures pan
/// instead of turning pages. The caller owns loading, errors and the chrome.
///
/// A computer turns pages with the arrow keys, a mouse drag, a touchpad swipe or the
/// keys at the sides, zooms with the wheel, a pinch or + / − / 0, and leaves with Esc.
class ImagePager extends StatefulWidget {
  const ImagePager({
    super.key,
    required this.itemCount,
    required this.itemBuilder,
    this.controller,
    this.initialPage = 0,
    this.onPageChanged,
    this.onTap,
    this.onLongPress,
    this.onZoomChanged,
    this.tapWhenZoomed = false,
    this.preload = false,
    this.sideKeys = true,
    this.onPull,
    this.onDismiss,
  }) : assert(itemCount > 0);

  final int itemCount;
  final ImagePagerController? controller;
  final int initialPage;
  final IndexedWidgetBuilder itemBuilder;
  final ValueChanged<int>? onPageChanged;
  final VoidCallback? onTap;
  final ValueChanged<int>? onLongPress;
  final ValueChanged<bool>? onZoomChanged;
  final bool tapWhenZoomed;

  /// Builds the pages on both sides ahead of the turn.
  final bool preload;

  /// Previous / next at the sides of a computer's window.
  final bool sideKeys;

  /// How far (0–1) a finger has pulled the fitted picture up or down.
  final ValueChanged<double>? onPull;

  /// Let go far enough out. Null: a vertical drag does nothing.
  final VoidCallback? onDismiss;

  @override
  State<ImagePager> createState() => _ImagePagerState();
}

class _ImagePagerState extends State<ImagePager> with SingleTickerProviderStateMixin {
  late int _index = widget.initialPage.clamp(0, widget.itemCount - 1);
  late final _pages = PageController(initialPage: _index);
  final _zooms = <int, GlobalKey<_ZoomableImageState>>{};
  bool _zoomed = false;

  /// Where a turn in flight is going, so quick presses add up.
  int? _target;

  double _pull = 0;
  double _pullFrom = 0;
  late final AnimationController _pullBack;

  @override
  void initState() {
    super.initState();
    _pullBack = AnimationController(vsync: this)
      ..addListener(() => _pullTo(_pullFrom * (1 - AppMotion.glide.transform(_pullBack.value))));
    widget.controller?._pager = this;
  }

  @override
  void didUpdateWidget(ImagePager old) {
    super.didUpdateWidget(old);
    widget.controller?._pager = this;
  }

  @override
  void dispose() {
    if (widget.controller?._pager == this) widget.controller!._pager = null;
    _pullBack.dispose();
    _pages.dispose();
    super.dispose();
  }

  double get _pulled => (_pull.abs() / 320).clamp(0.0, 1.0);

  void _pullTo(double value) {
    setState(() => _pull = value);
    widget.onPull?.call(_pulled);
  }

  void _letGo([double velocity = 0]) {
    if (_pull.abs() > 110 || (velocity.abs() > 700 && velocity * _pull > 0)) return widget.onDismiss!();
    _pullFrom = _pull;
    final duration = AppMotion.of(context, AppMotion.standard);
    if (duration == Duration.zero) return _pullTo(0);
    _pullBack
      ..duration = duration
      ..forward(from: 0);
  }

  void _step(int by) => _show((_target ?? _index) + by);

  Future<void> _show(int index) async {
    if (index < 0 || index >= widget.itemCount || index == (_target ?? _index)) return;
    final duration = AppMotion.of(context, AppMotion.standard);
    if (duration == Duration.zero || (index - _index).abs() > 2) {
      _target = null;
      return _pages.jumpToPage(index);
    }
    _target = index;
    await _pages.animateToPage(index, duration: duration, curve: AppMotion.glide);
    if (_target == index) _target = null;
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    final keyboard = HardwareKeyboard.instance;
    if (event is KeyUpEvent || keyboard.isMetaPressed || keyboard.isControlPressed || keyboard.isAltPressed) {
      return KeyEventResult.ignored;
    }
    final zoom = _zooms[_index]?.currentState;
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowLeft:
        _step(-1);
      case LogicalKeyboardKey.arrowRight:
        _step(1);
      case LogicalKeyboardKey.home:
        _show(0);
      case LogicalKeyboardKey.end:
        _show(widget.itemCount - 1);
      case LogicalKeyboardKey.equal || LogicalKeyboardKey.add || LogicalKeyboardKey.numpadAdd:
        zoom?._zoomCentre(1.4);
      case LogicalKeyboardKey.minus || LogicalKeyboardKey.numpadSubtract:
        zoom?._zoomCentre(1 / 1.4);
      case LogicalKeyboardKey.digit0 || LogicalKeyboardKey.numpad0:
        zoom?._zoomCentre(0);
      case LogicalKeyboardKey.escape when event is KeyDownEvent:
        Navigator.of(context).maybePop();
      default:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    Widget pages = ScrollConfiguration(
      behavior: ScrollConfiguration.of(context)
          .copyWith(dragDevices: PointerDeviceKind.values.toSet(), scrollbars: false),
      child: PageView.builder(
        controller: _pages,
        physics: _zoomed ? const NeverScrollableScrollPhysics() : const PageScrollPhysics(),
        allowImplicitScrolling: widget.preload,
        itemCount: widget.itemCount,
        onPageChanged: (index) {
          Feel.tick();
          if (_zoomed) widget.onZoomChanged?.call(false);
          setState(() {
            _index = index;
            _zoomed = false;
          });
          widget.onPageChanged?.call(index);
        },
        itemBuilder: (context, index) => ZoomableImage(
          key: _zooms.putIfAbsent(index, GlobalKey.new),
          active: index == _index,
          onTap: widget.onTap,
          tapWhenZoomed: widget.tapWhenZoomed,
          onLongPress: widget.onLongPress == null ? null : () => widget.onLongPress!(index),
          onZoomChanged: (zoomed) {
            if (index != _index || zoomed == _zoomed) return;
            setState(() => _zoomed = zoomed);
            widget.onZoomChanged?.call(zoomed);
          },
          child: widget.itemBuilder(context, index),
        ),
      ),
    );
    if (widget.onDismiss != null) {
      pages = GestureDetector(
        supportedDevices: const {PointerDeviceKind.touch, PointerDeviceKind.stylus},
        onVerticalDragStart: _zoomed ? null : (_) => _pullBack.stop(),
        onVerticalDragUpdate: _zoomed ? null : (details) => _pullTo(_pull + details.primaryDelta!),
        onVerticalDragEnd: _zoomed ? null : (details) => _letGo(details.primaryVelocity!),
        onVerticalDragCancel: _zoomed ? null : () => _pull == 0 ? null : _letGo(),
        child: Transform(
          alignment: Alignment.center,
          transform: Matrix4.identity()
            ..translateByDouble(0, _pull, 0, 1)
            ..scaleByDouble(1 - 0.2 * _pulled, 1 - 0.2 * _pulled, 1, 1),
          child: pages,
        ),
      );
    }
    if (isDesktop && widget.itemCount > 1) {
      pages = Stack(
        fit: StackFit.expand,
        children: [
          pages,
          _SideKey(start: true, shown: widget.sideKeys && _index > 0, onPressed: () => _step(-1)),
          _SideKey(start: false, shown: widget.sideKeys && _index < widget.itemCount - 1, onPressed: () => _step(1)),
        ],
      );
    }
    return Focus(autofocus: true, onKeyEvent: _key, child: pages);
  }
}

class _SideKey extends StatelessWidget {
  const _SideKey({required this.start, required this.shown, required this.onPressed});

  final bool start;
  final bool shown;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => Align(
    alignment: start ? Alignment.centerLeft : Alignment.centerRight,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: IgnorePointer(
        ignoring: !shown,
        child: AnimatedOpacity(
          opacity: shown ? 1 : 0,
          duration: AppMotion.of(context, AppMotion.quick),
          child: Theme(
            data: darkThemeOf(context),
            child: GlassIconButton(
              icon: start ? AppIcons.pagePrevious : AppIcons.pageNext,
              tooltip: start ? context.l10n.chatImagePrevious : context.l10n.chatImageNext,
              grouped: false,
              onPressed: onPressed,
            ),
          ),
        ),
      ),
    ),
  );
}

/// Pinch or wheel to 8x, double-tap around the touched point to 2.5x and back.
/// The transform is bounded by the viewport, including while pinching back.
class ZoomableImage extends StatefulWidget {
  const ZoomableImage({
    super.key,
    required this.child,
    this.active = true,
    this.onTap,
    this.onLongPress,
    this.onZoomChanged,
    this.tapWhenZoomed = false,
  });

  static const maxScale = 8.0;
  static const doubleTapScale = 2.5;

  final Widget child;

  /// A page turned away from goes back to fitted.
  final bool active;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final ValueChanged<bool>? onZoomChanged;
  final bool tapWhenZoomed;

  @override
  State<ZoomableImage> createState() => _ZoomableImageState();
}

class _ZoomableImageState extends State<ZoomableImage> with SingleTickerProviderStateMixin {
  double _scale = 1;
  Offset _offset = Offset.zero;
  double _startScale = 1;
  Offset _sceneFocalPoint = Offset.zero;
  Offset _doubleTap = Offset.zero;
  Size _size = Size.zero;

  late final AnimationController _glide;
  ({double scale, Offset offset}) _from = (scale: 1, offset: Offset.zero);
  ({double scale, Offset offset}) _to = (scale: 1, offset: Offset.zero);
  Curve _curve = AppMotion.glide;

  bool get _zoomed => _scale > 1.01;

  @override
  void initState() {
    super.initState();
    _glide = AnimationController(vsync: this)..addListener(_onGlide);
  }

  @override
  void didUpdateWidget(ZoomableImage old) {
    super.didUpdateWidget(old);
    if (old.active && !widget.active) {
      _glide.stop();
      _scale = 1;
      _offset = Offset.zero;
    }
  }

  @override
  void dispose() {
    _glide.dispose();
    super.dispose();
  }

  Offset _bounded(Offset offset, double scale) =>
      Offset(offset.dx.clamp(-_size.width * (scale - 1), 0.0), offset.dy.clamp(-_size.height * (scale - 1), 0.0));

  void _setTransform(double scale, Offset offset) {
    final wasZoomed = _zoomed;
    setState(() {
      _scale = scale;
      _offset = _bounded(offset, scale);
    });
    if (_zoomed != wasZoomed) widget.onZoomChanged?.call(_zoomed);
  }

  void _glideTo(double scale, Offset offset, {Curve curve = AppMotion.glide}) {
    final duration = AppMotion.of(context, AppMotion.standard);
    if (duration == Duration.zero) return _setTransform(scale, offset);
    _from = (scale: _scale, offset: _offset);
    _to = (scale: scale, offset: _bounded(offset, scale));
    _curve = curve;
    _glide
      ..duration = duration
      ..forward(from: 0);
  }

  void _onGlide() {
    final t = _curve.transform(_glide.value);
    _setTransform(lerpDouble(_from.scale, _to.scale, t)!, Offset.lerp(_from.offset, _to.offset, t)!);
  }

  void _start(ScaleStartDetails details) {
    _glide.stop();
    _startScale = _scale;
    _sceneFocalPoint = (details.localFocalPoint - _offset) / _scale;
  }

  void _update(ScaleUpdateDetails details) {
    final scale = (_startScale * details.scale).clamp(1.0, ZoomableImage.maxScale);
    _setTransform(scale, details.localFocalPoint - _sceneFocalPoint * scale);
  }

  void _end(ScaleEndDetails details) {
    final velocity = details.velocity.pixelsPerSecond;
    if (_zoomed && velocity.distance > 200) _glideTo(_scale, _offset + velocity * 0.16, curve: Curves.decelerate);
  }

  void _toggleZoom() {
    final scale = _zoomed ? 1.0 : ZoomableImage.doubleTapScale;
    _glideTo(scale, _zoomed ? Offset.zero : _doubleTap * (1 - scale));
  }

  /// [factor] times larger around [at]; the whole picture again below 1.
  ({double scale, Offset offset}) _zoomedBy(double factor, Offset at) {
    final scale = (_scale * factor).clamp(1.0, ZoomableImage.maxScale);
    return (scale: scale, offset: at - (at - _offset) / _scale * scale);
  }

  void _zoomCentre(double factor) {
    final next = _zoomedBy(factor, _size.center(Offset.zero));
    _glideTo(next.scale, next.offset);
  }

  void _wheel(PointerSignalEvent event) {
    if (event is! PointerScrollEvent || event.scrollDelta.dy.abs() <= event.scrollDelta.dx.abs()) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      _glide.stop();
      final next = _zoomedBy(math.exp(-event.scrollDelta.dy / 320), event.localPosition);
      _setTransform(next.scale, next.offset);
    });
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      _size = constraints.biggest;
      // Rotation/resizing must not leave the picture outside the new viewport.
      _offset = _bounded(_offset, _scale);
      return Listener(
        onPointerSignal: _wheel,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _zoomed && !widget.tapWhenZoomed ? null : widget.onTap,
          onLongPress: widget.onLongPress,
          onDoubleTapDown: (details) => _doubleTap = details.localPosition,
          onDoubleTap: _toggleZoom,
          child: RawGestureDetector(
            behavior: HitTestBehavior.opaque,
            gestures: {
              _ImageScaleGestureRecognizer: GestureRecognizerFactoryWithHandlers<_ImageScaleGestureRecognizer>(
                () => _ImageScaleGestureRecognizer(debugOwner: this),
                (recognizer) {
                  recognizer
                    ..canPan = (() => _zoomed)
                    ..onStart = _start
                    ..onUpdate = _update
                    ..onEnd = _end;
                },
              ),
            },
            child: ClipRect(
              child: Transform(
                alignment: Alignment.topLeft,
                transform: Matrix4.identity()
                  ..translateByDouble(_offset.dx, _offset.dy, 0, 1)
                  ..scaleByDouble(_scale, _scale, 1, 1),
                child: SizedBox.expand(child: widget.child),
              ),
            ),
          ),
        ),
      );
    },
  );
}

/// Unlike a normal scale recognizer, a fitted image does not claim a one-finger
/// drag before PageView can see it. Two fingers claim both arenas immediately,
/// so a pinch cannot accidentally start a page turn.
///
/// A touchpad always counts as two pointers: there only a real change of scale is a
/// pinch, and a sideways swipe is left to the pages.
class _ImageScaleGestureRecognizer extends ScaleGestureRecognizer {
  _ImageScaleGestureRecognizer({super.debugOwner});

  bool Function() canPan = () => false;
  int _touchpads = 0;
  bool _pinching = false;

  int get _fingers => pointerCount - 2 * _touchpads;

  @override
  void resolve(GestureDisposition disposition) {
    if (disposition == GestureDisposition.accepted && _fingers < 2 && !_pinching && !canPan()) return;
    super.resolve(disposition);
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event is PointerPanZoomStartEvent) _touchpads++;
    if (event is PointerPanZoomUpdateEvent && (event.scale - 1).abs() > 0.03) _pinching = true;
    super.handleEvent(event);
    if (event is PointerDownEvent && _fingers > 1) resolve(GestureDisposition.accepted);
  }

  @override
  void didStopTrackingLastPointer(int pointer) {
    _touchpads = 0;
    _pinching = false;
    super.didStopTrackingLastPointer(pointer);
  }
}
