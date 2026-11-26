import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/log.dart';

/// 雙屏掌機（例如 Retroid Pocket Duo）的第二個螢幕。
///
/// 主程式留在啟動它的螢幕；閱讀時，另一個螢幕用 Android 的 Presentation
/// 跑一個獨立的 Flutter 引擎（入口 [dualScreenMain]），只負責顯示一張圖。
/// 每次翻頁，閱讀頁把要給另一個螢幕的那張圖的位元組傳過去。
///
/// 上螢幕永遠顯示一組兩頁裡的前一頁，下螢幕顯示後一頁，像翻開的書。
class DualScreen {
  DualScreen._();

  static const _channel = MethodChannel('venera/dual_screen');

  /// 這台裝置有第二個可用的螢幕。
  static bool available = false;

  /// 主程式所在的螢幕是上螢幕（解析度較大的那個）。
  static bool mainIsTop = false;

  static bool _open = false;

  /// 目前在另一個螢幕上的圖（或狀態）的識別字，避免重複傳送。
  static String? _shownKey;

  /// 每次要求顯示時遞增；較舊的載入完成時若已被取代就丟掉。
  static int _request = 0;

  /// 另一個螢幕上的觸控：[kind] 是 'tap' 或 'swipe'；swipe 時 [dx]/[dy] 是滑動速度
  /// （已換算成和使用者看到的畫面同方向）。閱讀頁開著時才會設定。
  static void Function(String kind, double dx, double dy)? onGesture;

  /// 類比搖桿（-1..1，裝置平常拿法的方向；x 向右、y 向下為正）。
  static void Function(double x, double y)? onStick;

  /// 主畫面相對平常拿法被系統轉了幾個 90°（順時針）。
  static int displayTurns = 0;

  /// 另一個螢幕目前方向下的實際像素大小。
  static int otherWidth = 0;
  static int otherHeight = 0;

  static void _applyGeometry(Map<String, dynamic>? g) {
    if (g == null) return;
    displayTurns = (g['displayTurns'] as int?) ?? displayTurns;
    otherWidth = (g['otherWidth'] as int?) ?? otherWidth;
    otherHeight = (g['otherHeight'] as int?) ?? otherHeight;
  }

  /// 閱讀頁在 App 內的旋轉，另一個螢幕跟著轉。
  static Future<void> setUserTurns(int turns) async {
    if (!available) return;
    try {
      await _channel.invokeMethod('userTurns', turns % 4);
    } catch (e) {
      Log.error('DualScreen', 'Failed to set rotation: $e');
    }
  }

  /// 啟動時問一次原生端有沒有第二個螢幕。
  static Future<void> init() async {
    if (!App.isAndroid) return;
    _channel.setMethodCallHandler((call) async {
      final args = call.arguments is Map
          ? (call.arguments as Map).cast<String, dynamic>()
          : const <String, dynamic>{};
      switch (call.method) {
        case 'gesture':
          onGesture?.call(
            args['kind'] as String? ?? 'tap',
            (args['dx'] as num?)?.toDouble() ?? 0,
            (args['dy'] as num?)?.toDouble() ?? 0,
          );
        case 'stick':
          onStick?.call(
            (args['x'] as num?)?.toDouble() ?? 0,
            (args['y'] as num?)?.toDouble() ?? 0,
          );
        case 'geometry':
          _applyGeometry(args);
      }
    });
    try {
      final info = await _channel.invokeMapMethod<String, dynamic>('info');
      available = info?['available'] == true;
      mainIsTop = info?['mainIsTop'] == true;
      _applyGeometry(info);
      Log.info(
        'DualScreen',
        'available=$available mainIsTop=$mainIsTop',
      );
    } catch (e) {
      available = false;
      Log.error('DualScreen', 'Failed to query displays: $e');
    }
  }

  /// 閱讀頁開啟時呼叫：在另一個螢幕顯示畫面。
  static Future<void> open() async {
    if (!available || _open) return;
    _open = true;
    _shownKey = null;
    try {
      await _channel.invokeMethod('open');
    } catch (e) {
      Log.error('DualScreen', 'Failed to open: $e');
    }
  }

  /// 閱讀頁關閉時呼叫：收起另一個螢幕的畫面，讓它回到桌面或其他 App。
  static Future<void> close() async {
    if (!_open) return;
    _open = false;
    _shownKey = null;
    _request++;
    try {
      await _channel.invokeMethod('close');
    } catch (e) {
      Log.error('DualScreen', 'Failed to close: $e');
    }
  }

  /// 在另一個螢幕顯示一張圖。[key] 相同時不會重送。
  ///
  /// [provider] 和主畫面用的是同一種 ImageProvider：由主程式下載、解碼
  /// （含重試、AVIF 備用格式、翻譯），再把解碼好的像素送過去。
  /// 這樣主畫面能顯示的圖，另一個螢幕一定也能顯示。
  ///
  /// [span] 不是 null 時是跨屏模式：圖片畫在另一個螢幕上的這個位置
  /// （實際像素，可以超出螢幕，超出的部分在主畫面那邊）。
  static Future<void> showImage(
    String key,
    ImageProvider provider, {
    required int background,
    Rect? Function(Size imageSize)? span,
  }) async {
    if (!_open || _shownKey == key) return;
    _shownKey = key;
    final request = ++_request;
    unawaited(_send({'loading': true, 'background': background}));
    try {
      final (pixels, width, height) = await _decode(provider);
      if (request != _request) return;
      final spanRect = span?.call(
        Size(width.toDouble(), height.toDouble()),
      );
      await _send({
        'pixels': pixels,
        'width': width,
        'height': height,
        'background': background,
        if (spanRect != null)
          'span': [
            spanRect.left,
            spanRect.top,
            spanRect.width,
            spanRect.height,
          ],
      });
    } catch (e) {
      if (request != _request) return;
      // 讓下一次重建（例如按重試）可以再試一次
      _shownKey = null;
      final message = e is TimeoutException ? '圖片載入逾時' : '圖片載入失敗\n$e';
      await _send({'message': message, 'background': background});
      Log.error('DualScreen', 'Failed to load image: $e');
    }
  }

  static Future<(Uint8List, int, int)> _decode(ImageProvider provider) async {
    final completer = Completer<ui.Image>();
    final stream = provider.resolve(ImageConfiguration.empty);
    late final ImageStreamListener listener;
    listener = ImageStreamListener(
      (info, _) {
        if (!completer.isCompleted) completer.complete(info.image.clone());
        info.dispose();
      },
      onError: (error, stack) {
        if (!completer.isCompleted) completer.completeError(error, stack);
      },
    );
    stream.addListener(listener);
    ui.Image image;
    try {
      image = await completer.future.timeout(const Duration(seconds: 60));
    } finally {
      stream.removeListener(listener);
    }
    try {
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (data == null) throw 'Empty image data';
      return (data.buffer.asUint8List(), image.width, image.height);
    } finally {
      image.dispose();
    }
  }

  /// 跨屏放大、移動時只更新另一個螢幕上圖片的位置（不重送圖片）。
  static Future<void> updateSpan(Rect rect) async {
    if (!_open) return;
    try {
      await _channel.invokeMethod('span', [
        rect.left,
        rect.top,
        rect.width,
        rect.height,
      ]);
    } catch (e) {
      Log.error('DualScreen', 'Failed to update span: $e');
    }
  }

  /// 清空另一個螢幕；[message] 不是 null 時顯示一行說明文字。
  static Future<void> clear({String? message, required int background}) async {
    if (!_open) return;
    final key = 'clear:$message:$background';
    if (_shownKey == key) return;
    _shownKey = key;
    _request++;
    await _send({'message': message, 'background': background});
  }

  static Future<void> _send(Map<String, Object?> args) async {
    try {
      await _channel.invokeMethod('show', args);
    } catch (e) {
      Log.error('DualScreen', 'Failed to send: $e');
    }
  }
}

/// 雙屏掌機的手把按鍵設定：上一頁、下一頁、開關閱讀選單。
enum DualScreenKeyAction {
  prevPage('上一頁'),
  nextPage('下一頁'),
  menu('開關選單');

  const DualScreenKeyAction(this.title);

  final String title;
}

class DualScreenKeys {
  DualScreenKeys._();

  static const _settingKey = 'dualScreenKeys';

  /// 預設：A 上一頁、B 下一頁、Start 開關選單。
  static LogicalKeyboardKey defaultKey(DualScreenKeyAction action) =>
      switch (action) {
        DualScreenKeyAction.prevPage => LogicalKeyboardKey.gameButtonA,
        DualScreenKeyAction.nextPage => LogicalKeyboardKey.gameButtonB,
        DualScreenKeyAction.menu => LogicalKeyboardKey.gameButtonStart,
      };

  static Map _stored() {
    final v = appdata.settings[_settingKey];
    return v is Map ? v : const {};
  }

  /// 綁定的按鍵；null 是沒有綁定。
  static LogicalKeyboardKey? keyOf(DualScreenKeyAction action) {
    final stored = _stored()[action.name];
    if (stored == 0) return null;
    if (stored is int) return LogicalKeyboardKey.findKeyByKeyId(stored);
    return defaultKey(action);
  }

  /// 設定按鍵；同一個鍵原本綁給別的動作的話，那個動作改成沒有綁定。
  static void setKey(DualScreenKeyAction action, LogicalKeyboardKey? key) {
    final map = Map<String, dynamic>.from(_stored());
    if (key != null) {
      for (final other in DualScreenKeyAction.values) {
        if (other != action && keyOf(other) == key) map[other.name] = 0;
      }
    }
    map[action.name] = key?.keyId ?? 0;
    appdata.settings[_settingKey] = map;
    appdata.saveData();
  }

  static void reset() {
    appdata.settings[_settingKey] = <String, dynamic>{};
    appdata.saveData();
  }

  static DualScreenKeyAction? match(LogicalKeyboardKey key) {
    for (final action in DualScreenKeyAction.values) {
      if (keyOf(action) == key) return action;
    }
    return null;
  }

  static String label(LogicalKeyboardKey? key) {
    if (key == null) return '未設定';
    final names = {
      LogicalKeyboardKey.gameButtonLeft1: 'L1',
      LogicalKeyboardKey.gameButtonRight1: 'R1',
      LogicalKeyboardKey.gameButtonLeft2: 'L2',
      LogicalKeyboardKey.gameButtonRight2: 'R2',
      LogicalKeyboardKey.gameButtonSelect: 'Select',
      LogicalKeyboardKey.gameButtonStart: 'Start',
      LogicalKeyboardKey.gameButtonA: 'A',
      LogicalKeyboardKey.gameButtonB: 'B',
      LogicalKeyboardKey.gameButtonX: 'X',
      LogicalKeyboardKey.gameButtonY: 'Y',
      LogicalKeyboardKey.gameButtonThumbLeft: 'L3',
      LogicalKeyboardKey.gameButtonThumbRight: 'R3',
      LogicalKeyboardKey.arrowUp: '↑',
      LogicalKeyboardKey.arrowDown: '↓',
      LogicalKeyboardKey.arrowLeft: '←',
      LogicalKeyboardKey.arrowRight: '→',
    };
    final name = names[key];
    if (name != null) return name;
    final label = key.keyLabel;
    return label.isNotEmpty ? label : (key.debugName ?? '${key.keyId}');
  }
}

/// 第二個螢幕上那個 Flutter 引擎的畫面。
class DualScreenSecondaryApp extends StatefulWidget {
  const DualScreenSecondaryApp({super.key});

  @override
  State<DualScreenSecondaryApp> createState() => _DualScreenSecondaryAppState();
}

class _DualScreenSecondaryAppState extends State<DualScreenSecondaryApp> {
  static const _channel = MethodChannel('venera/dual_screen_secondary');

  ui.Image? _image;
  String? _message;
  bool _loading = false;
  Color _background = const Color(0xFF000000);

  /// 每則訊息遞增；較舊的像素解碼完成時若已被取代就丟掉。
  int _version = 0;

  /// 內容要順時針轉幾個 90 度，才會和主畫面同方向（例如閱讀頁鎖定直向時）。
  int _quarterTurns = 0;

  /// 跨屏模式：圖片在這個螢幕上的位置（實際像素）。null 是一般的置中顯示。
  Rect? _span;

  @override
  void initState() {
    super.initState();
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'span') {
        final s = call.arguments;
        if (s is List && s.length == 4 && _span != null) {
          setState(() {
            _span = Rect.fromLTWH(
              (s[0] as num).toDouble(),
              (s[1] as num).toDouble(),
              (s[2] as num).toDouble(),
              (s[3] as num).toDouble(),
            );
          });
        }
        return;
      }
      if (call.method == 'rotate') {
        final turns = call.arguments;
        if (turns is int && turns != _quarterTurns) {
          setState(() => _quarterTurns = turns);
        }
        return;
      }
      if (call.method != 'show') return;
      final args = (call.arguments as Map).cast<String, Object?>();
      final version = ++_version;
      final bg = args['background'];
      if (bg is int) _background = Color(bg);
      if (args['loading'] == true) {
        setState(() => _loading = true);
        return;
      }
      final pixels = args['pixels'];
      if (pixels is Uint8List) {
        final image = await _fromPixels(
          pixels,
          args['width'] as int,
          args['height'] as int,
        );
        if (!mounted || version != _version) {
          image.dispose();
          return;
        }
        final span = args['span'];
        _span = span is List && span.length == 4
            ? Rect.fromLTWH(
                (span[0] as num).toDouble(),
                (span[1] as num).toDouble(),
                (span[2] as num).toDouble(),
                (span[3] as num).toDouble(),
              )
            : null;
        _setImage(image, null);
      } else {
        _span = null;
        _setImage(null, args['message'] as String?);
      }
    });
    // 告訴原生端可以開始送圖了。
    _channel.invokeMethod('ready');
  }

  void _sendGesture(String kind, double dx, double dy) {
    _channel.invokeMethod('gesture', {'kind': kind, 'dx': dx, 'dy': dy});
  }

  Future<ui.Image> _fromPixels(Uint8List pixels, int width, int height) {
    final completer = Completer<ui.Image>();
    ui.decodeImageFromPixels(
      pixels,
      width,
      height,
      ui.PixelFormat.rgba8888,
      completer.complete,
    );
    return completer.future;
  }

  void _setImage(ui.Image? image, String? message) {
    final old = _image;
    setState(() {
      _loading = false;
      _image = image;
      _message = message;
    });
    // 新的一幀畫上去之後再釋放舊圖
    if (old != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
    }
  }

  @override
  Widget build(BuildContext context) {
    final textColor = _background.computeLuminance() > 0.5
        ? const Color(0xFF444444)
        : const Color(0xFFBBBBBB);
    Widget child;
    if (_image != null && _span != null) {
      final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ??
          View.of(context).devicePixelRatio;
      final r = _span!;
      child = ClipRect(
        child: Stack(
          children: [
            AnimatedPositioned(
              duration: const Duration(milliseconds: 120),
              left: r.left / dpr,
              top: r.top / dpr,
              width: r.width / dpr,
              height: r.height / dpr,
              child: RawImage(
                image: _image,
                fit: BoxFit.fill,
                filterQuality: FilterQuality.medium,
              ),
            ),
          ],
        ),
      );
    } else if (_image != null) {
      child = RawImage(
        image: _image,
        fit: BoxFit.contain,
        width: double.infinity,
        height: double.infinity,
        filterQuality: FilterQuality.medium,
      );
    } else if (_message != null) {
      child = Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            _message!,
            textAlign: TextAlign.center,
            style: TextStyle(color: textColor, fontSize: 16),
          ),
        ),
      );
    } else {
      child = const SizedBox.expand();
    }
    return Directionality(
      textDirection: TextDirection.ltr,
      child: ColoredBox(
        color: _background,
        child: SizedBox.expand(
          child: RotatedBox(
            quarterTurns: _quarterTurns,
            // 放在 RotatedBox 裡面：滑動方向就是使用者看到的方向
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => _sendGesture('tap', 0, 0),
              onPanEnd: (details) {
                final v = details.velocity.pixelsPerSecond;
                if (v.distance < 300) return;
                _sendGesture('swipe', v.dx, v.dy);
              },
              child: Stack(
                fit: StackFit.expand,
                children: [
                  child,
                  if (_loading)
                    Center(
                      child: SizedBox(
                        width: 24,
                        height: 24,
                        child: _Spinner(color: textColor),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 不依賴 Material 的轉圈圈（第二個引擎沒有 MaterialApp）。
class _Spinner extends StatefulWidget {
  const _Spinner({required this.color});

  final Color color;

  @override
  State<_Spinner> createState() => _SpinnerState();
}

class _SpinnerState extends State<_Spinner>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  )..repeat();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return RotationTransition(
      turns: _controller,
      child: CustomPaint(painter: _ArcPainter(widget.color)),
    );
  }
}

class _ArcPainter extends CustomPainter {
  _ArcPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.5
      ..strokeCap = StrokeCap.round;
    canvas.drawArc(Offset.zero & size, 0, 4.2, false, paint);
  }

  @override
  bool shouldRepaint(_ArcPainter oldDelegate) => oldDelegate.color != color;
}

/// 第二個 Flutter 引擎的入口，由 [DualScreenPresentation]（Kotlin）啟動。
void runDualScreenSecondary() {
  WidgetsFlutterBinding.ensureInitialized();
  if (kDebugMode) debugPrint('DualScreen secondary engine started');
  runApp(const DualScreenSecondaryApp());
}
