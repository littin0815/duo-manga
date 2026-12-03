import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

/// 螢幕的哪一邊（順時針：上、右、下、左）。
enum HingeEdge {
  top,
  right,
  bottom,
  left;

  /// 內容被 RotatedBox 順時針轉了 [quarterTurns] 次時，實體上的這一邊在內容裡
  /// 是哪一邊。
  HingeEdge inContent(int quarterTurns) =>
      HingeEdge.values[((index - quarterTurns) % 4 + 4) % 4];
}

/// 雙屏翻頁：一張紙繞著兩個螢幕之間的轉軸翻到另一個螢幕。兩個螢幕各畫自己
/// 那一半，用同一條時間軸 [progress]（0..1）：
/// - [source] 為 true：紙從這個螢幕翻走。前半段舊內容 [oldChild] 往轉軸立起來
///   收走，露出底下的新內容 [newChild]。
/// - [source] 為 false：紙翻到這個螢幕。後半段新內容從轉軸那邊倒下來蓋住舊內容。
///
/// [hinge] 是轉軸在這個元件裡的哪一邊。
class HingeFlip extends StatelessWidget {
  const HingeFlip({
    super.key,
    required this.progress,
    required this.hinge,
    required this.source,
    required this.oldChild,
    required this.newChild,
  });

  final Animation<double> progress;
  final HingeEdge hinge;
  final bool source;
  final Widget oldChild;
  final Widget? newChild;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: progress,
      builder: (context, _) {
        final t = progress.value.clamp(0.0, 1.0);
        final fresh = newChild;
        if (fresh == null) return oldChild;
        if (source && t >= 0.5) return fresh;
        if (!source && t <= 0.5) return oldChild;
        // s：0 平放在這個螢幕上，1 立起來（和螢幕垂直）
        final s = source ? t / 0.5 : 1 - (t - 0.5) / 0.5;
        final base = source ? fresh : oldChild;
        final sheet = source ? oldChild : fresh;
        final angle = s * math.pi / 2;
        // 遠離轉軸的那一邊往觀看者翹起來（透視下會變大一點）
        final m = Matrix4.identity()..setEntry(3, 2, 0.0006);
        final Alignment pivot;
        switch (hinge) {
          case HingeEdge.top:
            m.rotateX(-angle);
            pivot = Alignment.topCenter;
          case HingeEdge.bottom:
            m.rotateX(angle);
            pivot = Alignment.bottomCenter;
          case HingeEdge.left:
            m.rotateY(angle);
            pivot = Alignment.centerLeft;
          case HingeEdge.right:
            m.rotateY(-angle);
            pivot = Alignment.centerRight;
        }
        // 底下那頁：紙還蓋得多的時候比較暗（被擋住光）
        final shade = Color.fromRGBO(0, 0, 0, 0.32 * (1 - s));
        // 翻起來的紙越立越暗
        final dim = Color.fromRGBO(0, 0, 0, 0.5 * s);
        return ClipRect(
          child: Stack(
            fit: StackFit.expand,
            children: [
              base,
              IgnorePointer(child: ColoredBox(color: shade)),
              Transform(
                alignment: pivot,
                transform: m,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    sheet,
                    IgnorePointer(child: ColoredBox(color: dim)),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 書頁往哪邊翻走。
enum CurlDirection {
  /// 從右邊翻向左邊（由左到右閱讀的下一頁）。
  left,

  /// 從左邊翻向右邊（由右到左閱讀的下一頁）。
  right,

  /// 從下面翻向上面（由上到下閱讀的下一頁）。
  up,
}

/// 仿 iOS「書籍」的翻頁：[front] 是正在翻的那一頁，[progress] 0 是平放、
/// 1 是整頁翻走。翻起來的部分露出底下的 [under]（null 時透明，看得到下面的
/// 元件），翻起來的背面是紙色、透出一點反過來的字，摺線兩邊有陰影。
class PageCurlPainter extends CustomPainter {
  PageCurlPainter({
    required this.front,
    required this.under,
    required this.progress,
    required this.direction,
    required this.paper,
    this.drawFront,
    this.drawUnder,
  });

  final ui.Image? front;
  final ui.Image? under;
  final double progress;
  final CurlDirection direction;

  /// 紙張背面的顏色。
  final Color paper;

  /// 不用圖片時自己畫正在翻的那一頁（小說直接畫，比較清楚）。
  final void Function(Canvas canvas, Size size)? drawFront;

  /// 不用圖片時自己畫底下那一頁。
  final void Function(Canvas canvas, Size size)? drawUnder;

  /// 翻頁時頁角怎麼移動：[t] 0..1。
  static (Offset corner, Offset to) geometry(Size s, CurlDirection d, double t) {
    final w = s.width, h = s.height;
    // 頁角走一條往上（或往旁邊）拱起的弧線，摺線才會斜斜的，像真的紙
    final lift = math.sin(math.pi * t.clamp(0.0, 1.0));
    switch (d) {
      case CurlDirection.left:
        return (Offset(w, h), Offset(w - 2 * w * t, h - lift * h * 0.16));
      case CurlDirection.right:
        return (Offset(0, h), Offset(2 * w * t, h - lift * h * 0.16));
      case CurlDirection.up:
        return (Offset(w, h), Offset(w - lift * w * 0.16, h - 2 * h * t));
    }
  }

  void _drawImage(Canvas canvas, ui.Image image, Rect dst, {Paint? paint}) {
    canvas.drawImageRect(
      image,
      Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
      dst,
      paint ?? (Paint()..filterQuality = FilterQuality.medium),
    );
  }

  void _paintFront(Canvas canvas, Size size, Rect page, {Paint? paint}) {
    if (drawFront != null) {
      if (paint != null) {
        canvas.saveLayer(page, paint);
        drawFront!(canvas, size);
        canvas.restore();
      } else {
        drawFront!(canvas, size);
      }
    } else if (front != null) {
      _drawImage(canvas, front!, page, paint: paint);
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    final page = Offset.zero & size;
    final t = progress.clamp(0.0, 1.0);
    if (under != null) {
      _drawImage(canvas, under!, page);
    } else {
      drawUnder?.call(canvas, size);
    }
    if (t <= 0.0005) {
      _paintFront(canvas, size, page);
      return;
    }
    if (t >= 0.9995) return;

    final (c, p) = geometry(size, direction, t);
    final v = c - p;
    final len = v.distance;
    if (len < 0.5) {
      _paintFront(canvas, size, page);
      return;
    }
    final n = v / len; // 指向頁角
    final m = (c + p) / 2; // 摺線經過的點
    final perp = Offset(-n.dy, n.dx);
    final far = (size.width + size.height) * 4;

    // 摺線靠頁角那一邊（翻起來的部分）
    final half = Path()
      ..moveTo(m.dx + perp.dx * far, m.dy + perp.dy * far)
      ..lineTo(m.dx + perp.dx * far + n.dx * far, m.dy + perp.dy * far + n.dy * far)
      ..lineTo(m.dx - perp.dx * far + n.dx * far, m.dy - perp.dy * far + n.dy * far)
      ..lineTo(m.dx - perp.dx * far, m.dy - perp.dy * far)
      ..close();
    final pagePath = Path()..addRect(page);
    final folded = Path.combine(PathOperation.intersect, pagePath, half);
    final flat = Path.combine(PathOperation.difference, pagePath, half);

    // 對摺線鏡射：X' = X - 2((X-M)·n)n
    final d = 2 * (m.dx * n.dx + m.dy * n.dy);
    final mirror = Float64List.fromList([
      1 - 2 * n.dx * n.dx, -2 * n.dx * n.dy, 0, 0, //
      -2 * n.dx * n.dy, 1 - 2 * n.dy * n.dy, 0, 0, //
      0, 0, 1, 0, //
      d * n.dx, d * n.dy, 0, 1, //
    ]);
    final flap = folded.transform(mirror);

    // 1. 露出來的下一頁：靠摺線有一條陰影（被翻起來的紙擋住光）
    final shadowW = math.min(size.shortestSide * 0.12, len * 0.5 + 8);
    canvas.save();
    canvas.clipPath(folded);
    canvas.drawRect(
      page,
      Paint()
        ..shader = ui.Gradient.linear(
          m,
          m + n * shadowW,
          const [Color(0x59000000), Color(0x00000000)],
        ),
    );
    canvas.restore();

    // 2. 還平放的那部分
    canvas.save();
    canvas.clipPath(flat);
    _paintFront(canvas, size, page);
    // 翻起來的紙投在這一頁上的影子
    canvas.drawPath(
      flap.shift(-n * 3),
      Paint()
        ..color = const Color(0x40000000)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 10),
    );
    canvas.restore();

    // 3. 翻起來的背面：紙色、透出一點反過來的字、弧面的明暗
    canvas.save();
    canvas.clipPath(flap);
    canvas.drawRect(page.inflate(size.longestSide), Paint()..color = paper);
    canvas.save();
    canvas.transform(mirror);
    _paintFront(
      canvas,
      size,
      page,
      paint: Paint()..color = const Color(0x1F000000),
    );
    canvas.restore();
    final w = math.max(len / 2, 1.0);
    canvas.drawRect(
      page.inflate(size.longestSide),
      Paint()
        ..shader = ui.Gradient.linear(
          m,
          m - n * w,
          const [
            Color(0x33000000),
            Color(0x00000000),
            Color(0x2EFFFFFF),
            Color(0x14000000),
          ],
          const [0, 0.18, 0.55, 1],
        ),
    );
    canvas.restore();

    // 4. 摺線上一條細細的亮邊
    final edge = Path.combine(
      PathOperation.intersect,
      pagePath,
      Path()
        ..moveTo(m.dx + perp.dx * far, m.dy + perp.dy * far)
        ..lineTo(m.dx - perp.dx * far, m.dy - perp.dy * far)
        ..lineTo(m.dx - perp.dx * far - n.dx, m.dy - perp.dy * far - n.dy)
        ..lineTo(m.dx + perp.dx * far - n.dx, m.dy + perp.dy * far - n.dy)
        ..close(),
    );
    canvas.drawPath(edge, Paint()..color = const Color(0x22FFFFFF));
  }

  @override
  bool shouldRepaint(PageCurlPainter old) =>
      old.progress != progress ||
      !identical(old.front, front) ||
      !identical(old.under, under) ||
      old.direction != direction ||
      old.drawFront != drawFront ||
      old.drawUnder != drawUnder;
}
