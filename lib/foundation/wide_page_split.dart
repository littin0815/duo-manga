import 'dart:ui' show Size;

/// How the reader cuts a landscape page (usually a two-page spread) into two
/// halves. The vertical continuous reader stacks them top to bottom, so each
/// half is laid out at the full column width instead of the whole spread
/// shrinking to it; the gallery gives each half a screen. Stored as the
/// `splitWidePages` reader setting.
enum WidePageSplit {
  off,

  /// Right half first (on top, or the earlier screen): the order of
  /// right-to-left comics.
  rightFirst,

  /// Left half first.
  leftFirst;

  /// [auto] is what the default 'auto' means where the page is shown: the
  /// gallery follows the reading direction with two screens side by side;
  /// elsewhere nothing is cut.
  static WidePageSplit fromSetting(
    Object? value, {
    WidePageSplit auto = off,
  }) => switch (value) {
    'auto' => auto,
    'rightFirst' => rightFirst,
    'leftFirst' => leftFirst,
    _ => off,
  };

  /// Whether a page of [imageSize] is cut. Only landscape pages are; a square
  /// or portrait page is a single page however it was scanned.
  bool appliesTo(Size imageSize) =>
      this != off && imageSize.width > imageSize.height;

  /// The aspect ratio the page takes in the column: two halves stacked.
  Size layoutSize(Size imageSize) => appliesTo(imageSize)
      ? Size(imageSize.width / 2, imageSize.height * 2)
      : imageSize;
}
