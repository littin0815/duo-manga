import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:venera/components/components.dart';
import 'package:venera/foundation/app.dart';

/// 掌機手把在一般畫面的操作：
/// - A：確認（Flutter 預設就把 A 對應到「啟動」目前有焦點的按鈕）
/// - B：取消／返回上一層；已經在最上層時什麼都不做，不會退出 App
/// - 十字鍵：上下左右移動焦點（Flutter 預設）
/// - L / R：切換主畫面的分頁
/// - X：選到的漫畫的選單（等於長按）
///
/// 掛在 [HardwareKeyboard] 上，不靠焦點：焦點不在 App 裡任何元件上時也收得到。
/// 沒處理的 B 鍵會被 Android 轉成系統的「返回」，在最上層就會退出 App，
/// 所以 B 鍵一律在這裡處理掉。
class Gamepad {
  Gamepad._();

  static bool _installed = false;

  /// 優先處理的畫面（例如閱讀頁：B 鍵是下一頁）。最後加入的先處理，
  /// 回傳 true 表示處理掉了。
  static final _overrides = <bool Function(KeyEvent)>[];

  static void install() {
    if (_installed || !App.isAndroid) return;
    _installed = true;
    HardwareKeyboard.instance.addHandler(_onKey);
    GestureBinding.instance.pointerRouter.addGlobalRoute(_onPointer);
  }

  static void addOverride(bool Function(KeyEvent) handler) {
    _overrides.add(handler);
  }

  static void removeOverride(bool Function(KeyEvent) handler) {
    _overrides.remove(handler);
  }

  /// 最近一次操作是手把／按鍵（true）還是觸控（false）。焦點外框只在按鍵模式顯示。
  /// （Flutter 自己的 highlightMode 在這台掌機上按方向鍵不會切換，所以自己記。）
  static final keyMode = ValueNotifier<bool>(false);

  static void _onPointer(PointerEvent event) {
    if (event is PointerDownEvent) keyMode.value = false;
  }

  static bool _onKey(KeyEvent event) {
    if (event is KeyDownEvent) keyMode.value = true;
    for (final handler in _overrides.reversed.toList()) {
      if (handler(event)) return true;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.gameButtonB) {
      if (event is KeyDownEvent) _back();
      return true;
    }
    if (key == LogicalKeyboardKey.gameButtonX) {
      // X：選到的漫畫的選單（等於長按、點「⋯」）
      final ctx = FocusManager.instance.primaryFocus?.context;
      final tile = ctx?.findAncestorWidgetOfExactType<ComicTile>();
      if (tile == null) return false;
      if (event is KeyDownEvent) tile.onLongPress(ctx!);
      return true;
    }
    if (key == LogicalKeyboardKey.gameButtonLeft1 ||
        key == LogicalKeyboardKey.gameButtonRight1) {
      if (event is KeyDownEvent) {
        final delta = key == LogicalKeyboardKey.gameButtonLeft1 ? -1 : 1;
        final root = App.rootNavigatorKey.currentState;
        final pane = NaviPaneState.current;
        if (root == null || !root.canPop()) {
          pane?.switchPageBy(delta);
        } else if (pane != null && pane.onActionDialog) {
          // 切到「抽一本」開的抽卡對話框：先關掉它再接著切換
          root.maybePop().then((closed) {
            if (closed && !root.canPop()) pane.switchPageBy(delta);
          });
        }
        // 其他對話框、選單開著時不切換
      }
      return true;
    }
    return false;
  }

  /// 跟系統「返回」一樣一層一層退（對話框、詳情頁、多選模式…），
  /// 但到最上層就停，不退出 App。
  static void _back() {
    App.rootNavigatorKey.currentState?.maybePop();
  }
}

/// 十字鍵移動焦點。Flutter 預設只在同一個焦點範圍裡找下一個按鈕，主畫面的
/// 側邊欄和內容分屬不同範圍（內容在巢狀 Navigator 裡），按左走不到側邊欄。
/// 預設找不到時，往外一層一層的範圍找方向上最近的按鈕，但不會跑出目前最上層
/// 的頁面或對話框。
class GamepadDirectionalFocusAction extends DirectionalFocusAction {
  GamepadDirectionalFocusAction();

  @override
  void invoke(DirectionalFocusIntent intent) {
    final node = FocusManager.instance.primaryFocus;
    if (node == null) return;
    // 文字框裡的左右鍵交給文字框
    if (intent.ignoreTextFields &&
        node.context?.findAncestorWidgetOfExactType<EditableText>() != null) {
      return;
    }
    if (node.focusInDirection(intent.direction)) return;
    _fallback(node, intent.direction);
  }

  static void _fallback(FocusNode node, TraversalDirection dir) {
    final from = node.rect;
    final root = App.rootNavigatorKey.currentState;
    FocusScopeNode? scope = node.nearestScope;
    final tried = <FocusNode>{};
    while (scope != null) {
      final best = _nearest(scope, from, dir, node, tried);
      if (best != null) {
        best.requestFocus();
        final ctx = best.context;
        if (ctx != null) {
          Scrollable.ensureVisible(
            ctx,
            alignment: 0.5,
            duration: const Duration(milliseconds: 150),
          );
        }
        return;
      }
      tried.addAll(scope.traversalDescendants);
      // 再往外就離開根 Navigator 上目前這個頁面（或對話框）時停
      final parent = scope.parent?.nearestScope;
      final ctx = scope.context;
      final route = ctx == null ? null : ModalRoute.of(ctx);
      final parentCtx = parent?.context;
      final parentRoute = parentCtx == null ? null : ModalRoute.of(parentCtx);
      if (route != null && route.navigator == root && parentRoute != route) {
        return;
      }
      scope = parent;
    }
  }

  static FocusNode? _nearest(
    FocusScopeNode scope,
    Rect from,
    TraversalDirection dir,
    FocusNode current,
    Set<FocusNode> skip,
  ) {
    FocusNode? best;
    var bestScore = double.infinity;
    for (final c in scope.traversalDescendants) {
      if (c == current || skip.contains(c) || c is FocusScopeNode) continue;
      if (!c.canRequestFocus || c.context == null) continue;
      // 被蓋在下面的頁面（巢狀 Navigator 裡不是最上面的）不算
      final route = ModalRoute.of(c.context!);
      if (route != null && !route.isCurrent) continue;
      final Rect r;
      try {
        r = c.rect;
      } catch (_) {
        continue;
      }
      if (r.isEmpty) continue;
      // 主軸距離（必須在那個方向上）+ 側向偏移加權
      final double main, side;
      switch (dir) {
        case TraversalDirection.left:
          main = from.left - r.right;
          side = (r.center.dy - from.center.dy).abs();
        case TraversalDirection.right:
          main = r.left - from.right;
          side = (r.center.dy - from.center.dy).abs();
        case TraversalDirection.up:
          main = from.top - r.bottom;
          side = (r.center.dx - from.center.dx).abs();
        case TraversalDirection.down:
          main = r.top - from.bottom;
          side = (r.center.dx - from.center.dx).abs();
      }
      if (main < -8) continue;
      final score = main.clamp(0, double.infinity) + side * 2;
      if (score < bestScore) {
        bestScore = score;
        best = c;
      }
    }
    return best;
  }
}

/// 用十字鍵移動焦點時，在目前有焦點的按鈕外面畫一圈明顯的框。
/// Material 按鈕自己的焦點底色很淡，在掌機上幾乎看不出來。
/// 摸一下螢幕（切回觸控模式）框就消失。
class GamepadFocusRing extends StatefulWidget {
  const GamepadFocusRing({required this.child, super.key});

  final Widget child;

  @override
  State<GamepadFocusRing> createState() => _GamepadFocusRingState();
}

class _GamepadFocusRingState extends State<GamepadFocusRing>
    with SingleTickerProviderStateMixin {
  final _rect = ValueNotifier<Rect?>(null);
  late final Ticker _ticker = createTicker((_) => _update());

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addListener(_onFocusChange);
    Gamepad.keyMode.addListener(_onFocusChange);
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_onFocusChange);
    Gamepad.keyMode.removeListener(_onFocusChange);
    _ticker.dispose();
    _rect.dispose();
    super.dispose();
  }

  bool get _active => Gamepad.keyMode.value;

  void _onFocusChange() {
    // 焦點換了或模式換了：框跟著焦點走（捲動時位置也會變，所以顯示時每一幀更新）
    if (_active && FocusManager.instance.primaryFocus != null) {
      if (!_ticker.isActive) _ticker.start();
      _update();
    } else {
      if (_ticker.isActive) _ticker.stop();
      _rect.value = null;
    }
  }

  void _update() {
    final node = FocusManager.instance.primaryFocus;
    Rect? rect;
    if (_active && node != null && node is! FocusScopeNode && node.context != null) {
      try {
        rect = node.rect;
      } catch (_) {
        rect = null;
      }
      final box = context.findRenderObject();
      if (rect != null && box is RenderBox && box.hasSize) {
        final size = box.size;
        // 幾乎整個畫面那麼大的（例如閱讀頁本身）不畫
        if (rect.width >= size.width * 0.9 &&
            rect.height >= size.height * 0.9) {
          rect = null;
        } else if (rect.isEmpty) {
          rect = null;
        }
      }
    }
    if (_rect.value != rect) _rect.value = rect;
  }

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.primary;
    return Stack(
      textDirection: TextDirection.ltr,
      children: [
        Actions(
          actions: {DirectionalFocusIntent: GamepadDirectionalFocusAction()},
          child: widget.child,
        ),
        Positioned.fill(
          child: IgnorePointer(
            child: ValueListenableBuilder<Rect?>(
              valueListenable: _rect,
              builder: (context, rect, _) => rect == null
                  ? const SizedBox.shrink()
                  : CustomPaint(painter: _RingPainter(rect, color)),
            ),
          ),
        ),
      ],
    );
  }
}

class _RingPainter extends CustomPainter {
  _RingPainter(this.rect, this.color);

  final Rect rect;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final r = RRect.fromRectAndRadius(rect.inflate(3), const Radius.circular(10));
    canvas.drawRRect(
      r,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 4
        ..color = color,
    );
  }

  @override
  bool shouldRepaint(_RingPainter old) => old.rect != rect || old.color != color;
}
