part of 'reader.dart';

class _GalleryMode extends StatefulWidget {
  const _GalleryMode({super.key});

  @override
  State<_GalleryMode> createState() => _GalleryModeState();
}

class _GalleryModeState extends State<_GalleryMode>
    with SingleTickerProviderStateMixin
    implements _ImageViewController {
  late PageController controller;

  int get preCacheCount => appdata.settings["preloadImageCount"];

  var photoViewControllers = <int, PhotoViewController>{};

  late _ReaderState reader;

  bool get showChapterCommentsAtEnd => reader._shouldShowChapterCommentsAtEnd;

  int get totalImagePages => reader.maxPage;

  int get totalPages => reader.totalPages;

  bool isChapterCommentsPage(int pageIndex) {
    return showChapterCommentsAtEnd && pageIndex == totalImagePages + 1;
  }

  var imageStates = <State<ComicImage>>{};

  bool isLongPressing = false;

  int fingers = 0;

  @override
  void initState() {
    reader = context.reader;
    _curl; // 先建立：沒翻過書就關閉時，不能等到 dispose 才建立
    controller = PageController(initialPage: reader.page);
    reader._imageViewController = this;
    Future.microtask(() {
      if (!mounted) {
        return;
      }
      context.readerScaffold.setFloatingButton(0);
    });
    // A chapter entered by turning past the edge opens here, not through a
    // pager settle, and still counts as a turn for the e-ink refresh.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) reader._onGallerySettled(reader.page);
    });
    _schedulePrecache(reader.page);
    DualScreen.onGesture = _onDualScreenGesture;
    DualScreen.onStick = _onStick;
    super.initState();
  }

  // ---------------- 類比搖桿 ----------------
  // 推：固定放大 1.5 倍，顯示推的方向那一區；放開：回到原本大小。（不換頁）

  static const _stickDead = 0.15;

  bool _stickZoomed = false;

  /// 跨屏模式的放大：倍率，以及往哪個方向看（方形範圍 -1..1，0 是置中）。
  double _spanZoom = 1.0;
  Offset _spanPan = Offset.zero;

  /// 目前跨屏那張圖的原始大小，用來在放大時只更新另一個螢幕的位置。
  Size? _spanImageSize;

  void _sendSpanRect() {
    final size = _spanImageSize;
    if (size == null) return;
    final rect = _spanRect(size, forMain: false);
    if (rect != null) DualScreen.updateSpan(rect);
  }

  void _onStick(double x, double y) {
    if (!mounted) return;
    // 搖桿是裝置平常拿法的方向；畫面被系統或 App 轉過時，換算成畫面上的方向。
    // 畫面順時針轉一次 90°，裝置的「右」就是畫面的「上」：(x, y) → (y, -x)。
    final turns = (DualScreen.displayTurns + reader.dualTurns) % 4;
    for (var i = 0; i < turns; i++) {
      (x, y) = (y, -x);
    }
    final m = math.sqrt(x * x + y * y);
    if (reader.dualSpanActive) {
      // 跨屏：整張跨兩屏的圖一起放大、移動，上下屏同步
      final Offset pan;
      final double zoom;
      if (m < _stickDead) {
        zoom = 1.0;
        pan = Offset.zero;
      } else {
        final big = math.max(x.abs(), y.abs());
        zoom = DualScreenKeys.stickZoom;
        pan = Offset(x / big, y / big);
      }
      if (zoom == _spanZoom && pan == _spanPan) return;
      setState(() {
        _spanZoom = zoom;
        _spanPan = pan;
      });
      _sendSpanRect();
      return;
    }
    if (m < _stickDead) {
      _stickDir = Offset.zero;
      _resetStickZoom();
      return;
    }
    // 只看推的方向：把圓形的方向換成方形，斜推時能到角落
    final big = math.max(x.abs(), y.abs());
    _stickDir = Offset(x / big, y / big);
    _applyStickZoom(_stickDir);
  }

  /// 搖桿現在推的方向（畫面方向，方形範圍 -1..1）；沒推是 Offset.zero。
  Offset _stickDir = Offset.zero;

  /// 「單頁放大」時放大的是另一個螢幕（false 是主畫面）。按 R3 切換。
  bool _stickZoomOther = false;

  /// 另一個螢幕現在有沒有被搖桿放大。
  bool _otherZoomed = false;

  bool get _stickZoomBoth =>
      reader.effectiveSetting('dualScreenStickZoomMode') != 'single';

  /// R3：「單頁放大」時切換放大上屏還是下屏；搖桿還推著就馬上換過去。
  void toggleStickZoomScreen() {
    if (!mounted) return;
    _stickZoomOther = !_stickZoomOther;
    final top = _stickZoomOther != DualScreen.mainIsTop;
    showToast(message: top ? '搖桿放大：上屏' : '搖桿放大：下屏', context: context);
    if (_stickDir != Offset.zero && !reader.dualSpanActive) {
      _resetStickZoom();
      _applyStickZoom(_stickDir);
    }
  }

  /// 放大固定倍率（按鍵設定裡選），看 [dir] 那個方向。
  /// 「同時放大」上下屏一起；「單頁放大」只放大選定的那個螢幕。
  void _applyStickZoom(Offset dir) {
    final zoom = DualScreenKeys.stickZoom;
    final both = _stickZoomBoth;
    if (both || _stickZoomOther) {
      // 另一個螢幕換頁後會回到原本大小，所以每次搖桿有變化都重送
      _otherZoomed = true;
      DualScreen.zoomOther(zoom, dir);
    } else if (_otherZoomed) {
      _otherZoomed = false;
      DualScreen.zoomOther(1.0, Offset.zero);
    }
    if (!both && _stickZoomOther) {
      _resetMainZoom();
      return;
    }
    final controller = photoViewControllers[reader.page];
    final initial = controller?.getInitialScale?.call();
    final size = context.size;
    if (controller == null || initial == null || size == null) return;
    // 圖片往反方向移，讓推的那一側（邊或角）進到畫面裡
    controller.updateMultiple(
      scale: initial * zoom,
      position: Offset(
        -dir.dx * size.width * (zoom - 1) / 2,
        -dir.dy * size.height * (zoom - 1) / 2,
      ),
    );
    _stickZoomed = true;
  }

  void _resetStickZoom() {
    if (_otherZoomed) {
      _otherZoomed = false;
      DualScreen.zoomOther(1.0, Offset.zero);
    }
    _resetMainZoom();
  }

  void _resetMainZoom() {
    if (!_stickZoomed) return;
    _stickZoomed = false;
    final controller = photoViewControllers[reader.page];
    final initial = controller?.getInitialScale?.call();
    if (controller == null || initial == null) return;
    controller.updateMultiple(scale: initial, position: Offset.zero);
  }

  /// 另一個螢幕的觸控。點一下：另一個螢幕是後一頁（主畫面在上屏）就往前翻，
  /// 是前一頁（主畫面在下屏）就往後翻。滑動：照閱讀模式的方向翻。
  void _onDualScreenGesture(String kind, double dx, double dy) {
    if (!mounted) return;
    bool forward;
    if (kind == 'tap') {
      context.readerScaffold._gestureDetectorState?.onOtherScreenTap(dx, dy);
      return;
    } else {
      switch (reader.mode) {
        case ReaderMode.galleryTopToBottom:
          if (dy.abs() < dx.abs()) return;
          forward = dy < 0;
        case ReaderMode.galleryRightToLeft:
          if (dx.abs() < dy.abs()) return;
          forward = dx > 0;
        default:
          if (dx.abs() < dy.abs()) return;
          forward = dx < 0;
      }
    }
    if (forward) {
      reader.toNextPage();
    } else {
      reader.toPrevPage();
    }
  }

  @override
  void dispose() {
    if (DualScreen.onGesture == _onDualScreenGesture) {
      DualScreen.onGesture = null;
    }
    if (DualScreen.onStick == _onStick) {
      DualScreen.onStick = null;
    }
    keyRepeatTimer?.cancel();
    _precacheTimer?.cancel();
    _endCurl();
    _curl.dispose();
    for (final watch in _watching.values.toList()) {
      watch.cancel();
    }
    controller.dispose();
    for (final controller in photoViewControllers.values) {
      controller.dispose();
    }
    super.dispose();
  }

  Timer? _precacheTimer;

  /// Defers neighbor precaching until the page has settled. [cache] used to be
  /// invoked from the page builder — i.e. exactly while the page-turn
  /// animation was running — so full-resolution decodes and texture uploads
  /// competed with the animation frames and read as dropped frames (#107).
  /// The delay also coalesces rapid flips into a single cache pass.
  void _schedulePrecache(int page) {
    _precacheTimer?.cancel();
    final chapter = reader.chapter;
    _precacheTimer = Timer(const Duration(milliseconds: 200), () {
      // A chapter switch keeps this view until the next frame, with the old
      // images but the new chapter's id.
      if (!mounted || reader.page != page || reader.chapter != chapter) return;
      // On the comments page this warms up the last image, the page a turn
      // back from there shows.
      cache(page);
    });
  }

  void _increaseFingers() {
    fingers++;
  }

  // 單指滑動翻頁：頁面不跟著手指移動，放手時照方向翻一頁
  Offset? _swipeStart;
  DateTime _swipeTime = DateTime(0);
  bool _swipeMulti = false;

  void _onSwipeEnd(Offset end) {
    final start = _swipeStart;
    _swipeStart = null;
    if (start == null || _swipeMulti || isLongPressing || isImageZoomed) return;
    // 一次翻一頁時頁面本來就跟著手指滑，不用另外判斷
    if (!reader._twoPageTurn) return;
    if (DateTime.now().difference(_swipeTime) > const Duration(milliseconds: 600)) {
      return;
    }
    final d = end - start;
    final vertical = reader.mode == ReaderMode.galleryTopToBottom;
    // 評論頁是上下捲的列表：上到下模式時不搶它的滑動
    if (vertical && isChapterCommentsPage(reader.page)) return;
    final along = vertical ? d.dy : d.dx;
    final across = vertical ? d.dx : d.dy;
    if (along.abs() < 48 || along.abs() < across.abs() * 1.5) return;
    final forward = switch (reader.mode) {
      ReaderMode.galleryRightToLeft => along > 0,
      _ => along < 0,
    };
    // 和點擊翻頁一樣：超過這一章的頭尾就換到相鄰的章節
    if (forward) {
      if (!reader.toNextPage() && !reader.isLastChapterOfGroup) {
        reader.toNextChapter();
      }
    } else {
      if (!reader.toPrevPage() && !reader.isFirstChapterOfGroup) {
        reader.toPrevChapter(toLastPage: true);
      }
    }
  }

  void _decreaseFingers() {
    if (fingers > 0) {
      fingers--;
    } else {
      fingers = 0;
    }
    if (fingers == 0) _scheduleRegroup();
  }

  /// Get the range of images for the given page. [page] is 1-based.
  (int start, int end) getPageImagesRange(int page) =>
      reader.galleryLayout.imagesOf(page);

  /// Get the image indices for current page. Returns null if no images.
  /// Returns a single index if only one image, or a range if multiple images.
  (int, int)? getCurrentPageImageRange() {
    if (reader.images == null || reader.images!.isEmpty) {
      return null;
    }
    // 评论页没有图片，按页码算出的起始索引会越过图片列表，提前排除以免越界
    if (reader.isOnChapterCommentsPage) {
      return null;
    }
    var (startIndex, endIndex) = getPageImagesRange(reader.page);
    if (startIndex >= reader.images!.length) {
      return null;
    }
    return (startIndex, endIndex);
  }

  void cache(int startPage) {
    // 向前"解码"预取的页数（不含仅下载）。只有解码进内存的页在滑入视口时
    // 才是现成纹理、不会临场解码掉帧；但 gallery 图为支持 pinch-zoom 保留全
    // 分辨率，解码占内存较大，故解码窗口远小于下载窗口 [preCacheCount] 并封顶
    // 到 2。向后保留 1 页（返回上一页时同样流畅）。超出解码窗口的页仍只下载，
    // 由 [_cachePage] 走 _preDownloadImage。
    final decodeAhead = preCacheCount.clamp(1, 2);
    final (shownStart, shownEnd) = getPageImagesRange(startPage);
    for (var i = shownStart; i < shownEnd; i++) {
      _probeImageSize(i);
      _measureImage(i);
    }
    // 切開跨頁又一次翻兩頁時，往前翻也要先知道前面的圖是不是跨頁
    final pairs = reader._twoPageTurn && reader._layoutUsesWideImages;
    final behind = pairs ? 2 : 1;
    if (pairs) {
      for (var i = startPage - behind - 1; i >= 1 && i >= startPage - 4; i--) {
        _probeImageSize(getPageImagesRange(i).$1);
      }
    }
    for (int i = startPage - behind; i <= startPage + preCacheCount; i++) {
      if (i == startPage ||
          i <= 0 ||
          i > totalPages ||
          isChapterCommentsPage(i)) {
        continue;
      }
      final shouldPreCache =
          i < startPage || i <= startPage + decodeAhead;
      _cachePage(i, shouldPreCache);
    }
  }

  void _cachePage(int page, bool shouldPreCache) {
    if (isChapterCommentsPage(page)) return;
    var (startIndex, endIndex) = getPageImagesRange(page);
    for (int i = startIndex; i < endIndex; i++) {
      _probeImageSize(i);
      if (shouldPreCache) {
        _precacheImage(i + 1, context);
        _measureImage(i);
      } else {
        _preDownloadImage(i + 1, context);
      }
    }
  }

  // ----- Decoded images -----
  // An image's size is only known once it has decoded: whether it is
  // landscape (a page to itself on multi-image pages, or cut in two when wide
  // pages are split), and the size a single image is drawn at. Images are
  // measured off the decodes the reader does anyway (the page on screen and
  // the precache window), and the pages regroup once the pager is at rest.

  /// Providers with a decoded frame from their latest load.
  final _decoded = <ImageProvider, Size>{};

  /// Size listeners retained until visible image widgets take over.
  final _watching = <ImageProvider, ({Set<int> indices, VoidCallback cancel})>{};

  /// Images whose loading placeholders need rebuilding after decode.
  final _awaitingDecode = <int>{};

  final _decodeErrors = <ImageProvider, Object>{};

  bool _regroupPending = false;

  bool _regroupScheduled = false;

  /// Swaps in a fresh pager on the next build, at the page being read.
  bool _remountPager = false;

  int _pagerGeneration = 0;

  void _measureImage(int index) {
    final images = reader.images;
    if (images == null || index < 0 || index >= images.length) return;
    _watchImage(_createImageProvider(index + 1, context), index);
  }

  /// Local pages whose file headers are being read.
  final _probing = <String>{};

  /// A local page's size from its file header, ahead of any decode, so the
  /// pages it lands on are grouped before the reader turns to them. A turn
  /// onto a still provisional page waited for its decode and a regroup that
  /// rebuilt the pager (#352).
  void _probeImageSize(int index) {
    final images = reader.images;
    if (!reader._layoutUsesWideImages ||
        images == null ||
        index < 0 ||
        index >= images.length) {
      return;
    }
    final imageKey = images[index];
    // A processing script may change the size; decodes measure those.
    if (!imageKey.startsWith('file://') ||
        appdata.settings['enableCustomImageProcessing'] == true ||
        reader.imageSizeOf(index) != null ||
        !_probing.add(imageKey)) {
      return;
    }
    readLocalImageSize(imageKey).then((size) {
      _probing.remove(imageKey);
      if (size == null || !mounted || !identical(reader.images, images)) return;
      if (reader.imageSizeOf(index) != null) return;
      if (reader.noteImageSize(index, size)) {
        _regroupPending = true;
        _scheduleRegroup();
      }
    });
  }

  /// Resolve the visible grouping before drawing images into provisional slots.
  bool _preparePageLayout(int page) {
    if (!reader._layoutUsesWideImages) return true;
    final (start, end) = getPageImagesRange(page);
    var ready = true;
    for (var index = start; index < end; index++) {
      final provider = _createImageProvider(index + 1, context);
      if (!_isDecoded(provider)) _awaitingDecode.add(index);
      final cached = PaintingBinding.instance.imageCache.statusForKey(provider);
      // A neighbor is built once a turn starts showing it; start its decode
      // then rather than once the turn passes halfway.
      if ((page - reader.page).abs() <= 1 ||
          cached.keepAlive ||
          (cached.live && !cached.pending)) {
        _watchImage(provider, index);
      }
      final size = reader.imageSizeOf(index);
      if (size == null || !_isDecoded(provider)) {
        ready = false;
      } else if (size.width > size.height &&
          (end - start > 1 ||
              (reader.galleryLayout.splitWide &&
                  reader.galleryLayout.halfOf(page) == null))) {
        ready = false;
      }
    }
    return ready;
  }

  PhotoViewGalleryPageOptions _buildPendingLayout(int page) {
    final (start, end) = getPageImagesRange(page);
    final error = [
      for (var index = start; index < end; index++)
        _decodeErrors[_createImageProvider(index + 1, context)],
    ].whereType<Object>().firstOrNull;
    return PhotoViewGalleryPageOptions.customChild(
      childSize: MediaQuery.sizeOf(context),
      disableGestures: true,
      child: error == null
          ? const Center(child: CircularProgressIndicator())
          : NetworkError(
              message: error.toString(),
              withAppbar: false,
              retry: () {
                setState(() {
                  for (var index = start; index < end; index++) {
                    _decodeErrors.remove(
                      _createImageProvider(index + 1, context),
                    );
                  }
                });
              },
            ),
    );
  }

  bool _isCurrentImage(ImageProvider provider, int index) =>
      index >= 0 &&
      index < (reader.images?.length ?? 0) &&
      _createImageProvider(index + 1, context) == provider;

  void _noteImageSizes(Iterable<int> indices, Size size) {
    var needsBuild = false;
    for (final index in indices) {
      if (reader.noteImageSize(index, size)) _regroupPending = true;
      if (_awaitingDecode.remove(index)) needsBuild = true;
    }
    _scheduleRegroup();
    if (needsBuild) {
      scheduleMicrotask(() {
        if (mounted) setState(() {});
      });
    }
  }

  void _releaseAfterBuild(ImageProvider provider) {
    final cancel = _watching[provider]?.cancel;
    if (cancel == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_watching[provider]?.cancel == cancel) cancel();
    });
  }

  void _releaseUnusedWatches() {
    final (start, end) = getPageImagesRange(reader.page);
    for (final entry in _watching.entries.toList()) {
      entry.value.indices.removeWhere(
        (index) => !_isCurrentImage(entry.key, index),
      );
      if (entry.value.indices.isEmpty ||
          (_decoded.containsKey(entry.key) &&
              !entry.value.indices.any(
                (index) => index >= start && index < end,
              ))) {
        entry.value.cancel();
      }
    }
  }

  /// Whether [provider]'s image has decoded and is still in memory, so a
  /// [ComicImage] shows it at once. Reader providers are their own cache key.
  bool _isDecoded(ImageProvider provider) {
    if (!_decoded.containsKey(provider)) return false;
    final status = PaintingBinding.instance.imageCache.statusForKey(provider);
    return !status.pending && (status.keepAlive || status.live);
  }

  /// Records image [index]'s size once [provider] has decoded, and rebuilds
  /// its page if that was built before.
  void _watchImage(ImageProvider provider, int index) {
    if (!_isCurrentImage(provider, index) ||
        _decodeErrors.containsKey(provider)) {
      return;
    }
    final watching = _watching[provider];
    if (watching != null) {
      final size = _decoded[provider];
      if (size != null && !_isDecoded(provider)) {
        watching.cancel();
      } else {
        watching.indices.add(index);
        if (size != null) _noteImageSizes([index], size);
        return;
      }
    }
    final size = _decoded[provider];
    if (size != null && _isDecoded(provider)) {
      _noteImageSizes([index], size);
      return;
    }
    _decoded.remove(provider);
    final indices = <int>{index};
    final stream = provider.resolve(createLocalImageConfiguration(context));
    late final ImageStreamListener listener;
    late final VoidCallback cancel;
    cancel = () {
      stream.removeListener(listener);
      if (_watching[provider]?.cancel == cancel) _watching.remove(provider);
    };
    listener = ImageStreamListener(
      (info, _) {
        final size = Size(
          info.image.width.toDouble(),
          info.image.height.toDouble(),
        );
        info.dispose();
        if (!mounted || _watching[provider]?.cancel != cancel) {
          cancel();
          return;
        }
        indices.removeWhere((index) => !_isCurrentImage(provider, index));
        if (indices.isEmpty) {
          cancel();
          return;
        }
        _decoded[provider] = size;
        _decodeErrors.remove(provider);
        _noteImageSizes(indices, size);
        // Keep visible frames alive until image widgets subscribe.
        final (start, end) = getPageImagesRange(reader.page);
        if (!indices.any((index) => index >= start && index < end)) {
          cancel();
        }
      },
      onError: (error, _) {
        if (!mounted || _watching[provider]?.cancel != cancel) {
          cancel();
          return;
        }
        indices.removeWhere((index) => !_isCurrentImage(provider, index));
        cancel();
        _decoded.remove(provider);
        if (indices.isEmpty) return;
        _decodeErrors[provider] = error;
        var needsBuild = false;
        for (final index in indices) {
          if (_awaitingDecode.remove(index)) needsBuild = true;
        }
        if (needsBuild) {
          scheduleMicrotask(() {
            if (mounted) setState(() {});
          });
        }
      },
    );
    _watching[provider] = (indices: indices, cancel: cancel);
    stream.addListener(listener);
  }

  void _scheduleRegroup({bool wakeFrame = true}) {
    if (!_regroupPending || _regroupScheduled) return;
    _regroupScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _regroupScheduled = false;
      _regroup();
    });
    if (wakeFrame) WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// Applies a pending regroup unless something is moving or the page is
  /// zoomed; the pager settling, fingers lifting and later builds retry.
  void _regroup() {
    if (!mounted || !_regroupPending) return;
    if (fingers > 0 ||
        reader.isPageAnimating ||
        reader._rippleTurnPending ||
        !controller.hasClients ||
        controller.position.isScrollingNotifier.value ||
        isImageZoomed ||
        reader.isOnChapterCommentsPage) {
      return;
    }
    _regroupPending = false;
    final oldPage = reader.page;
    final oldImages = getPageImagesRange(oldPage);
    final oldLayout = reader.galleryLayout;
    final oldHalf = oldLayout.halfOf(oldPage);
    final oldOther = reader.dualOtherPage;
    final oldLone = reader.isLonePage;
    var newPage = reader.regroupGallery(backward: reader._turnedBack);
    if (newPage == null) return;
    reader._lonePages.clear();
    if (reader._twoPageTurn) {
      final to = reader._pairing.afterRegroup(
        oldLayout,
        page: oldPage,
        other: oldOther,
        kept: newPage,
        lone: oldLone,
        backward: reader._turnedBack,
        turned: reader._pairTurned,
      );
      newPage = to.page;
      if (to.lone) reader._lonePages.add(newPage);
    }
    // The page can keep its number with fewer images on it, or with half of
    // its image; the pager is rebuilt whenever the page being read changed
    // in any way.
    final remount =
        newPage != oldPage ||
        getPageImagesRange(newPage) != oldImages ||
        reader.galleryLayout.halfOf(newPage) != oldHalf;
    if (newPage != oldPage) {
      // Same images under a new number: not a turn for the e-ink refresh.
      if (reader._settledPosition == (reader.chapter, oldPage)) {
        reader._settledPosition = (reader.chapter, newPage);
      }
      reader.page = newPage;
    }
    setState(() {
      if (remount) {
        _remountPager = true;
      } else {
        photoViewControllers.removeWhere((key, _) => key != newPage);
      }
    });
    _releaseUnusedWatches();
    context.readerScaffold.update();
    _schedulePrecache(newPage);
  }

  /// 主畫面停在切開的圖放錯邊的那半頁（例如剛打開章節、剛開啟一次翻兩頁）
  /// 時，移到另外半頁。有移動時回傳 true，會再重畫一次。
  bool _alignPair() {
    if (!reader._twoPageTurn ||
        reader.isPageAnimating ||
        reader._rippleTurnPending ||
        reader.isOnChapterCommentsPage) {
      return false;
    }
    final page = reader._pairing.align(reader.page);
    if (page == reader.page) return false;
    reader.page = page;
    setState(() => _remountPager = true);
    context.readerScaffold.update();
    return true;
  }

  /// Moves the pairing on by one image at the page being read, or undoes the
  /// shift there, and shows the page the pairing now starts on.
  void shiftPairing() {
    if (!mounted ||
        !reader.canShiftPairing ||
        reader.isPageAnimating ||
        reader._rippleTurnPending ||
        (controller.hasClients &&
            controller.position.isScrollingNotifier.value)) {
      return;
    }
    final oldPage = reader.page;
    final newPage = reader.shiftGalleryPairing();
    if (newPage == null) return;
    if (reader._settledPosition == (reader.chapter, oldPage)) {
      reader._settledPosition = (reader.chapter, newPage);
    }
    if (newPage != oldPage) reader.page = newPage;
    setState(() => _remountPager = true);
    _releaseUnusedWatches();
    context.readerScaffold.update();
    _schedulePrecache(newPage);
  }

  Widget _buildChapterCommentsPage() {
    var source = ComicSource.find(reader.type.sourceKey);
    var chapters = reader.widget.chapters;
    if (source == null || chapters == null) return const SizedBox();
    var chapterIndex = reader.chapter - 1;
    final gestures = context.readerScaffold._gestureDetectorState;
    final comments = EmbeddedChapterCommentsPage(
      comicId: reader.cid,
      epId: chapters.ids.elementAt(chapterIndex),
      source: source,
      comicTitle: reader.widget.name,
      chapterTitle: chapters.titles.elementAt(chapterIndex),
      onPageTap: gestures?.onChapterCommentsTap,
    );
    return gestures?.wrapChapterComments(comments) ?? comments;
  }

  /// Fires once the pager stops moving, whether it got there by swipe, jump or
  /// animated turn — the point where the page on screen is final.
  bool _onPagerSettled(ScrollEndNotification notification) {
    // Scrollables inside a page (the comments list) bubble up here too.
    if (notification.depth != 0 || !controller.hasClients) return false;
    _scheduleRegroup();
    final position = controller.page;
    if (position == null) return false;
    final settled = position.round();
    // Caught mid-flight by a new drag; the real settle follows.
    if ((position - settled).abs() > 0.01) return false;
    // Placeholder pages before the first and after the last page.
    if (settled < 1 || settled > totalPages) return false;
    // The neighbour hop that precedes a long animated jump.
    final pending = reader._pendingPage;
    if (pending != null && pending != settled) return false;
    reader._onGallerySettled(settled);
    return false;
  }

  @override
  Widget build(BuildContext context) {
    _releaseUnusedWatches();
    if (_remountPager) {
      _remountPager = false;
      // The page being read changed number or images: a fresh pager there,
      // with fresh zoom controllers, instead of reusing the old index's.
      final old = controller;
      controller = PageController(initialPage: reader.page);
      WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
      photoViewControllers.clear();
      _pagerGeneration++;
    }
    // A regroup held back by an animation or a zoom tries again after this
    // frame; whatever cleared it is what caused the rebuild.
    _scheduleRegroup(wakeFrame: false);
    if (DualScreen.available) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_alignPair()) _syncDualScreen();
      });
    }
    final gallery = Listener(
      onPointerDown: (event) {
        if (fingers == 0) {
          _swipeStart = event.localPosition;
          _swipeTime = DateTime.now();
          _swipeMulti = false;
        } else {
          _swipeMulti = true;
        }
        _increaseFingers();
      },
      onPointerUp: (event) {
        _decreaseFingers();
        if (fingers == 0) _onSwipeEnd(event.localPosition);
      },
      onPointerCancel: (event) {
        _decreaseFingers();
        _swipeMulti = true;
      },
      onPointerMove: (event) {
        if (isLongPressing) {
          // No controller on the comments page; guard against a null deref.
          var controller = photoViewControllers[reader.page];
          if (controller != null) {
            controller.updateMultiple(
              position: controller.position + event.delta,
            );
          }
        }
      },
      child: PhotoViewGallery.builder(
        key: ValueKey(_pagerGeneration),
        backgroundDecoration: BoxDecoration(
          color: reader.readerBackgroundColor,
        ),
        // 不用手指拖著頁面左右滑：滑一下就照閱讀方向翻頁（翻頁動畫），
        // 見 [_onSwipeEnd]
        // 一次翻兩頁：頁面不跟著手指橫向滑動，放手後用翻頁動畫換頁；
        // 一次翻一頁：照原本的，頁面跟著手指滑
        scrollPhysics:
            reader._twoPageTurn ? const NeverScrollableScrollPhysics() : null,
        reverse: reader.mode == ReaderMode.galleryRightToLeft,
        scrollDirection: reader.mode == ReaderMode.galleryTopToBottom
            ? Axis.vertical
            : Axis.horizontal,
        itemCount: totalPages + 2,
        builder: (BuildContext context, int index) {
          if (index == 0 || index == totalPages + 1) {
            return PhotoViewGalleryPageOptions.customChild(
              child: const SizedBox(),
            );
          } else if (isChapterCommentsPage(index)) {
            return PhotoViewGalleryPageOptions.customChild(
              child: _buildChapterCommentsPage(),
              // 评论页是普通可滚动列表，关闭 PhotoView 手势，避免被双指缩放整页放大
              disableGestures: true,
            );
          } else {
            if (!_preparePageLayout(index)) {
              return _buildPendingLayout(index);
            }
            var (startIndex, endIndex) = getPageImagesRange(index);
            List<String> pageImages = reader.images!.sublist(
              startIndex,
              endIndex,
            );

            photoViewControllers[index] ??= PhotoViewController();

            // 跨屏：這一頁放大貫穿上下屏，主畫面只畫屬於自己的那一段
            if (reader.dualSpanActive) {
              final provider = _createImageProviderFromKey(
                pageImages[0],
                context,
                startIndex + 1,
              );
              return PhotoViewGalleryPageOptions.customChild(
                childSize: MediaQuery.sizeOf(context),
                disableGestures: true,
                child: _SpanPage(
                  provider: provider,
                  background: reader.readerBackgroundColor,
                  mainRect: (size) => _spanRect(size, forMain: true),
                ),
              );
            }

            if (reader.imagesPerPage == 1 || pageImages.length == 1) {
              return _buildSingleImagePage(
                index,
                pageImages[0],
                startIndex,
                photoViewControllers[index],
              );
            }
            // Size-only dependency: MediaQuery.of would also subscribe to
            // viewInsets, rebuilding every live gallery page on each frame of
            // the IME animation while typing in the embedded comments (#107).
            final viewportSize = MediaQuery.sizeOf(context);
            for (var image = startIndex; image < endIndex; image++) {
              _releaseAfterBuild(_createImageProvider(image + 1, context));
            }
            return PhotoViewGalleryPageOptions.customChild(
              childSize: viewportSize,
              controller: photoViewControllers[index],
              minScale: PhotoViewComputedScale.contained * 1.0,
              maxScale: PhotoViewComputedScale.covered * 10.0,
              child: buildPageImages(pageImages, startIndex),
            );
          }
        },
        pageController: controller,
        loadingBuilder: (context, event) {
          return PhotoView.customChild(
            childSize: MediaQuery.sizeOf(context),
            initialScale: PhotoViewComputedScale.contained,
            minScale: PhotoViewComputedScale.contained * 1.0,
            maxScale: PhotoViewComputedScale.covered * 10.0,
            backgroundDecoration: BoxDecoration(
              color: reader.readerBackgroundColor,
            ),
            child: Center(
              child: SizedBox(
                width: 20.0,
                height: 20.0,
                child: CircularProgressIndicator(
                  backgroundColor: context.colorScheme.surfaceContainerHigh,
                  value: event == null || event.expectedTotalBytes == null
                      ? null
                      : event.cumulativeBytesLoaded / event.expectedTotalBytes!,
                ),
              ),
            ),
          );
        },
        onPageChanged: (i) {
          if (i == 0) {
            if (reader.isFirstChapterOfGroup ||
                !reader.toPrevChapter(toLastPage: true)) {
              controller.jumpToPage(1);
            }
          } else if (i == totalPages + 1) {
            if (reader.isLastChapterOfGroup || !reader.toNextChapter()) {
              controller.jumpToPage(totalPages);
            }
          } else {
            reader.setPage(i);
            _spanZoom = 1.0;
            _spanPan = Offset.zero;
            _preparePageLayout(i);
            _releaseUnusedWatches();
            _schedulePrecache(i);
            _syncDualScreen();
            context.readerScaffold.update();
            // Auto close toolbar when entering chapter comments page
            if (isChapterCommentsPage(i) && context.readerScaffold.isOpen) {
              context.readerScaffold.openOrClose();
            }
          }
          // Remove other pages' controllers to reset their state.
          var keys = photoViewControllers.keys.toList();
          for (var key in keys) {
            if (key != i) {
              photoViewControllers.remove(key);
            }
          }
        },
      ),
    );
    return NotificationListener<ScrollEndNotification>(
      onNotification: _onPagerSettled,
      child: Stack(
        fit: StackFit.expand,
        children: [
          RepaintBoundary(key: _curlKey, child: gallery),
          if (_curlFront != null || _curlUnder != null) _buildCurlOverlay(),
        ],
      ),
    );
  }

  /// A page with one image, or one half of a cut landscape image. Once
  /// decoded, a [ComicImage] draws it, so the enhancement applies and copying,
  /// saving and the enhancement preview find it. Until then PhotoView loads
  /// it, since a custom child is scaled with the page and would shrink the
  /// loading and error views. The child keeps the image's pixel size, so the
  /// zoom steps (fit, fill, one image pixel per pixel) are unchanged.
  PhotoViewGalleryPageOptions _buildSingleImagePage(
    int page,
    String imageKey,
    int imageIndex,
    PhotoViewController? controller,
  ) {
    final provider = _createImageProviderFromKey(
      imageKey,
      context,
      imageIndex + 1,
    );
    final fillScreen = reader.effectiveSetting('galleryFillScreen') == true;
    final initialScale = fillScreen
        ? PhotoViewComputedScale.covered
        : PhotoViewComputedScale.contained;
    final minScale = fillScreen ? PhotoViewComputedScale.contained * 1.0 : null;
    final maxScale = PhotoViewComputedScale.covered * 10.0;
    // Watched first: a cached image reports its size right away.
    _watchImage(provider, imageIndex);
    final size = reader.imageSizeOf(imageIndex);
    if (size == null || !_isDecoded(provider)) {
      _awaitingDecode.add(imageIndex);
      return PhotoViewGalleryPageOptions(
        filterQuality: FilterQuality.medium,
        controller: controller,
        imageProvider: provider,
        initialScale: initialScale,
        minScale: minScale,
        maxScale: maxScale,
        errorBuilder: (_, error, s, retry) {
          return NetworkError(
            message: error.toString(),
            retry: () {
              _decodeErrors.remove(provider);
              retry();
              _watchImage(provider, imageIndex);
            },
          );
        },
      );
    }
    final half = reader.galleryLayout.halfOf(page);
    final childSize = half == null ? size : Size(size.width / 2, size.height);
    final showsRight = _showsRightHalf(half);
    _releaseAfterBuild(provider);
    return PhotoViewGalleryPageOptions.customChild(
      controller: controller,
      childSize: childSize,
      initialScale: initialScale,
      minScale: minScale,
      maxScale: maxScale,
      // A box of the image's (or the half's) shape: `cover` draws the image
      // whole, or crops it to the half the alignment picks.
      child: ComicImage(
        image: provider,
        width: childSize.width,
        height: childSize.height,
        fit: BoxFit.cover,
        alignment: half == null
            ? Alignment.center
            : showsRight
            ? Alignment.centerRight
            : Alignment.centerLeft,
        onInit: (state) => imageStates.add(state),
        onDispose: (state) => imageStates.remove(state),
      ),
    );
  }

  /// 切開的圖，[half] 是右半邊嗎（照「拆分雙頁」選的先後）。
  bool _showsRightHalf(GalleryHalf? half) =>
      (reader.galleryWidePageSplit == WidePageSplit.rightFirst) ==
      (half == GalleryHalf.first);

  /// 雙屏當成一本書攤開：閱讀方向開頭那一邊的螢幕放較前面的那一頁
  /// （左到右時左邊、右到左時右邊、上下疊時上面）。主畫面放前一頁時，另一個
  /// 螢幕顯示下一頁；否則顯示上一頁。切開的圖左右半頁各算一頁。章節頭尾沒有
  /// 相鄰的圖、湊不成一組、或在評論頁時，另一個螢幕留空。
  void _syncDualScreen() {
    if (!DualScreen.available) return;
    final background = reader.readerBackgroundColor.toARGB32();
    final page = reader.page;
    final images = reader.images;
    if (images == null ||
        page < 1 ||
        page > totalImagePages ||
        isChapterCommentsPage(page)) {
      DualScreen.clear(background: background);
      return;
    }
    if (reader.dualSpanActive) {
      final (start, _) = getPageImagesRange(page);
      // 跨屏：另一個螢幕顯示同一張圖的另一段
      final provider = _createImageProviderFromKey(
        images[start],
        context,
        start + 1,
      );
      DualScreen.showImage(
        'span:${appdata.settings['dualScreenHingeGapMm']}:${reader.chapter}:${provider.key}',
        provider,
        background: background,
        span: (size) {
          _spanImageSize = size;
          return _spanRect(size, forMain: false);
        },
      );
      return;
    }
    final otherPage = reader.dualOtherPage;
    final other = otherPage == null ? -1 : getPageImagesRange(otherPage).$1;
    if (otherPage == null || other >= images.length) {
      DualScreen.clear(background: background);
      return;
    }
    final provider = _createImageProviderFromKey(
      images[other],
      context,
      other + 1,
    );
    final half = reader.galleryLayout.halfOf(otherPage);
    // 跨屏翻頁：新的一頁和翻頁指令一起送，下屏同步翻它那一半
    final flip = _pendingFlip;
    _pendingFlip = null;
    _otherShown = DualScreen.showImage(
      '${reader.chapter}:${provider.key}',
      provider,
      background: background,
      flip: flip,
      rightHalf: half == null ? null : _showsRightHalf(half),
    );
  }

  /// 下屏 1 個像素等於上屏幾個像素（= 上屏像素密度 / 下屏像素密度）。
  /// 系統回報的像素密度不準（RP Duo 兩塊都說約 320），所以和雙屏瀏覽器一樣
  /// 直接用面板實際規格：上屏 401 PPI（121.8 mm 寬）、下屏 356 PPI（91.4 mm 寬）。
  static double _bottomPixelScale(double tw, double th, double bw, double bh) {
    final isRpDuo = math.max(tw, th) == 1920 &&
        math.min(tw, th) == 1080 &&
        math.max(bw, bh) == 1280 &&
        math.min(bw, bh) == 960;
    return isRpDuo ? 401 / 356 : 1.0;
  }

  /// 跨屏版面。以「上屏像素」為單位，把兩個螢幕依實際大小排好：上屏在上、
  /// 下屏貼在下面水平置中（下屏的像素依 [_bottomPixelScale] 換算成實際大小）。
  /// 圖片等比例放大到填滿上下兩屏的總高度（或上屏寬度，取較小者），置中。
  /// 這樣圖片跨過兩個螢幕時，實際看到的大小和位置是連續的。
  ///
  /// 回傳圖片在指定螢幕上的位置：[forMain] 為 true 時是主畫面的邏輯像素，
  /// 否則是另一個螢幕的實際像素。
  Rect? _spanRect(Size image, {required bool forMain}) {
    if (!mounted || image.isEmpty) return null;
    final mq = MediaQuery.of(context);
    final dpr = mq.devicePixelRatio;
    final mainW = (mq.size.width * dpr).roundToDouble();
    final mainH = (mq.size.height * dpr).roundToDouble();
    final otherW = DualScreen.otherWidth.toDouble();
    final otherH = DualScreen.otherHeight.toDouble();
    if (otherW <= 0 || otherH <= 0) return null;
    final (topW, topH, bottomW, bottomH) = DualScreen.mainIsTop
        ? (mainW, mainH, otherW, otherH)
        : (otherW, otherH, mainW, mainH);
    final k = _bottomPixelScale(topW, topH, bottomW, bottomH);
    // 下屏換算成上屏像素後的實際大小
    final bottomRealW = bottomW * k;
    final bottomRealH = bottomH * k;
    // 轉軸距離（公釐 → 上屏像素）。RP Duo 上屏 401 PPI；其他裝置用系統的密度估算。
    final topPpi = k != 1.0
        ? 401.0
        : (DualScreen.mainIsTop ? dpr * 160 : 320.0);
    final gapMm =
        (appdata.settings['dualScreenHingeGapMm'] as num?)?.toDouble() ?? 0;
    final gap = gapMm / 25.4 * topPpi;
    // 圖片的大小和位置以「兩屏貼齊」計算，和轉軸距離無關（上屏內容不會跟著變）；
    // 轉軸距離只讓下屏往下錯開，下屏看到的內容因此往上移，像是被轉軸擋住了一段。
    final width = math.max(topW, bottomRealW);
    final height = topH + bottomRealH;
    final topOrigin = Offset((width - topW) / 2, 0);
    final bottomOrigin = Offset((width - bottomRealW) / 2, topH + gap);
    final scale =
        math.min(height / image.height, width / image.width) * _spanZoom;
    final w = image.width * scale;
    final h = image.height * scale;
    // 放大時往 _spanPan 的方向移，最多移到圖片那一側的邊剛好貼齊畫面
    final maxX = math.max(0.0, (w - width) / 2);
    final maxY = math.max(0.0, (h - height) / 2);
    final rect = Rect.fromLTWH(
      (width - w) / 2 - _spanPan.dx * maxX,
      (height - h) / 2 - _spanPan.dy * maxY,
      w,
      h,
    );

    // 換回某個螢幕自己的像素：減掉螢幕位置，再除以該螢幕「1 像素 = 幾個上屏像素」
    Rect local(bool top) {
      final origin = top ? topOrigin : bottomOrigin;
      final f = top ? 1.0 : k;
      final r = rect.shift(-origin);
      return Rect.fromLTWH(r.left / f, r.top / f, r.width / f, r.height / f);
    }

    final mainIsTop = DualScreen.mainIsTop;
    if (forMain) {
      final r = local(mainIsTop);
      return Rect.fromLTWH(
        r.left / dpr,
        r.top / dpr,
        r.width / dpr,
        r.height / dpr,
      );
    }
    return local(!mainIsTop);
  }

  Widget buildPageImages(List<String> images, int startIndex) {
    Axis axis = (reader.mode == ReaderMode.galleryTopToBottom)
        ? Axis.vertical
        : Axis.horizontal;

    final order = galleryPageOrder(
      images,
      startIndex,
      rightToLeft: reader.mode == ReaderMode.galleryRightToLeft,
    );

    List<Widget> imageWidgets;

    if (order.length == 2) {
      imageWidgets = [
        Expanded(
          child: ComicImage(
            width: double.infinity,
            height: double.infinity,
            image: _createImageProviderFromKey(
              order[0].$1,
              context,
              order[0].$2,
            ),
            fit: BoxFit.contain,
            alignment: axis == Axis.vertical
                ? Alignment.bottomCenter
                : Alignment.centerRight,
            onInit: (state) => imageStates.add(state),
            onDispose: (state) => imageStates.remove(state),
          ),
        ),
        Expanded(
          child: ComicImage(
            width: double.infinity,
            height: double.infinity,
            image: _createImageProviderFromKey(
              order[1].$1,
              context,
              order[1].$2,
            ),
            fit: BoxFit.contain,
            alignment: axis == Axis.vertical
                ? Alignment.topCenter
                : Alignment.centerLeft,
            onInit: (state) => imageStates.add(state),
            onDispose: (state) => imageStates.remove(state),
          ),
        ),
      ];
    } else {
      imageWidgets = order.map((entry) {
        final (imageKey, number) = entry;
        ImageProvider imageProvider = _createImageProviderFromKey(
          imageKey,
          context,
          number,
        );
        return Expanded(
          child: ComicImage(
            image: imageProvider,
            fit: BoxFit.contain,
            onInit: (state) => imageStates.add(state),
            onDispose: (state) => imageStates.remove(state),
          ),
        );
      }).toList();
    }

    return axis == Axis.vertical
        ? Column(children: imageWidgets)
        : Row(children: imageWidgets);
  }

  // ---------------- 書本翻頁 ----------------

  final _curlKey = GlobalKey();
  late final AnimationController _curl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 360),
  );
  ui.Image? _curlFront;
  ui.Image? _curlUnder;
  CurlDirection _curlDir = CurlDirection.left;
  int _curlGen = 0;

  bool get _bookTurn => !reader.dualSpanActive;

  // 跨兩屏翻頁：紙繞著兩屏之間的轉軸從一個螢幕翻到另一個螢幕
  static Duration get _flipDuration => pageTurnDuration(440);
  bool _flipCross = false;
  bool _flipForward = true;
  Map<String, Object?>? _pendingFlip;
  Future<void>? _otherShown;

  bool get _canFlip =>
      DualScreen.canHingeFlip && !reader.dualSpanActive;

  /// 雙屏：拍下主畫面，換到 [page]（另一個螢幕的新頁帶著翻頁指令送過去），
  /// 再兩邊各翻一半。拍不到畫面時回傳 null。
  Future<void>? _flipToPage(int page) {
    final current = controller.page?.round() ?? reader.page;
    if (page == current || isImageZoomed) return null;
    final boundary = _curlKey.currentContext?.findRenderObject();
    if (boundary is! RenderRepaintBoundary || !boundary.hasSize) return null;
    if (_curl.isAnimating) _endCurl();
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final ui.Image old;
    try {
      old = boundary.toImageSync(pixelRatio: dpr);
    } catch (_) {
      return null;
    }
    final forward = page > current;
    final gen = ++_curlGen;
    setState(() {
      _flipCross = true;
      _flipForward = forward;
      _curlFront = old; // 舊頁
      _curlUnder = null; // 新頁（拍到之前先整個蓋著舊頁）
    });
    _curl.value = 0;
    _otherShown = null;
    // 往後翻：放後一頁那個螢幕的紙翻到放前一頁的螢幕；往前翻相反
    _pendingFlip = DualScreen.flipArgs(
      otherIsSource: forward == reader.dualMainFirst,
      duration: _flipDuration,
    );
    controller.jumpToPage(page);
    if (_pendingFlip != null) _syncDualScreen(); // 換頁時沒送到的話補送
    _pendingFlip = null;
    final shown = _otherShown;
    final done = Completer<void>();
    Future<void> run() async {
      try {
        await WidgetsBinding.instance.endOfFrame;
        if (!mounted || gen != _curlGen) return;
        final b = _curlKey.currentContext?.findRenderObject();
        if (b is RenderRepaintBoundary && b.hasSize) {
          final fresh = b.toImageSync(pixelRatio: dpr);
          setState(() => _curlUnder = fresh);
        }
        // 等另一個螢幕收到新頁再一起開始
        if (shown != null) {
          await shown.timeout(const Duration(milliseconds: 800), onTimeout: () {});
        }
        await Future.delayed(const Duration(milliseconds: 40));
        if (!mounted || gen != _curlGen) return;
        await _curl
            .animateTo(1, duration: _flipDuration, curve: Curves.easeInOut)
            .orCancel;
      } on TickerCanceled {
        // 又翻了一頁：新的動畫接手
      } finally {
        if (mounted && gen == _curlGen) {
          setState(() {
            _flipCross = false;
            _endCurl();
          });
        }
        done.complete();
      }
    }

    unawaited(run());
    return done.future;
  }

  CurlDirection get _curlDirection => switch (reader.mode) {
        ReaderMode.galleryRightToLeft => CurlDirection.right,
        ReaderMode.galleryTopToBottom => CurlDirection.up,
        _ => CurlDirection.left,
      };

  void _endCurl() {
    _curl.stop();
    final f = _curlFront, u = _curlUnder;
    _curlFront = null;
    _curlUnder = null;
    if (f != null || u != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        f?.dispose();
        u?.dispose();
      });
    }
  }

  /// 拍下目前畫面，換到 [page]，再讓舊的那頁像書頁一樣翻走（往回翻則是新的
  /// 那頁翻回來蓋上）。拍不到畫面時回傳 null，照原本的方式滑過去。
  Future<void>? _curlToPage(int page) {
    final current = controller.page?.round() ?? reader.page;
    if (page == current || isImageZoomed) return null;
    final boundary = _curlKey.currentContext?.findRenderObject();
    if (boundary is! RenderRepaintBoundary || !boundary.hasSize) return null;
    if (_curl.isAnimating) _endCurl();
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final ui.Image old;
    try {
      old = boundary.toImageSync(pixelRatio: dpr);
    } catch (_) {
      return null;
    }
    final forward = page > current;
    final gen = ++_curlGen;
    _curlDir = _curlDirection;
    setState(() {
      _flipCross = false;
      if (forward) {
        // 舊頁翻走，露出底下已經換好的新頁
        _curlFront = old;
        _curlUnder = null;
      } else {
        // 先整個蓋住（顯示舊頁），等新頁畫好拍下來再讓它翻回來
        _curlFront = null;
        _curlUnder = old;
      }
    });
    _curl.value = forward ? 0 : 1;
    controller.jumpToPage(page);
    final done = Completer<void>();
    Future<void> run() async {
      try {
        if (!forward) {
          await WidgetsBinding.instance.endOfFrame;
          if (!mounted) return;
          final b = _curlKey.currentContext?.findRenderObject();
          if (gen != _curlGen) return;
          if (b is RenderRepaintBoundary && b.hasSize) {
            final fresh = b.toImageSync(pixelRatio: dpr);
            setState(() => _curlFront = fresh);
          }
          await _curl.animateTo(0, curve: Curves.easeInOutCubic, duration: pageTurnDuration(360)).orCancel;
        } else {
          await _curl.animateTo(1, curve: Curves.easeInOutCubic, duration: pageTurnDuration(360)).orCancel;
        }
      } on TickerCanceled {
        // 又翻了一頁：新的動畫接手
      } finally {
        if (mounted && gen == _curlGen) setState(_endCurl);
        done.complete();
      }
    }

    unawaited(run());
    return done.future;
  }

  Widget _buildCurlOverlay() {
    if (_flipCross) {
      final old = _curlFront, fresh = _curlUnder;
      Widget image(ui.Image? i) => i == null
          ? ColoredBox(color: reader.readerBackgroundColor)
          : RawImage(image: i, fit: BoxFit.fill, filterQuality: FilterQuality.medium);
      return Positioned.fill(
        child: IgnorePointer(
          child: HingeFlip(
            progress: _curl,
            // 轉軸在朝向另一個螢幕的那一邊
            hinge: DualScreen.otherEdge(reader.dualTurns),
            // 主畫面放後一頁時，往後翻是紙從這裡翻走；放前一頁時相反
            source: _flipForward != reader.dualMainFirst,
            oldChild: image(old),
            newChild: fresh == null ? null : image(fresh),
          ),
        ),
      );
    }
    return Positioned.fill(
      child: IgnorePointer(
        child: AnimatedBuilder(
          animation: _curl,
          builder: (context, _) => CustomPaint(
            painter: PageCurlPainter(
              front: _curlFront,
              under: _curlUnder,
              progress: _curl.value,
              direction: _curlDir,
              paper: Color.lerp(reader.readerBackgroundColor, Colors.white, 0.6)!,
            ),
          ),
        ),
      ),
    );
  }

  @override
  Future<void> animateToPage(int page) {
    // Unmounted pager, e.g. while a chapter that failed to load shows its error.
    if (!controller.hasClients) return Future.value();
    // 一次翻兩頁：書本翻頁動畫（雙屏攤開時紙從一個螢幕翻到另一個）
    // 翻頁動畫選「滑動」時，一次翻兩頁也用滑動
    final slideStyle = reader.effectiveSetting('pageTurnStyle') == 'slide';
    if (reader._twoPageTurn && !reader._slideNextTurn && !slideStyle) {
      if (_canFlip) {
        final flip = _flipToPage(page);
        if (flip != null) return flip;
      }
      if (_bookTurn) {
        final curl = _curlToPage(page);
        if (curl != null) return curl;
      }
      // 沒辦法翻頁動畫時（例如放大中）直接換頁
      controller.jumpToPage(page);
      return Future.value();
    }
    // 一次翻一頁：原本的滑動動畫
    final current = controller.page?.round() ?? reader.page;
    if ((page - current).abs() > 1) {
      controller.jumpToPage(page > current ? page - 1 : page + 1);
    }
    return controller.animateToPage(
      page,
      duration: pageTurnDuration(200),
      curve: Curves.ease,
    );
  }

  @override
  void toPage(int page) {
    if (!controller.hasClients) return;
    controller.jumpToPage(page);
  }

  @override
  bool turnPage(bool forward) => false; // gallery 用默认按页码翻页

  @override
  bool jumpToChapter(int chapter, {bool toLastPage = false}) => false; // gallery keyed by chapter; uses the default remount path

  @override
  void syncAutoScroll() {} // gallery always turns pages on the reader's countdown

  @override
  bool get isImageZoomed {
    // 每页各自一个 PhotoViewController，取当前页的判断缩放；评论页等无控制器视为未缩放。
    final controller = photoViewControllers[reader.page];
    final scale = controller?.scale;
    if (scale == null) return false;
    // 与本页的初始缩放（fit/铺满屏幕时为 covered，非 1.0）比较，铺满屏幕模式下
    // 静止态就大于 1 也不误判为放大。
    final initial = controller!.getInitialScale?.call() ?? 1.0;
    return scale > initial * 1.01;
  }

  @override
  void handleDoubleTap(Offset location) {
    if (reader.effectiveSetting('quickCollectImage') == 'DoubleTap') {
      context.readerScaffold.addImageFavorite();
      return;
    }
    // 评论页等非图片页没有对应的 PhotoViewController，置空保护避免空指针
    var controller = photoViewControllers[reader.page];
    controller?.onDoubleClick?.call();
  }

  @override
  void handleLongPressDown(Offset location) {
    if (!reader.effectiveSetting('enableLongPressToZoom') || fingers != 1) {
      return;
    }
    var photoViewController = photoViewControllers[reader.page];
    if (photoViewController == null) return;
    double target = photoViewController.getInitialScale!.call()! * 1.75;
    var size = reader.size;
    Offset zoomPosition;
    if (reader.effectiveSetting('longPressZoomPosition') != 'center') {
      zoomPosition = Offset(
        size.width / 2 - location.dx,
        size.height / 2 - location.dy,
      );
    } else {
      zoomPosition = Offset(0, 0);
    }
    photoViewController.animateScale?.call(target, zoomPosition);
    isLongPressing = true;
  }

  @override
  void handleLongPressUp(Offset location) {
    if (!reader.effectiveSetting('enableLongPressToZoom') || !isLongPressing) {
      return;
    }
    var photoViewController = photoViewControllers[reader.page];
    if (photoViewController == null) {
      isLongPressing = false;
      return;
    }
    double target = photoViewController.getInitialScale!.call()!;
    photoViewController.animateScale?.call(target);
    isLongPressing = false;
  }

  Timer? keyRepeatTimer;

  @override
  void handleKeyEvent(KeyEvent event) {
    bool? forward;
    if (reader.mode == ReaderMode.galleryLeftToRight &&
        event.logicalKey == LogicalKeyboardKey.arrowRight) {
      forward = true;
    } else if (reader.mode == ReaderMode.galleryRightToLeft &&
        event.logicalKey == LogicalKeyboardKey.arrowLeft) {
      forward = true;
    } else if (reader.mode == ReaderMode.galleryTopToBottom &&
        event.logicalKey == LogicalKeyboardKey.arrowDown) {
      forward = true;
    } else if (reader.mode == ReaderMode.galleryTopToBottom &&
        event.logicalKey == LogicalKeyboardKey.arrowUp) {
      forward = false;
    } else if (reader.mode == ReaderMode.galleryLeftToRight &&
        event.logicalKey == LogicalKeyboardKey.arrowLeft) {
      forward = false;
    } else if (reader.mode == ReaderMode.galleryRightToLeft &&
        event.logicalKey == LogicalKeyboardKey.arrowRight) {
      forward = false;
    }
    if (event is KeyDownEvent) {
      if (keyRepeatTimer != null) {
        keyRepeatTimer!.cancel();
        keyRepeatTimer = null;
      }
      if (forward == true) {
        reader.turnByArrowKey(true);
      } else if (forward == false) {
        reader.turnByArrowKey(false);
      }
    }
    if (event is KeyRepeatEvent && keyRepeatTimer == null) {
      keyRepeatTimer = Timer.periodic(
        reader.enablePageAnimation(reader.cid, reader.type)
            ? const Duration(milliseconds: 200)
            : const Duration(milliseconds: 50),
        (timer) {
          if (!mounted) {
            timer.cancel();
            return;
          } else if (forward == true) {
            reader.turnByArrowKey(true);
          } else if (forward == false) {
            reader.turnByArrowKey(false);
          }
        },
      );
    }
    if (event is KeyUpEvent && keyRepeatTimer != null) {
      keyRepeatTimer!.cancel();
      keyRepeatTimer = null;
    }
  }

  @override
  bool handleOnTap(Offset location) {
    return false;
  }

  @override
  Future<Uint8List?> getImageByOffset(Offset offset) async {
    ReaderImageProvider? provider;
    for (var imageState in imageStates) {
      if ((imageState as _ComicImageState).containsPoint(offset)) {
        provider = imageState.widget.image as ReaderImageProvider;
      }
    }
    if (provider == null) return null;
    if (provider.imageKey.startsWith("file://")) {
      return await File(provider.imageKey.substring(7)).readAsBytes();
    } else {
      final cache = await CacheManager().findCache(
        "${provider.imageKey}@${provider.sourceKey}@${provider.cid}@${provider.eid}",
      );
      return cache?.readAsBytes();
    }
  }

  @override
  String? getImageKeyByOffset(Offset offset) {
    var range = getCurrentPageImageRange();
    if (range == null) return null;

    var (startIndex, endIndex) = range;
    int actualImageCount = endIndex - startIndex;

    if (actualImageCount == 1) {
      return reader.images![startIndex];
    }

    for (var imageState in imageStates) {
      if ((imageState as _ComicImageState).containsPoint(offset)) {
        var imageKey =
            (imageState.widget.image as ReaderImageProvider).imageKey;
        int index = reader.images!.indexOf(imageKey);
        if (index >= startIndex && index < endIndex) {
          return imageKey;
        }
      }
    }

    return reader.images![startIndex];
  }
}

/// 跨屏模式下主畫面的一頁：只畫圖片落在這個螢幕上的那一段。
class _SpanPage extends StatefulWidget {
  const _SpanPage({
    required this.provider,
    required this.background,
    required this.mainRect,
  });

  final ImageProvider provider;

  final Color background;

  /// 圖片在主畫面上的位置（邏輯像素），由圖片原始大小算出。
  final Rect? Function(Size imageSize) mainRect;

  @override
  State<_SpanPage> createState() => _SpanPageState();
}

class _SpanPageState extends State<_SpanPage> {
  ImageStream? _stream;
  ImageInfo? _info;
  Object? _error;
  late final _listener = ImageStreamListener(
    (info, _) {
      if (!mounted) {
        info.dispose();
        return;
      }
      setState(() {
        _info?.dispose();
        _info = info;
        _error = null;
      });
    },
    onError: (error, _) {
      if (mounted) setState(() => _error = error);
    },
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _resolve();
  }

  @override
  void didUpdateWidget(_SpanPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.provider != widget.provider) _resolve();
  }

  void _resolve() {
    final stream = widget.provider.resolve(createLocalImageConfiguration(context));
    if (stream.key == _stream?.key) return;
    _stream?.removeListener(_listener);
    _stream = stream..addListener(_listener);
  }

  @override
  void dispose() {
    _stream?.removeListener(_listener);
    _info?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    Widget child;
    final info = _info;
    if (_error != null) {
      child = Center(
        child: Text(
          _error.toString(),
          style: const TextStyle(color: Colors.white70),
          textAlign: TextAlign.center,
        ),
      );
    } else if (info == null) {
      child = const Center(child: CircularProgressIndicator());
    } else {
      final size = Size(
        info.image.width.toDouble(),
        info.image.height.toDouble(),
      );
      final rect = widget.mainRect(size);
      child = rect == null
          ? RawImage(image: info.image, fit: BoxFit.contain)
          : Stack(
              children: [
                AnimatedPositioned.fromRect(
                  duration: const Duration(milliseconds: 120),
                  rect: rect,
                  child: RawImage(
                    image: info.image,
                    fit: BoxFit.fill,
                    filterQuality: FilterQuality.medium,
                  ),
                ),
              ],
            );
    }
    return ClipRect(
      child: ColoredBox(
        color: widget.background,
        child: SizedBox.expand(child: child),
      ),
    );
  }
}

/// The images of a multi-image gallery page in the order they are laid out,
/// each with its 1-based number in the chapter. Right-to-left reading lays
/// them out reversed, but every image keeps its own number: translations
/// and custom image processing are addressed by it.
List<(String, int)> galleryPageOrder(
  List<String> imageKeys,
  int startIndex, {
  required bool rightToLeft,
}) {
  final order = [
    for (var i = 0; i < imageKeys.length; i++)
      (imageKeys[i], startIndex + i + 1),
  ];
  return rightToLeft ? order.reversed.toList() : order;
}
