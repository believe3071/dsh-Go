// Marks drawn on a copy of a picture: pen, circle, arrow and words. They are kept in image
// pixels, so zooming or resizing the window moves nothing.

import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../desktop/platform.dart';
import '../../../l10n/l10n.dart';
import '../../../state/attachments.dart';
import '../../common/brief_notice.dart';
import '../../common/discard_guard.dart';
import '../../shell/page_frame.dart' show GlassIconButton;
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import '../../workspace/text_prompt.dart';

enum MarkTool { pen, circle, arrow, text }

@immutable
class ImageMark {
  const ImageMark(this.tool, this.color, this.points, {this.text = ''});

  final MarkTool tool;
  final Color color;

  /// The pen's path; the two ends of a circle's box or an arrow; where words start.
  final List<Offset> points;
  final String text;
}

/// Pops with the marked copy as a [DraftAttachment] once [submit] took it; null when left
/// without one. Refused, the marks stay.
class ImageMarkupPage extends StatefulWidget {
  const ImageMarkupPage({super.key, required this.source, required this.submit});

  final DraftAttachment source;
  final bool Function(DraftAttachment picture) submit;

  @override
  State<ImageMarkupPage> createState() => _ImageMarkupPageState();
}

class _ImageMarkupPageState extends State<ImageMarkupPage> {
  static const _colors = [Color(0xFFFF2424), Color(0xFFFFB800), Color(0xFF18B566), Color(0xFF2F7BFF)];
  static const _maxZoom = 8.0;

  ui.Image? _picture;
  bool _failed = false;
  bool _busy = false;

  MarkTool _tool = MarkTool.pen;
  Color _color = _colors.first;
  final _marks = ValueNotifier<List<ImageMark>>(const []);
  final _undone = <ImageMark>[];
  ImageMark? _drawing;

  /// 1 is the whole picture; [_offset] is its top-left corner in the canvas.
  double _zoom = 1;
  Offset _offset = Offset.zero;
  Size _canvas = Size.zero;

  /// Fingers down. A second one turns the stroke begun by the first into a zoom.
  final _fingers = <int, Offset>{};
  bool _moving = false;
  double _panZoomScale = 1;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _picture?.dispose();
    _marks.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    ui.Codec? codec;
    try {
      codec = await ui.instantiateImageCodecWithSize(
        await ui.ImmutableBuffer.fromUint8List(widget.source.bytes),
        getTargetSize: (w, h) {
          final scale = math.min(1.0, DeviceAttachmentPicker.maxSide / math.max(w, h));
          return ui.TargetImageSize(width: math.max(1, (w * scale).round()), height: math.max(1, (h * scale).round()));
        },
      );
      final picture = (await codec.getNextFrame()).image;
      if (!mounted) return picture.dispose();
      setState(() => _picture = picture);
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    } finally {
      codec?.dispose();
    }
  }

  /// The app's own font, so words come out as typed in every script.
  TextStyle get _words => Theme.of(context).textTheme.titleMedium!;

  Size get _image => Size(_picture!.width.toDouble(), _picture!.height.toDouble());

  /// Screen points per image pixel.
  double get _scale => math.min(_canvas.width / _image.width, _canvas.height / _image.height) * _zoom;

  Offset _toImage(Offset at) {
    final point = (at - _offset) / _scale;
    return Offset(point.dx.clamp(0, _image.width), point.dy.clamp(0, _image.height));
  }

  /// Centred while smaller than the canvas, otherwise covering it.
  Offset _bounded(Offset offset) {
    double axis(double at, double room, double size) => size <= room ? (room - size) / 2 : at.clamp(room - size, 0.0);
    final drawn = _image * _scale;
    return Offset(axis(offset.dx, _canvas.width, drawn.width), axis(offset.dy, _canvas.height, drawn.height));
  }

  void _zoomBy(double factor, Offset at, [Offset move = Offset.zero]) => setState(() {
    final before = _scale;
    _zoom = (_zoom * factor).clamp(1.0, _maxZoom);
    _offset = _bounded(at + move - (at - _offset) / before * _scale);
  });

  void _add(ImageMark mark) {
    _undone.clear();
    setState(() => _marks.value = [..._marks.value, mark]);
  }

  void _undo() {
    if (_marks.value.isEmpty) return;
    _undone.add(_marks.value.last);
    setState(() => _marks.value = _marks.value.sublist(0, _marks.value.length - 1));
  }

  void _redo() {
    if (_undone.isEmpty) return;
    final mark = _undone.removeLast();
    setState(() => _marks.value = [..._marks.value, mark]);
  }

  void _down(PointerDownEvent event) {
    if (event.kind == PointerDeviceKind.mouse && event.buttons != kPrimaryButton) return;
    _fingers[event.pointer] = event.localPosition;
    if (_fingers.length > 1) {
      _moving = true;
      setState(() => _drawing = null);
    } else if (!_moving) {
      final at = _toImage(event.localPosition);
      setState(() => _drawing = ImageMark(_tool, _color, [at, if (_tool != MarkTool.pen) at]));
    }
  }

  void _move(PointerMoveEvent event) {
    if (!_fingers.containsKey(event.pointer)) return;
    final before = [..._fingers.values];
    _fingers[event.pointer] = event.localPosition;
    if (_moving) {
      if (before.length < 2) return;
      final now = [..._fingers.values];
      final was = (before[0] + before[1]) / 2;
      _zoomBy(
        (now[0] - now[1]).distance / math.max(1, (before[0] - before[1]).distance),
        was,
        (now[0] + now[1]) / 2 - was,
      );
      return;
    }
    final drawing = _drawing;
    if (drawing == null) return;
    final at = _toImage(event.localPosition);
    setState(
      () => _drawing = ImageMark(drawing.tool, drawing.color, [
        if (drawing.tool == MarkTool.pen) ...drawing.points else drawing.points.first,
        at,
      ]),
    );
  }

  Future<void> _up(PointerEvent event) async {
    if (_fingers.remove(event.pointer) == null) return;
    final drawing = _drawing;
    if (_moving) {
      if (_fingers.isEmpty) _moving = false;
      return;
    }
    setState(() => _drawing = null);
    if (drawing == null || event is PointerCancelEvent) return;
    if (drawing.tool == MarkTool.text) {
      final text = await showTextPrompt(
        context,
        title: context.l10n.chatImageMarkText,
        confirm: context.l10n.commonDone,
        maxLength: 80,
      );
      if (!mounted || text == null || text.isEmpty) return;
      return _add(ImageMark(MarkTool.text, drawing.color, [drawing.points.last], text: text));
    }
    // A stray tap leaves no speck behind.
    final start = drawing.points.first;
    if (drawing.points.every((point) => (point - start).distance * _scale < 4)) return;
    _add(drawing);
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      Navigator.of(context).maybePop();
      return KeyEventResult.handled;
    }
    final keyboard = HardwareKeyboard.instance;
    final command = desktopUsesMeta ? keyboard.isMetaPressed : keyboard.isControlPressed;
    if (!command || event.logicalKey != LogicalKeyboardKey.keyZ) return KeyEventResult.ignored;
    keyboard.isShiftPressed ? _redo() : _undo();
    return KeyEventResult.handled;
  }

  void _submit(DraftAttachment picture) {
    if (widget.submit(picture)) Navigator.pop(context, picture);
  }

  Future<void> _done() async {
    if (_marks.value.isEmpty) return _submit(widget.source);
    setState(() => _busy = true);
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder)..drawImage(_picture!, Offset.zero, Paint());
    for (final mark in _marks.value) {
      paintImageMark(canvas, mark, _image, _words);
    }
    final drawing = recorder.endRecording();
    ui.Image? marked;
    try {
      marked = await drawing.toImage(_picture!.width, _picture!.height);
      final png = await marked.toByteData(format: ui.ImageByteFormat.png);
      if (!mounted || ModalRoute.isCurrentOf(context) != true) return;
      if (png == null) throw StateError('PNG');
      final name = widget.source.name;
      final dot = name.lastIndexOf('.');
      _submit(DraftAttachment.sniff('${dot > 0 ? name.substring(0, dot) : name}.png', png.buffer.asUint8List()));
    } catch (_) {
      if (mounted) showBriefNotice(context, context.l10n.commonSaveFailedRetry);
    } finally {
      marked?.dispose();
      drawing.dispose();
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _canvasOf(ui.Image picture) => LayoutBuilder(
    builder: (context, constraints) {
      _canvas = constraints.biggest;
      _offset = _bounded(_offset);
      return MouseRegion(
        cursor: _tool == MarkTool.text ? SystemMouseCursors.text : SystemMouseCursors.precise,
        child: Listener(
          key: const ValueKey('image-markup'),
          behavior: HitTestBehavior.opaque,
          onPointerDown: _down,
          onPointerMove: _move,
          onPointerUp: _up,
          onPointerCancel: _up,
          onPointerPanZoomStart: (_) => _panZoomScale = 1,
          onPointerPanZoomUpdate: (event) {
            _zoomBy(event.scale / _panZoomScale, event.localPosition, event.localPanDelta);
            _panZoomScale = event.scale;
          },
          onPointerSignal: (event) {
            if (event is PointerScrollEvent) {
              _zoomBy(math.exp(-event.scrollDelta.dy / 320), event.localPosition);
            }
          },
          child: ClipRect(
            child: CustomPaint(
              size: Size.infinite,
              painter: _MarkupPainter(picture, [..._marks.value, ?_drawing], _offset, _scale, _words),
            ),
          ),
        ),
      );
    },
  );

  Widget _tools(BuildContext context) {
    final l10n = context.l10n;
    final scheme = Theme.of(context).colorScheme;
    return Wrap(
      alignment: WrapAlignment.center,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 20,
      runSpacing: 4,
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final (tool, icon, label) in [
              (MarkTool.pen, AppIcons.markUp, l10n.chatImageMarkPen),
              (MarkTool.circle, AppIcons.markCircle, l10n.chatImageMarkCircle),
              (MarkTool.arrow, AppIcons.markArrow, l10n.chatImageMarkArrow),
              (MarkTool.text, AppIcons.markText, l10n.chatImageMarkText),
            ])
              IconButton(
                tooltip: label,
                isSelected: tool == _tool,
                style: IconButton.styleFrom(
                  backgroundColor: tool == _tool ? scheme.onSurface.withValues(alpha: 0.16) : null,
                  foregroundColor: scheme.onSurface,
                ),
                onPressed: () => setState(() => _tool = tool),
                icon: Icon(icon, size: 22),
              ),
          ],
        ),
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final (index, color) in _colors.indexed)
              Semantics(
                button: true,
                selected: color == _color,
                label: '${l10n.chatImageMarkColor} ${index + 1}',
                child: GestureDetector(
                  key: ValueKey('image-markup-color-$index'),
                  behavior: HitTestBehavior.opaque,
                  onTap: () => setState(() => _color = color),
                  child: SizedBox.square(
                    dimension: 36,
                    child: Center(
                      child: AnimatedContainer(
                        duration: AppMotion.of(context, AppMotion.quick),
                        width: color == _color ? 26 : 18,
                        height: color == _color ? 26 : 18,
                        decoration: BoxDecoration(
                          color: color,
                          shape: BoxShape.circle,
                          border: Border.all(color: Colors.white, width: color == _color ? 2.5 : 1),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              tooltip: l10n.chatImageMarkUndo,
              onPressed: _marks.value.isEmpty ? null : _undo,
              icon: const Icon(AppIcons.markUndo, size: 22),
            ),
            IconButton(
              tooltip: l10n.chatImageMarkRedo,
              onPressed: _undone.isEmpty ? null : _redo,
              icon: const Icon(AppIcons.markRedo, size: 22),
            ),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final picture = _picture;
    return DiscardGuard(
      listenable: _marks,
      isDirty: () => _marks.value.isNotEmpty,
      child: AnnotatedRegion<SystemUiOverlayStyle>(
        value: SystemUiOverlayStyle.light,
        child: Theme(
          data: darkThemeOf(context),
          child: Builder(
            builder: (context) => Scaffold(
              backgroundColor: Colors.black,
              resizeToAvoidBottomInset: false,
              body: Focus(
                autofocus: true,
                onKeyEvent: _key,
                child: SafeArea(
                  child: Column(
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
                        child: Row(
                          children: [
                            GlassIconButton(
                              icon: AppIcons.close,
                              tooltip: l10n.commonCancel,
                              onPressed: () => Navigator.of(context).maybePop(),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                l10n.chatImageMarkUp,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.titleMedium,
                              ),
                            ),
                            const SizedBox(width: 12),
                            FilledButton(
                              style: FilledButton.styleFrom(
                                minimumSize: const Size(0, 40),
                                padding: const EdgeInsets.symmetric(horizontal: 16),
                              ),
                              onPressed: picture == null || _busy ? null : _done,
                              child: Text(l10n.chatImageMarkDone),
                            ),
                          ],
                        ),
                      ),
                      Expanded(
                        child: picture == null
                            ? Center(
                                child: _failed
                                    ? Text(l10n.chatReadImageFailed)
                                    : const CircularProgressIndicator(color: Colors.white70),
                              )
                            : AbsorbPointer(absorbing: _busy, child: _canvasOf(picture)),
                      ),
                      if (picture != null)
                        Padding(padding: const EdgeInsets.fromLTRB(12, 10, 12, 10), child: _tools(context)),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _MarkupPainter extends CustomPainter {
  const _MarkupPainter(this.picture, this.marks, this.offset, this.scale, this.words);

  final ui.Image picture;
  final List<ImageMark> marks;
  final Offset offset;
  final double scale;
  final TextStyle words;

  @override
  void paint(Canvas canvas, Size size) {
    final image = Size(picture.width.toDouble(), picture.height.toDouble());
    canvas
      ..translate(offset.dx, offset.dy)
      ..scale(scale)
      // As the copy will be cut.
      ..clipRect(Offset.zero & image)
      ..drawImage(picture, Offset.zero, Paint()..filterQuality = FilterQuality.medium);
    for (final mark in marks) {
      paintImageMark(canvas, mark, image, words);
    }
  }

  @override
  bool shouldRepaint(_MarkupPainter old) => true;
}

/// A white edge keeps each mark clear of a background in its own colour.
void paintImageMark(Canvas canvas, ImageMark mark, Size image, TextStyle style) {
  final width = math.max(2.5, image.longestSide / 240);
  if (mark.tool == MarkTool.text) {
    final at = mark.points.first;
    for (final paint in [
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = width * 1.2
        ..color = Colors.white,
      Paint()..color = mark.color,
    ]) {
      final words = TextPainter(
        textDirection: TextDirection.ltr,
        text: TextSpan(
          text: mark.text,
          style: style.copyWith(fontSize: width * 6, height: 1.25, fontWeight: FontWeight.w600, foreground: paint),
        ),
      )..layout(maxWidth: math.max(math.min(width * 24, image.width), image.width - at.dx));
      words
        ..paint(
          canvas,
          Offset(
            math.min(at.dx, math.max(0, image.width - words.width)),
            math.min(at.dy, math.max(0, image.height - words.height)),
          ),
        )
        ..dispose();
    }
    return;
  }
  final first = mark.points.first;
  final last = mark.points.last;
  final path = Path();
  switch (mark.tool) {
    case MarkTool.pen:
      path.moveTo(first.dx, first.dy);
      for (var i = 1; i < mark.points.length - 1; i++) {
        final point = mark.points[i];
        final middle = (point + mark.points[i + 1]) / 2;
        path.quadraticBezierTo(point.dx, point.dy, middle.dx, middle.dy);
      }
      path.lineTo(last.dx, last.dy);
    case MarkTool.circle:
      path.addOval(Rect.fromPoints(first, last));
    case MarkTool.arrow:
      final direction = (last - first).direction;
      final head = math.min(width * 6, (last - first).distance * 0.5);
      path
        ..moveTo(first.dx, first.dy)
        ..lineTo(last.dx, last.dy);
      for (final side in [-1, 1]) {
        final barb = last - Offset.fromDirection(direction + side * math.pi / 6, head);
        path
          ..moveTo(last.dx, last.dy)
          ..lineTo(barb.dx, barb.dy);
      }
    case MarkTool.text:
      break;
  }
  final paint = Paint()
    ..style = PaintingStyle.stroke
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round;
  canvas
    ..drawPath(
      path,
      paint
        ..color = Colors.white
        ..strokeWidth = width * 1.7,
    )
    ..drawPath(
      path,
      paint
        ..color = mark.color
        ..strokeWidth = width,
    );
}
