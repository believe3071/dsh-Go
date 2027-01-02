// A picture grows out of the place it has in the conversation and goes back into it.

import 'package:flutter/material.dart';

import '../../theme/theme.dart';

/// A picture's place in the conversation. [tag] null: it opens and closes without a flight.
class PictureSpot extends StatelessWidget {
  const PictureSpot({super.key, required this.tag, required this.child});

  final Object? tag;
  final Widget child;

  @override
  Widget build(BuildContext context) => tag == null ? child : Hero(tag: tag!, createRectTween: _straight, child: child);
}

/// The same picture full screen. The flight shows [image] itself both ways, filling a frame
/// that goes from the place's shape and corners to the whole picture's.
class PictureFlight extends StatelessWidget {
  const PictureFlight({super.key, required this.tag, required this.image, this.preview, required this.child});

  final Object? tag;
  final ImageProvider image;

  /// The copy the conversation has decoded, until [image] is.
  final ImageProvider? preview;
  final Widget child;

  @override
  Widget build(BuildContext context) => tag == null
      ? child
      : Hero(
          tag: tag!,
          createRectTween: _straight,
          flightShuttleBuilder: (_, animation, _, _, _) => AnimatedBuilder(
            animation: animation,
            builder: (_, child) => Squircle.clip(radius: AppShape.md * (1 - animation.value), child: child!),
            child: Image(
              image: image,
              fit: BoxFit.cover,
              excludeFromSemantics: true,
              frameBuilder: previewUntilDecoded(preview, fit: BoxFit.cover),
              // The original can fail on the way; the page then says so.
              errorBuilder: (_, _, _) => _copy(preview, BoxFit.cover),
            ),
          ),
          child: child,
        );
}

Tween<Rect?> _straight(Rect? begin, Rect? end) => RectTween(begin: begin, end: end);

/// Draws [preview] in an image's place until its own first frame, as large as a picture of
/// [size] gets. From then on the image's own size counts: a file may have changed since.
ImageFrameBuilder? previewUntilDecoded(ImageProvider? preview, {BoxFit fit = BoxFit.contain, Size? size}) =>
    preview == null && size == null
    ? null
    : (_, image, frame, synchronous) => synchronous || frame != null ? image : _pictureBox(size, _copy(preview, fit));

Widget _copy(ImageProvider? preview, BoxFit fit) => preview == null
    ? const SizedBox.expand()
    : Image(image: preview, fit: fit, excludeFromSemantics: true, errorBuilder: (_, _, _) => const SizedBox.shrink());

Widget _pictureBox(Size? size, Widget child) => size == null || size.isEmpty
    ? child
    : ConstrainedBox(
        constraints: BoxConstraints(maxWidth: size.width, maxHeight: size.height),
        child: AspectRatio(aspectRatio: size.aspectRatio, child: child),
      );

/// The size a picture stands at full screen, read off [shown], its decoded copy in the
/// conversation. A copy cut down to its bounds says only the shape: that one fills the window.
Size? standingSize(ImageProvider shown) {
  Size? decoded;
  final listener = ImageStreamListener((info, _) {
    decoded = Size(info.image.width.toDouble(), info.image.height.toDouble());
    info.dispose();
  }, onError: (_, _) {});
  shown.resolve(ImageConfiguration.empty)
    ..addListener(listener)
    ..removeListener(listener);
  final size = decoded;
  if (size == null || shown is! ResizeImage) return size;
  bool below(double side, int? bound) => bound == null || side < bound - 1;
  return below(size.width, shown.width) && below(size.height, shown.height) ? size : size * (8192 / size.longestSide);
}
