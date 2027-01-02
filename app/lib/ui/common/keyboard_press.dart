import 'package:flutter/material.dart';

/// Lets Tab and the arrows reach [child], with a ring round it, and Enter or Space press it.
/// What it does to a pointer and a screen reader stays with [child].
class KeyboardPress extends StatefulWidget {
  const KeyboardPress({super.key, required this.onPress, required this.shape, this.gap = 0, required this.child});

  /// Null: the keyboard passes it by.
  final VoidCallback? onPress;
  final OutlinedBorder shape;

  /// From the edge of [child] out to the ring; below zero it is inside.
  final double gap;
  final Widget child;

  @override
  State<KeyboardPress> createState() => _KeyboardPressState();
}

class _KeyboardPressState extends State<KeyboardPress> {
  final _node = _KeyboardNode();
  bool _focused = false;

  @override
  void dispose() {
    _node.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FocusableActionDetector(
    focusNode: _node,
    enabled: widget.onPress != null,
    onShowFocusHighlight: (value) => setState(() => _focused = value),
    actions: {ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) => widget.onPress?.call())},
    child: CustomPaint(
      foregroundPainter: _focused
          ? _Ring(
              widget.shape.copyWith(side: BorderSide(color: Theme.of(context).colorScheme.primary, width: 2)),
              widget.gap,
            )
          : null,
      child: widget.child,
    ),
  );
}

/// The "next" key of a touch keyboard goes from field to field and must not stop here.
class _KeyboardNode extends FocusNode {
  // [Focus] stores what it read while building, which would keep the answer of that moment.
  @override
  set skipTraversal(bool value) {}

  @override
  bool get skipTraversal => FocusManager.instance.highlightMode == FocusHighlightMode.touch || super.skipTraversal;
}

class _Ring extends CustomPainter {
  const _Ring(this.shape, this.gap);

  final OutlinedBorder shape;
  final double gap;

  @override
  void paint(Canvas canvas, Size size) => shape.paint(canvas, (Offset.zero & size).inflate(gap));

  @override
  bool shouldRepaint(_Ring old) => old.shape != shape || old.gap != gap;
}
