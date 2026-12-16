import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:venera/novel/novel_models.dart';

/// 版面設定。
class NovelStyle {
  const NovelStyle({
    required this.fontSize,
    required this.lineHeight,
    required this.paragraphSpacing,
    required this.margin,
    required this.textColor,
    required this.background,
    required this.vertical,
    required this.cjk,
    this.columnsLtr = false,
  });

  /// 直排時欄由左往右排（閱讀方向選「左到右」）；預設由右往左。
  final bool columnsLtr;

  final double fontSize;

  /// 行高（字級的倍數）；直排時是「欄寬」的倍數。
  final double lineHeight;

  /// 段落之間多空的距離（字級的倍數）。
  final double paragraphSpacing;
  final EdgeInsets margin;
  final Color textColor;
  final Color background;
  final bool vertical;

  /// 中日文：段首縮排兩個全形空白、左右對齊。
  final bool cjk;

  Color get subColor => textColor.withValues(alpha: 0.45);

  TextStyle get text => TextStyle(
        fontSize: fontSize,
        height: lineHeight,
        color: textColor,
        fontFamilyFallback: const ['Noto Sans CJK TC', 'Noto Sans CJK SC'],
      );

  TextStyle get heading => text.copyWith(
        fontSize: fontSize * 1.25,
        fontWeight: FontWeight.bold,
      );

  /// 版面大小或樣式變了就要重新分頁。文字顏色也要算進去：橫排的段落是整段
  /// 排好留著重畫的，顏色就在裡面，換配色不重排會留著舊顏色。
  String signature(Size size) =>
      '${size.width.round()}x${size.height.round()}|$fontSize|$lineHeight|'
      '$paragraphSpacing|$margin|$vertical|$cjk|$columnsLtr|'
      '${textColor.toARGB32()}';
}

sealed class PageOp {}

/// 橫排：畫 [painter] 的第 [srcTop]..[srcBottom] 這一條，到頁面的 [dy]。
class TextSliceOp extends PageOp {
  TextSliceOp(this.painter, this.srcTop, this.srcBottom, this.dx, this.dy,
      this.textStart, this.prefix);

  final TextPainter painter;

  /// [painter] 裡第 [prefix] 個字（前面是段首縮排）在這一段裡的位置；朗讀高亮用。
  final int textStart;
  final int prefix;
  final double srcTop;
  final double srcBottom;
  final double dx;
  final double dy;
}

/// 直排：一個字（或一串要轉 90 度的英數字）。
class GlyphOp extends PageOp {
  GlyphOp(this.text, this.x, this.y, this.cell,
      {this.rotate = false, this.bold = false, this.offset = 0, this.length = 1});

  final String text;

  /// 這個字在這一段裡的位置與長度（朗讀高亮用）。
  final int offset;
  final int length;

  /// 欄的左邊、這個字格的上緣。
  final double x;
  final double y;

  /// 這個字占的高度。
  final double cell;
  final bool rotate;
  final bool bold;
}

/// 插圖：整頁，或放在 [rect] 裡（同一頁上面已經有標題之類的字）。
class ImageOp extends PageOp {
  ImageOp(this.path, [this.rect]);

  final String path;
  final Rect? rect;
}

/// 頁面上已經有字、剩下的空間至少占這麼多時，插圖直接放在剩下的空間，不另起一頁。
const _imageShareRatio = 0.6;

class NovelPage {
  NovelPage(this.start);

  /// 這一頁第一個字在這一段（section）裡的位置。
  final int start;
  final ops = <PageOp>[];

  bool get isEmpty => ops.isEmpty;

  String? get image {
    for (final op in ops) {
      if (op is ImageOp) return op.path;
    }
    return null;
  }
}

/// 一段內容排好的結果。
class SectionLayout {
  SectionLayout(this.pages, this._painters);

  final List<NovelPage> pages;
  final List<TextPainter> _painters;

  /// [offset] 在哪一頁。
  int pageOf(int offset) {
    for (var i = pages.length - 1; i >= 0; i--) {
      if (pages[i].start <= offset) return i;
    }
    return 0;
  }

  void dispose() {
    for (final p in _painters) {
      p.dispose();
    }
    _painters.clear();
  }
}

/// 每個區塊在這一段裡的起始字元位置（段落之間算一個換行）。
List<int> blockOffsets(List<NovelBlock> blocks) {
  final out = <int>[];
  var pos = 0;
  for (final b in blocks) {
    out.add(pos);
    pos += switch (b) {
          HeadingBlock(:final text) => text.length,
          ParagraphBlock(:final text) => text.length,
          ImageBlock() => 1,
        } +
        1;
  }
  return out;
}

abstract class NovelLayout {
  /// 分頁。[sizes] 輪流使用（雙屏時是上螢幕、下螢幕的頁面大小）。
  static SectionLayout paginate(
    List<NovelBlock> blocks,
    List<Size> sizes,
    NovelStyle style,
  ) {
    return style.vertical
        ? _Vertical(blocks, sizes, style).run()
        : _Horizontal(blocks, sizes, style).run();
  }
}

class _Horizontal {
  _Horizontal(this.blocks, this.sizes, this.style);

  final List<NovelBlock> blocks;
  final List<Size> sizes;
  final NovelStyle style;
  final pages = <NovelPage>[];
  final painters = <TextPainter>[];

  late NovelPage page;
  late Rect area;
  late Size size;
  double y = 0;

  void newPage(int start) {
    page = NovelPage(start);
    pages.add(page);
    size = sizes[(pages.length - 1) % sizes.length];
    area = style.margin.deflateRect(Offset.zero & size);
    y = 0;
  }

  SectionLayout run() {
    final offsets = blockOffsets(blocks);
    newPage(0);
    for (var i = 0; i < blocks.length; i++) {
      final b = blocks[i];
      final start = offsets[i];
      switch (b) {
        case ImageBlock(:final path):
          if (!page.isEmpty &&
              page.image == null &&
              area.height - y >= area.height * _imageShareRatio) {
            // 上面只有標題（或一點點字）：圖放在剩下的空間
            page.ops.add(ImageOp(
                path, Rect.fromLTRB(8, area.top + y, size.width - 8, size.height - 8)));
          } else {
            if (!page.isEmpty) newPage(start);
            page.ops.add(ImageOp(path));
          }
          newPage(start + 1);
        case HeadingBlock(:final text):
          if (!page.isEmpty) y += style.fontSize * 1.2;
          _paragraph(text, start, style.heading, TextAlign.center, 0);
          y += style.fontSize * 0.8;
        case ParagraphBlock(:final text):
          _paragraph(
            text,
            start,
            style.text,
            style.cjk ? TextAlign.justify : TextAlign.left,
            style.cjk ? 2 : 0,
          );
          y += style.fontSize * style.paragraphSpacing;
      }
    }
    if (pages.length > 1 && pages.last.isEmpty) pages.removeLast();
    return SectionLayout(pages, painters);
  }

  /// [prefix] 是段首縮排幾個全形字。縮排用透明的全形字，不用全形空白：
  /// 兩端對齊會把行首的空白吃掉，第一行就沒有縮排、字距還被拉開。
  void _paragraph(String text, int start, TextStyle ts, TextAlign align, int prefix) {
    final painter = TextPainter(
      text: prefix == 0
          ? TextSpan(text: text, style: ts)
          : TextSpan(style: ts, children: [
              TextSpan(
                text: '國' * prefix,
                style: const TextStyle(color: Color(0x00000000)),
              ),
              TextSpan(text: text),
            ]),
      textAlign: align,
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: area.width);
    painters.add(painter);
    final lines = painter.computeLineMetrics();
    var top = 0.0;
    var sliceTop = 0.0;
    var sliceDy = y;
    for (var li = 0; li < lines.length; li++) {
      final h = lines[li].height;
      if (y + h > area.height + 0.5 && (y > 0 || !page.isEmpty)) {
        // 這一行放不下：先把已經排的那一截放進這一頁，換頁
        if (top > sliceTop) {
          page.ops.add(TextSliceOp(
              painter, sliceTop, top, area.left, area.top + sliceDy, start, prefix));
        }
        final pos = painter.getPositionForOffset(Offset(1, top + h / 2)).offset;
        final cut = math.max(0, pos - prefix);
        final width = area.width;
        newPage(start + cut);
        if ((area.width - width).abs() > 0.5) {
          // 下一頁在另一個螢幕、寬度不同：剩下的部分照新寬度重新斷行，
          // 不然沿用上一頁的斷行，行尾會超出畫面
          if (cut < text.length) {
            _paragraph(text.substring(cut), start + cut, ts, align, 0);
          }
          return;
        }
        sliceTop = top;
        sliceDy = 0;
      }
      top += h;
      y += h;
    }
    if (top > sliceTop) {
      page.ops.add(TextSliceOp(
          painter, sliceTop, top, area.left, area.top + sliceDy, start, prefix));
    }
  }
}

class _Vertical {
  _Vertical(this.blocks, this.sizes, this.style);

  final List<NovelBlock> blocks;
  final List<Size> sizes;
  final NovelStyle style;
  final pages = <NovelPage>[];
  final painters = <TextPainter>[];

  late NovelPage page;
  late Rect area;
  late double cell;
  late double colW;
  late int rows;
  late int cols;
  int col = 0;
  double row = 0;
  bool colUsed = false;

  final _measure = <String, double>{};

  late Size size;

  void newPage(int start) {
    page = NovelPage(start);
    pages.add(page);
    size = sizes[(pages.length - 1) % sizes.length];
    area = style.margin.deflateRect(Offset.zero & size);
    cell =style.fontSize * 1.04;
    colW = style.fontSize * style.lineHeight;
    rows = math.max(4, (area.height / cell).floor());
    cols = math.max(2, (area.width / colW).floor());
    col = 0;
    row = 0;
    colUsed = false;
  }

  void newColumn(int nextStart) {
    col++;
    row = 0;
    colUsed = false;
    if (col >= cols) newPage(nextStart);
  }

  /// 第 [c] 欄（0 是第一欄：預設最右邊，[NovelStyle.columnsLtr] 時最左邊）的左緣。
  double colX(int c) => style.columnsLtr
      ? area.left + c * colW + (colW - style.fontSize) / 2
      : area.right - (c + 1) * colW + (colW - style.fontSize) / 2;

  SectionLayout run() {
    final offsets = blockOffsets(blocks);
    newPage(0);
    for (var i = 0; i < blocks.length; i++) {
      final b = blocks[i];
      final start = offsets[i];
      switch (b) {
        case ImageBlock(:final path):
          final used = (col + (colUsed ? 1 : 0)) * colW;
          if (!page.isEmpty &&
              page.image == null &&
              area.width - used >= area.width * _imageShareRatio) {
            // 前面只有標題（或一點點字）：圖放在剩下的欄位
            page.ops.add(ImageOp(
                path,
                style.columnsLtr
                    ? Rect.fromLTRB(area.left + used, 8, size.width - 8, size.height - 8)
                    : Rect.fromLTRB(8, 8, area.right - used, size.height - 8)));
          } else {
            if (!page.isEmpty) newPage(start);
            page.ops.add(ImageOp(path));
          }
          newPage(start + 1);
        case HeadingBlock(:final text):
          if (!page.isEmpty) {
            if (colUsed) newColumn(start);
            if (!page.isEmpty) newColumn(start); // 標題前空一欄
          }
          _text(text, start, bold: true, indent: 1);
          if (colUsed) newColumn(start + text.length);
          if (!page.isEmpty) newColumn(start + text.length); // 標題後空一欄
        case ParagraphBlock(:final text):
          if (colUsed) newColumn(start);
          _text(text, start, indent: style.cjk ? 2 : 0);
      }
    }
    if (pages.length > 1 && pages.last.isEmpty) pages.removeLast();
    return SectionLayout(pages, painters);
  }

  void _text(String text, int start, {bool bold = false, int indent = 0}) {
    row = indent.toDouble();
    final tokens = _tokenize(text);
    for (final (s, index, rotate) in tokens) {
      var h = rotate ? _width(s) / cell : 1.0;
      h = (h * 2).ceil() / 2; // 半格為單位
      if (rotate && h > rows) {
        // 太長的英文字串拆成單字元
        for (var k = 0; k < s.length; k++) {
          _place(s[k], start + index + k, 0.5, true, bold);
        }
        continue;
      }
      _place(s, start + index, h, rotate, bold);
    }
    colUsed = true;
  }

  void _place(String s, int offset, double h, bool rotate, bool bold) {
    if (row + h > rows + 0.01) {
      // 行首禁則：句讀、右括號可以吊在上一欄的最後面
      final hang = !rotate && row <= rows && _closing.contains(s);
      if (!hang) {
        newColumn(offset);
      }
    }
    page.ops.add(GlyphOp(
      _verticalForm(s),
      colX(col),
      area.top + row * cell,
      h * cell,
      rotate: rotate,
      bold: bold,
      offset: offset,
      length: s.length,
    ));
    colUsed = true;
    row += h;
  }

  double _width(String s) => _measure.putIfAbsent(s, () {
        final p = TextPainter(
          text: TextSpan(text: s, style: style.text.copyWith(height: 1)),
          textDirection: TextDirection.ltr,
        )..layout();
        final w = p.width;
        p.dispose();
        return w;
      });

  /// 拆成（文字, 在段落裡的位置, 要不要轉 90 度）：半形英數字連成一串轉 90 度，
  /// 其他每個字一格。
  static List<(String, int, bool)> _tokenize(String text) {
    final out = <(String, int, bool)>[];
    final runes = text.runes.toList();
    var pos = 0; // UTF-16 位置
    var i = 0;
    while (i < runes.length) {
      final r = runes[i];
      if (_isHalfWidth(r)) {
        final startPos = pos;
        final buf = StringBuffer();
        while (i < runes.length && _isHalfWidth(runes[i])) {
          final ch = String.fromCharCode(runes[i]);
          buf.write(ch);
          pos += ch.length;
          i++;
        }
        final s = buf.toString();
        // 一兩個數字（例如「第3章」）直接直立擺，不轉
        if (s.trim().isEmpty) continue;
        if (s.length <= 2 && RegExp(r'^[0-9]+$').hasMatch(s)) {
          out.add((s, startPos, false));
        } else {
          out.add((s, startPos, true));
        }
        continue;
      }
      final ch = String.fromCharCode(r);
      out.add((ch, pos, false));
      pos += ch.length;
      i++;
    }
    return out;
  }

  static bool _isHalfWidth(int r) => r >= 0x20 && r < 0x7F;

  static const _closing = '，。、：；！？」』）】》〉…’”︐︑︒︓︔︕︖﹂﹄︶︼︾﹀';

  static const _vertical = {
    '，': '︐', '、': '︑', '。': '︒', '：': '︓', '；': '︔', '！': '︕',
    '？': '︖', '「': '﹁', '」': '﹂', '『': '﹃', '』': '﹄', '（': '︵',
    '）': '︶', '【': '︻', '】': '︼', '《': '︽', '》': '︾', '〈': '︿',
    '〉': '﹀', '…': '︙', '—': '︱', '─': '︱', '“': '﹁', '”': '﹂',
    '‘': '﹃', '’': '﹄', '〔': '︹', '〕': '︺', '｛': '︷', '｝': '︸',
    '～': '︴', '〜': '︴', '_': '︳', '＿': '︳',
  };

  static String _verticalForm(String s) => _vertical[s] ?? s;
}

/// 把一頁畫出來（主畫面和另一個螢幕都用這個，保證一模一樣）。
class NovelPainter {
  NovelPainter(this.style);

  final NovelStyle style;
  final _glyphs = <String, TextPainter>{};

  TextPainter _glyph(String s, bool bold) {
    final key = '${bold ? 'b' : 'n'}$s';
    return _glyphs.putIfAbsent(key, () {
      return TextPainter(
        text: TextSpan(
          text: s,
          style: style.text.copyWith(
            height: 1,
            fontWeight: bold ? FontWeight.bold : null,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
    });
  }

  void paint(
    Canvas canvas,
    Size size,
    NovelPage? page, {
    Map<String, ui.Image> images = const {},
    String footerLeft = '',
    String footerRight = '',
    (int, int)? highlight,
  }) {
    canvas.drawRect(Offset.zero & size, Paint()..color = style.background);
    if (page == null) return;
    if (highlight != null) _paintHighlight(canvas, page, highlight);
    for (final op in page.ops) {
      switch (op) {
        case TextSliceOp():
          canvas.save();
          canvas.clipRect(Rect.fromLTWH(
            op.dx - 2,
            op.dy,
            size.width,
            op.srcBottom - op.srcTop,
          ));
          op.painter.paint(canvas, Offset(op.dx, op.dy - op.srcTop));
          canvas.restore();
        case GlyphOp():
          final p = _glyph(op.text, op.bold);
          if (op.rotate) {
            canvas.save();
            // 轉 90 度：字的寬變成往下的長度，置中在欄裡
            canvas.translate(op.x + style.fontSize / 2 + p.height / 2, op.y);
            canvas.rotate(math.pi / 2);
            p.paint(canvas, Offset((op.cell - p.width) / 2, 0));
            canvas.restore();
          } else {
            p.paint(
              canvas,
              Offset(
                op.x + (style.fontSize - p.width) / 2,
                op.y + (op.cell - p.height) / 2,
              ),
            );
          }
        case ImageOp():
          final img = images[op.path];
          final area = op.rect ?? const EdgeInsets.all(8).deflateRect(Offset.zero & size);
          if (img == null) {
            final tp = TextPainter(
              text: TextSpan(text: '插圖載入中…', style: TextStyle(color: style.subColor, fontSize: 14)),
              textDirection: TextDirection.ltr,
            )..layout();
            tp.paint(canvas, area.center - Offset(tp.width / 2, tp.height / 2));
            tp.dispose();
          } else {
            final src = Size(img.width.toDouble(), img.height.toDouble());
            final fit = applyBoxFit(BoxFit.contain, src, area.size);
            final dst = Alignment.center.inscribe(fit.destination, area);
            canvas.drawImageRect(
              img,
              Offset.zero & src,
              dst,
              Paint()..filterQuality = FilterQuality.medium,
            );
          }
      }
    }
    if (page.image == null && (footerLeft.isNotEmpty || footerRight.isNotEmpty)) {
      final fs = math.max(10.0, style.fontSize * 0.55);
      final ts = TextStyle(color: style.subColor, fontSize: fs);
      final y = size.height - style.margin.bottom / 2 - fs / 2;
      if (footerLeft.isNotEmpty) {
        final tp = TextPainter(
          text: TextSpan(text: footerLeft, style: ts),
          textDirection: TextDirection.ltr,
          maxLines: 1,
          ellipsis: '…',
        )..layout(maxWidth: size.width * 0.6);
        tp.paint(canvas, Offset(style.margin.left, y));
        tp.dispose();
      }
      if (footerRight.isNotEmpty) {
        final tp = TextPainter(
          text: TextSpan(text: footerRight, style: ts),
          textDirection: TextDirection.ltr,
        )..layout();
        tp.paint(canvas, Offset(size.width - style.margin.right - tp.width, y));
        tp.dispose();
      }
    }
  }

  /// 朗讀中的那句（這一段裡的字元位置 [start, end)）底下畫一層淡淡的底色。
  void _paintHighlight(Canvas canvas, NovelPage page, (int, int) range) {
    final (hs, he) = range;
    // 用有顏色的底（像螢光筆），深色背景上灰色底看不出來
    final dark = style.background.computeLuminance() < 0.3;
    final paint = Paint()
      ..color = dark
          ? const Color(0xFF26A69A).withValues(alpha: 0.45)
          : const Color(0xFFFFD54F).withValues(alpha: 0.6);
    final radius = Radius.circular(style.fontSize * 0.2);
    for (final op in page.ops) {
      switch (op) {
        case TextSliceOp():
          final len = op.painter.plainText.length;
          final a = (hs - op.textStart + op.prefix).clamp(op.prefix, len);
          final b = (he - op.textStart + op.prefix).clamp(op.prefix, len);
          if (a >= b) continue;
          final boxes = op.painter.getBoxesForSelection(
            TextSelection(baseOffset: a, extentOffset: b),
            boxHeightStyle: ui.BoxHeightStyle.max,
          );
          for (final box in boxes) {
            // 只畫這一截（這一頁）有的行
            if (box.bottom <= op.srcTop + 0.5 || box.top >= op.srcBottom - 0.5) continue;
            final r = box.toRect().shift(Offset(op.dx, op.dy - op.srcTop));
            canvas.drawRRect(RRect.fromRectAndRadius(r, radius), paint);
          }
        case GlyphOp():
          if (op.offset >= he || op.offset + op.length <= hs) continue;
          final pad = style.fontSize * 0.12;
          canvas.drawRect(
            Rect.fromLTWH(op.x - pad, op.y, style.fontSize + pad * 2, op.cell),
            paint,
          );
        case ImageOp():
          break;
      }
    }
  }

  /// 頁面上 [pos] 這一點是這一段的第幾個字（點句子用）；點在空白處離字太遠回傳 null。
  int? offsetAt(NovelPage page, Offset pos) {
    final reach = style.fontSize * 1.2;
    int? best;
    var bestDist = double.infinity;
    for (final op in page.ops) {
      switch (op) {
        case TextSliceOp():
          final h = op.srcBottom - op.srcTop;
          final dy = pos.dy < op.dy ? op.dy - pos.dy : (pos.dy > op.dy + h ? pos.dy - op.dy - h : 0.0);
          if (dy > reach || dy >= bestDist) continue;
          final local = Offset(pos.dx - op.dx, (pos.dy - op.dy).clamp(0.0, h - 1) + op.srcTop);
          final p = op.painter.getPositionForOffset(local).offset;
          final len = op.painter.plainText.length;
          best = op.textStart + (p.clamp(op.prefix, math.max(op.prefix, len - 1)) - op.prefix).toInt();
          bestDist = dy;
        case GlyphOp():
          final r = Rect.fromLTWH(op.x, op.y, style.fontSize, op.cell);
          final dx = math.max(0.0, math.max(r.left - pos.dx, pos.dx - r.right));
          final dy = math.max(0.0, math.max(r.top - pos.dy, pos.dy - r.bottom));
          final d = math.sqrt(dx * dx + dy * dy);
          if (d > reach || d >= bestDist) continue;
          best = op.offset;
          bestDist = d;
        case ImageOp():
          break;
      }
    }
    return best;
  }

  /// 畫成圖（[scale] 是實際像素 ÷ 邏輯像素）。
  Future<ui.Image> render(
    Size size,
    double scale,
    NovelPage? page, {
    Map<String, ui.Image> images = const {},
    String footerLeft = '',
    String footerRight = '',
    (int, int)? highlight,
  }) {
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    canvas.scale(scale);
    paint(canvas, size, page,
        images: images,
        footerLeft: footerLeft,
        footerRight: footerRight,
        highlight: highlight);
    final picture = recorder.endRecording();
    final image = picture.toImage(
      (size.width * scale).round(),
      (size.height * scale).round(),
    );
    return image.whenComplete(picture.dispose);
  }

  void dispose() {
    for (final p in _glyphs.values) {
      p.dispose();
    }
    _glyphs.clear();
  }
}
