import 'package:flutter/widgets.dart';

/// 格子拖曳排序時，被擠開的格子從舊位置滑到新位置（不要瞬間跳過去）。
///
/// 用法：每格包一個，[key] 用那本書的 id（GridView 要給 findChildIndexCallback，
/// 換位置時才會沿用同一個 State）；[slot] 回傳第幾格的左上角位置。
class ReorderSlide extends StatefulWidget {
  const ReorderSlide({
    required super.key,
    required this.index,
    required this.slot,
    required this.child,
  });

  final int index;
  final Offset Function(int index) slot;
  final Widget child;

  @override
  State<ReorderSlide> createState() => _ReorderSlideState();
}

class _ReorderSlideState extends State<ReorderSlide>
    with SingleTickerProviderStateMixin {
  late final _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 200),
  );
  Offset _from = Offset.zero;

  Offset get _current =>
      Offset.lerp(_from, Offset.zero, Curves.easeOutCubic.transform(_c.value))!;

  @override
  void didUpdateWidget(ReorderSlide old) {
    super.didUpdateWidget(old);
    if (old.index == widget.index) return;
    // 從目前畫面上的位置（可能還在上一段動畫中）滑到新的格子
    _from = widget.slot(old.index) - widget.slot(widget.index) + _current;
    if (WidgetsBinding
        .instance.platformDispatcher.accessibilityFeatures.disableAnimations) {
      _from = Offset.zero;
      return;
    }
    _c.forward(from: 0);
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _c,
      builder: (context, child) => Transform.translate(
        offset: _c.isAnimating ? _current : Offset.zero,
        child: child,
      ),
      child: widget.child,
    );
  }
}

/// 按下去縮一點、放開彈回，讓人知道有按到（沒有水波紋的地方用，例如下方螢幕）。
class PressScale extends StatefulWidget {
  const PressScale({super.key, required this.child});

  final Widget child;

  @override
  State<PressScale> createState() => _PressScaleState();
}

class _PressScaleState extends State<PressScale> {
  bool _down = false;

  void _set(bool v) {
    if (_down != v) setState(() => _down = v);
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerDown: (_) => _set(true),
      onPointerUp: (_) => _set(false),
      onPointerCancel: (_) => _set(false),
      child: AnimatedScale(
        scale: _down ? 0.97 : 1.0,
        duration: const Duration(milliseconds: 100),
        curve: Curves.easeOut,
        child: widget.child,
      ),
    );
  }
}

/// MaxCrossAxisExtent 格子第 [index] 格的左上角（和 GridView 算法一樣）。
Offset gridSlot({
  required int index,
  required double width,
  required double maxExtent,
  required double crossGap,
  required double mainGap,
  required double aspect,
  double padLeft = 0,
  double padTop = 0,
  double padRight = 0,
}) {
  final cross = (width - padLeft - padRight).clamp(1.0, double.infinity);
  final count = (cross / (maxExtent + crossGap)).ceil().clamp(1, 1000);
  final w = (cross - crossGap * (count - 1)) / count;
  final h = w / aspect;
  final row = index ~/ count, col = index % count;
  return Offset(padLeft + col * (w + crossGap), padTop + row * (h + mainGap));
}
