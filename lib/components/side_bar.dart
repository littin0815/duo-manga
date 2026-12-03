part of 'components.dart';

class SideBarRoute<T> extends PopupRoute<T> {
  SideBarRoute(
    this.widget, {
    this.showBarrier = true,
    this.useSurfaceTintColor = false,
    this.dismissible = true,
    required this.width,
    this.addBottomPadding = true,
    this.addTopPadding = true,
    this.quarterTurns = 0,
  });

  final Widget widget;

  /// 整個側欄（連同滑進來的方向）在 App 內轉幾個 90°（順時針），
  /// 跟著轉了向的閱讀畫面。
  final int quarterTurns;

  final bool showBarrier;

  final bool useSurfaceTintColor;

  final bool dismissible;

  final double width;

  final bool addTopPadding;

  final bool addBottomPadding;

  bool _barrierSawPointerDown = false;

  @override
  Color? get barrierColor => showBarrier ? Colors.black54 : Colors.transparent;

  @override
  bool get barrierDismissible => dismissible;

  @override
  String? get barrierLabel => "exit";

  @override
  TickerFuture didPush() {
    _barrierSawPointerDown = false;
    return super.didPush();
  }

  @override
  Widget buildModalBarrier() {
    if (!showBarrier) {
      return const SizedBox.shrink();
    }
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (event) {
        if (event.position == Offset.zero) {
          return;
        }
        _barrierSawPointerDown = true;
      },
      child: ModalBarrier(
        dismissible: dismissible,
        onDismiss: dismissible
            ? () {
                if (!_barrierSawPointerDown) {
                  return;
                }
                navigator?.maybePop();
              }
            : null,
        color: barrierColor,
        semanticsLabel: barrierLabel,
      ),
    );
  }

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) {
    // 轉向包在 buildTransitions 的最外層：這裡要用轉過之後的 MediaQuery
    return Builder(builder: _buildBody);
  }

  Widget _buildBody(BuildContext context) {
    bool showSideBar = MediaQuery.sizeOf(context).width > width;

    Widget body = widget;

    if (addTopPadding) {
      body = Padding(
        padding: EdgeInsets.only(top: MediaQuery.paddingOf(context).top),
        child: MediaQuery.removePadding(
          context: context,
          removeTop: true,
          child: body,
        ),
      );
    }

    final sideBarWidth = math.min(width, MediaQuery.sizeOf(context).width);

    body = Container(
      decoration: BoxDecoration(
        borderRadius: showSideBar
            ? const BorderRadius.horizontal(left: Radius.circular(16))
            : null,
        color: Theme.of(context).colorScheme.surfaceTint,
        boxShadow: context.brightness == ui.Brightness.dark
            ? [
                BoxShadow(
                  color: Colors.white.withAlpha(50),
                  blurRadius: 10,
                  offset: Offset(0, 2),
                ),
              ]
            : null,
      ),
      clipBehavior: Clip.antiAlias,
      constraints: BoxConstraints(maxWidth: sideBarWidth),
      height: MediaQuery.sizeOf(context).height,
      child: GestureDetector(
        child: Material(
          child: ClipRect(
            clipBehavior: Clip.antiAlias,
            child: Container(
              padding: EdgeInsets.fromLTRB(
                0,
                0,
                MediaQuery.paddingOf(context).right,
                MediaQuery.viewInsetsOf(context).bottom +
                    (addBottomPadding ? MediaQuery.paddingOf(context).bottom : 0),
              ),
              color: useSurfaceTintColor
                  ? Theme.of(context).colorScheme.surfaceTint.withAlpha(20)
                  : null,
              child: body,
            ),
          ),
        ),
      ),
    );

    if (App.isIOS) {
      body = IOSBackGestureDetector(
        enabledCallback: () => true,
        gestureWidth: 20.0,
        onStartPopGesture: () =>
            IOSBackGestureController(controller!, navigator!),
        child: body,
      );
    }

    return Align(alignment: Alignment.centerRight, child: body);
  }

  @override
  Duration get transitionDuration => const Duration(milliseconds: 220);

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    var offset = Tween<Offset>(
      begin: const Offset(1, 0),
      end: const Offset(0, 0),
    );
    Widget result = SlideTransition(
      position: offset.animate(
        CurvedAnimation(parent: animation, curve: Curves.easeOutCubic),
      ),
      child: RepaintBoundary(child: child),
    );
    final turns = quarterTurns % 4;
    if (turns != 0) {
      EdgeInsets rotate(EdgeInsets e) => switch (turns) {
            1 => EdgeInsets.fromLTRB(e.top, e.right, e.bottom, e.left),
            2 => EdgeInsets.fromLTRB(e.right, e.bottom, e.left, e.top),
            _ => EdgeInsets.fromLTRB(e.bottom, e.left, e.top, e.right),
          };
      final mq = MediaQuery.of(context);
      result = MediaQuery(
        data: mq.copyWith(
          size: turns.isOdd ? mq.size.flipped : mq.size,
          padding: rotate(mq.padding),
          viewPadding: rotate(mq.viewPadding),
          viewInsets: EdgeInsets.zero,
        ),
        child: RotatedBox(quarterTurns: turns, child: result),
      );
    }
    return result;
  }
}

Future<void> showSideBar(
  BuildContext context,
  Widget widget, {
  bool showBarrier = true,
  bool useSurfaceTintColor = false,
  bool dismissible = true,
  double width = 500,
  bool addTopPadding = false,
  bool addBottomPadding = true,
  int quarterTurns = 0,
}) {
  return Navigator.of(context).push(
    SideBarRoute(
      widget,
      showBarrier: showBarrier,
      useSurfaceTintColor: useSurfaceTintColor,
      dismissible: dismissible,
      width: width,
      addTopPadding: addTopPadding,
      addBottomPadding: addBottomPadding,
      quarterTurns: quarterTurns,
    ),
  );
}
