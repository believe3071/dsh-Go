part of '../artifact_preview.dart';

/// 全屏看对话里的图片(工具的截图、回复里的网页图片、`data:` 图片):和产物预览的
/// 图片页同一个样子。
class ImageViewerPage extends StatefulWidget {
  const ImageViewerPage({super.key, required String this._title, required ImageProvider this._image})
    : images = null,
      initial = 0,
      onShown = null;

  const ImageViewerPage.gallery({super.key, required List<ViewerImage> images, this.initial = 0, this.onShown})
    : assert(images.length > 0),
      assert(initial >= 0 && initial < images.length),
      images = images,
      _title = null,
      _image = null;

  final String? _title;
  final ImageProvider? _image;
  final List<ViewerImage>? images;
  final int initial;

  /// Another picture came up: its place in the conversation can move into view behind.
  final ValueChanged<int>? onShown;

  String get title => _title ?? images![initial].name;
  ImageProvider? get image => _image ?? images![initial].image;

  static Route<void> route({required String title, required ImageProvider image}) => MaterialPageRoute<void>(
    builder: (_) => ImageViewerPage(title: title, image: image),
  );

  static Route<void> galleryRoute({required List<ViewerImage> images, int initial = 0}) => MaterialPageRoute<void>(
    builder: (_) => ImageViewerPage.gallery(images: images, initial: initial),
  );

  @override
  State<ImageViewerPage> createState() => _ImageViewerPageState();
}

class _ImageViewerPageState extends State<ImageViewerPage> {
  late final List<ViewerImage> _images = widget.images ?? [ViewerImage(name: widget.title, image: widget.image!)];
  late int _index = widget.initial;
  final _pending = <int, Future<ImageProvider>>{};
  final _films = <int, Future<ImageProvider>>{};

  /// The picture asked for goes first over a slow link; the filmstrip's wait for it.
  late final Future<void> _first = _resolve(widget.initial).then<void>((_) {}, onError: (Object _) {});

  @override
  void initState() {
    super.initState();
    _first;
  }

  Future<ImageProvider> _resolve(int index) => _pending.putIfAbsent(index, () {
    final source = _images[index];
    final image = source.image;
    return image == null ? Future<ImageProvider>.sync(source.load!) : SynchronousFuture(image);
  });

  Widget _page(BuildContext context, int index) {
    final source = _images[index];
    Widget picture(ImageProvider image) {
      final child = _viewerImage(context, image, source.name, size: source.size, preview: source.preview);
      // The pages on both sides are built as well: only the one on screen flies.
      return HeroMode(
        enabled: index == _index,
        child: Center(
          child: PictureFlight(tag: source.heroTag, image: image, preview: source.preview, child: child),
        ),
      );
    }

    if (source.image case final image?) return picture(image);
    final request = _resolve(index);
    return FutureBuilder<ImageProvider>(
      key: ObjectKey(request),
      future: request,
      builder: (context, snapshot) {
        if (snapshot.data case final image?) return picture(image);
        if (snapshot.hasError) {
          return _ImageViewerFrame.message(
            context.l10n.viewArtifactImageFailed,
            actionLabel: context.l10n.commonRetry,
            onAction: () {
              if (index != _index || _pending[index] != request) return;
              source.onRetry?.call();
              setState(() {
                _pending.remove(index);
                _films.remove(index);
              });
            },
          );
        }
        return source.size == null || source.preview == null
            ? const _Spinner(color: Colors.white70)
            : picture(source.preview!);
      },
    );
  }

  Widget _film(BuildContext context, int index) {
    final source = _images[index];
    if (source.image case final image?) return ImageFilmstrip.picture(context, image);
    final request = _films[index] ??= _first.then((_) => _resolve(index));
    return FutureBuilder<ImageProvider>(
      key: ObjectKey(request),
      future: request,
      builder: (context, snapshot) => ImageFilmstrip.picture(context, snapshot.data),
    );
  }

  @override
  Widget build(BuildContext context) {
    final index = _index;
    final source = _images[index];
    Future<Uint8List> bytes() async => imageProviderBytes(await _resolve(index));
    return _ImageViewerFrame(
      title: source.name,
      caption: source.caption,
      page: index,
      itemCount: _images.length,
      initialPage: widget.initial,
      load: bytes,
      actions: [GallerySaveButton(key: ValueKey(index), load: bytes, name: source.name)],
      itemBuilder: _page,
      filmBuilder: _film,
      preload: true,
      onPageChanged: (index) {
        setState(() => _index = index);
        widget.onShown?.call(index);
      },
    );
  }
}

/// A workspace picture as the conversation already has it, until its own page reads it whole.
class _ArtifactThumb extends ConsumerWidget {
  const _ArtifactThumb({required this.sessionId, required this.artifact, this.filmstrip = false});

  final String sessionId;
  final Artifact artifact;
  final bool filmstrip;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final image = artifact.snapshotImage
        ? ref.watch(turnArtifactThumbnailProvider((sessionId, artifact.path, artifact.turn))).value
        : ref.watch(artifactThumbnailProvider((sessionId, artifact.path))).value;
    if (filmstrip) return ImageFilmstrip.picture(context, image);
    if (image == null) return const _Spinner(color: Colors.white70);
    return Center(
      child: Image(image: image, fit: BoxFit.contain, errorBuilder: (_, _, _) => const SizedBox.shrink()),
    );
  }
}

/// 图片预览的外框:黑底全屏,左上返回 + 标题,右上操作,底下是「圈画」「提问」和缩略图。
/// 点一下图片收起这些;手指往下拉,图片跟着走,松手回到对话。
class _ImageViewerFrame extends StatefulWidget {
  const _ImageViewerFrame({
    required this.title,
    required this.page,
    required this.itemCount,
    required this.initialPage,
    required this.itemBuilder,
    required this.filmBuilder,
    required this.onPageChanged,
    required this.load,
    this.caption,
    this.meta,
    this.actions = const [],
    this.preload = false,
  });

  final String title;

  /// The step a picture comes from.
  final String? caption;
  final ({String text, String? size})? meta;
  final List<Widget> actions;
  final int page;
  final int itemCount;
  final int initialPage;
  final IndexedWidgetBuilder itemBuilder;
  final IndexedWidgetBuilder filmBuilder;
  final ValueChanged<int> onPageChanged;

  /// The bytes of the picture on screen, for a message about it; null when it is gone.
  final Future<Uint8List> Function()? load;
  final bool preload;

  static Widget message(String text, {String? actionLabel, VoidCallback? onAction}) => Center(
    child: Padding(
      padding: const EdgeInsets.all(32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            text,
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.white70),
          ),
          if (actionLabel != null)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: TextButton(
                onPressed: onAction,
                style: TextButton.styleFrom(foregroundColor: Colors.white),
                child: Text(actionLabel),
              ),
            ),
        ],
      ),
    ),
  );

  @override
  State<_ImageViewerFrame> createState() => _ImageViewerFrameState();
}

class _ImageViewerFrameState extends State<_ImageViewerFrame> {
  final _pager = ImagePagerController();
  final _pulled = ValueNotifier<double>(0);
  bool _chrome = true;
  bool _zoomed = false;

  @override
  void dispose() {
    _pulled.dispose();
    super.dispose();
  }

  Widget _bar(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final quiet = theme.textTheme.bodySmall!.copyWith(color: Colors.white70, height: 1.35);
    final many = widget.itemCount > 1;
    return Row(
      children: [
        GlassIconButton(
          icon: AppIcons.back,
          tooltip: l10n.commonBack,
          onPressed: () => Navigator.of(context).maybePop(),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                widget.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleMedium?.copyWith(color: Colors.white, height: 1.25),
              ),
              if (widget.meta case final meta?) PreviewMeta(meta.text, size: meta.size, style: quiet),
              if (many || widget.caption != null)
                Row(
                  children: [
                    if (many)
                      Text(
                        '${widget.page + 1} / ${widget.itemCount}',
                        key: const ValueKey('image-gallery-page'),
                        style: AppType.tabular(quiet),
                      ),
                    if (widget.caption case final caption?)
                      Flexible(
                        child: Text(
                          many ? ' · $caption' : caption,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: quiet,
                        ),
                      ),
                  ],
                ),
            ],
          ),
        ),
        if (widget.actions.isNotEmpty) ...[
          const SizedBox(width: 12),
          Row(mainAxisSize: MainAxisSize.min, spacing: 8, children: widget.actions),
        ],
      ],
    );
  }

  /// The chrome goes as the picture is pulled away.
  Widget _fading(Widget child) => IgnorePointer(
    ignoring: !_chrome,
    child: AnimatedOpacity(
      opacity: _chrome ? 1 : 0,
      duration: AppMotion.of(context, AppMotion.quick),
      curve: AppMotion.std,
      child: ValueListenableBuilder(
        valueListenable: _pulled,
        builder: (_, pulled, child) => Opacity(opacity: (1 - pulled * 3).clamp(0.0, 1.0), child: child),
        child: child,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final padding = media.padding;
    final origin = PreviewOrigin.maybeOf(context);
    final asks = widget.load != null && ImageAskScope.of(context) != null;
    final films = widget.itemCount > 1 && media.size.height > 420;
    final below = math.max(padding.bottom, 12.0);
    final footer = (asks ? ImageAskKeys.height + 10 : 0) + (films ? ImageFilmstrip.height + 10 : 0) + below;
    // Clear of the keys while they show; without them a picture has the whole window.
    final side = isDesktop && widget.itemCount > 1 ? 76.0 : 0.0;
    final inset = _chrome
        ? EdgeInsets.fromLTRB(side, origin == null ? padding.top + 58 : 0, side, asks || films ? footer : 0)
        : EdgeInsets.zero;

    final picture = Stack(
      children: [
        Positioned.fill(
          child: ImagePager(
            controller: _pager,
            itemCount: widget.itemCount,
            initialPage: widget.initialPage,
            preload: widget.preload,
            sideKeys: _chrome && !_zoomed,
            tapWhenZoomed: true,
            onTap: () => setState(() => _chrome = !_chrome),
            onZoomChanged: (zoomed) => setState(() => _zoomed = zoomed),
            onPull: (pulled) => _pulled.value = pulled,
            onDismiss: () => Navigator.of(context).maybePop(),
            onPageChanged: widget.onPageChanged,
            itemBuilder: (context, index) => AnimatedPadding(
              padding: inset,
              duration: AppMotion.of(context, AppMotion.standard),
              curve: AppMotion.std,
              child: widget.itemBuilder(context, index),
            ),
          ),
        ),
        if (asks || films)
          Positioned(
            left: 0,
            right: 0,
            bottom: below,
            child: _fading(
              Column(
                mainAxisSize: MainAxisSize.min,
                spacing: 10,
                children: [
                  if (asks)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: Theme(
                        data: darkThemeOf(context),
                        child: ImageAskKeys(name: widget.title, load: widget.load!),
                      ),
                    ),
                  if (films)
                    ImageFilmstrip(
                      count: widget.itemCount,
                      index: widget.page,
                      onSelect: _pager.show,
                      itemBuilder: widget.filmBuilder,
                    ),
                ],
              ),
            ),
          ),
      ],
    );
    // Over an opaque route there is nothing to see through to.
    final seeThrough = ModalRoute.of(context)?.opaque == false;
    final bar = Theme(
      data: darkThemeOf(context),
      child: Builder(builder: _bar),
    );
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light,
      child: ValueListenableBuilder(
        valueListenable: _pulled,
        builder: (_, pulled, child) => Scaffold(
          backgroundColor: Colors.black.withValues(alpha: seeThrough ? 1 - pulled * 0.7 : 1),
          body: child,
        ),
        child: origin == null
            ? Stack(
                children: [
                  Positioned.fill(child: picture),
                  Positioned(top: padding.top + 6, left: 12, right: 12, child: _fading(bar)),
                ],
              )
            // Under the bar: its words, more of them here, would be lost over a white picture.
            : Column(
                children: [
                  Padding(
                    padding: EdgeInsets.fromLTRB(12, padding.top, 12, 0),
                    child: ConstrainedBox(constraints: const BoxConstraints(minHeight: 56), child: bar),
                  ),
                  Expanded(
                    child: PreviewNotedBody(
                      note: origin.note,
                      padding: const EdgeInsets.fromLTRB(68, 0, 12, 4),
                      color: Colors.white70,
                      child: picture,
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}

/// [preview] in a box of [size] stands in until the picture is decoded.
Widget _viewerImage(
  BuildContext context,
  ImageProvider image,
  String semanticLabel, {
  Size? size,
  ImageProvider? preview,
  bool fades = false,
}) => Image(
  image: image,
  fit: BoxFit.contain,
  semanticLabel: semanticLabel,
  frameBuilder: fades
      ? (_, image, frame, _) => frame == null ? image : PreviewArrival(child: image)
      : previewUntilDecoded(preview, size: size),
  errorBuilder: (_, _, _) => _ImageViewerFrame.message(context.l10n.viewArtifactImageFailed),
);
