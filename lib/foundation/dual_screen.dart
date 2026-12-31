import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:venera/components/page_curl.dart';
import 'package:venera/components/reorder_slide.dart';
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

  /// 另一個螢幕上的觸控：[kind] 是 'tap' 或 'swipe'；tap 時 [dx]/[dy] 是點的位置
  /// （0..1）；swipe 時是滑動速度（已換算成和使用者看到的畫面同方向）。
  /// 閱讀頁開著時才會設定。
  static void Function(String kind, double dx, double dy)? onGesture;

  /// 類比搖桿（-1..1，裝置平常拿法的方向；x 向右、y 向下為正）。
  static void Function(double x, double y)? onStick;

  /// 另一個螢幕的書架事件：shelfOpen（點一本）、shelfMove（拖曳換位）、
  /// shelfFolder（選收藏資料夾）。
  static void Function(String kind, Map<String, dynamic> args)? onShelf;

  /// 在另一個螢幕顯示書架。[tabs] 是 [{title, items: [{title, subtitle}]}]，
  /// 封面之後用 [showShelfCover] 一張一張補上。
  static Future<void> showShelf(
    List<Map<String, Object?>> tabs, {
    required int background,
  }) async {
    if (!_open) return;
    // 之後閱讀頁的圖要重新送，不能被「同一張圖不重送」擋掉
    _shownKey = 'shelf';
    _request++;
    epoch++;
    await _send({'shelf': tabs, 'background': background});
  }

  /// 另一個螢幕每次改顯示別的東西（書架、翻頁模式的圖、訊息）就遞增；
  /// 連續捲動送過去的圖因此作廢，要重新送。
  static int epoch = 0;

  /// 連續捲動：另一個螢幕上每張圖的位置（實際像素）。
  /// [layout] 是 {items: [[key, left, top, width, height]...], keep: [key...], scale}。
  static Future<void> showScroll(
    Map<String, Object?> layout, {
    required int background,
  }) async {
    if (!_open) return;
    _shownKey = 'scroll';
    await _send({'scroll': layout, 'background': background});
  }

  /// 連續捲動：送一張圖過去，之後位置更新只用 [key] 指它。
  static Future<void> showScrollImage(
    String key,
    Uint8List pixels,
    int width,
    int height,
  ) async {
    if (!_open) return;
    await _send({
      'scrollImage': {
        'key': key,
        'pixels': pixels,
        'width': width,
        'height': height,
      },
    });
  }

  static Future<void> showShelfCover(
    int tab,
    int index,
    Uint8List pixels,
    int width,
    int height, {
    int? sub,
  }) async {
    if (!_open || _shownKey != 'shelf') return;
    await _send({
      'shelfCover': {
        'tab': tab,
        'index': index,
        if (sub != null) 'sub': sub,
        'pixels': pixels,
        'width': width,
        'height': height,
      },
    });
  }

  /// 主畫面相對平常拿法被系統轉了幾個 90°（順時針）。
  static int displayTurns = 0;

  /// 另一個螢幕目前方向下的實際像素大小。
  static int otherWidth = 0;
  static int otherHeight = 0;

  /// 上面三個值變了就加一（系統自動旋轉的通知可能比畫面大小變化晚到）。
  static final geometryVersion = ValueNotifier<int>(0);

  static void _applyGeometry(Map<String, dynamic>? g) {
    if (g == null) return;
    final old = (displayTurns, otherWidth, otherHeight);
    displayTurns = (g['displayTurns'] as int?) ?? displayTurns;
    otherWidth = (g['otherWidth'] as int?) ?? otherWidth;
    otherHeight = (g['otherHeight'] as int?) ?? otherHeight;
    if (old != (displayTurns, otherWidth, otherHeight)) {
      geometryVersion.value++;
    }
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
        case 'gesture'
            when (args['kind'] as String? ?? '').startsWith('shelf'):
          onShelf?.call(args['kind'] as String, args);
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
    epoch++;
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
    epoch++;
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
    Map<String, Object?>? flip,
    bool? rightHalf,
  }) async {
    if (rightHalf != null) key = '$key:${rightHalf ? 'right' : 'left'}';
    if (!_open || _shownKey == key) return;
    _shownKey = key;
    epoch++;
    final request = ++_request;
    // 翻頁動畫時舊的那頁要留著翻走，不顯示載入中
    if (flip == null) {
      unawaited(_send({'loading': true, 'background': background}));
    }
    try {
      // 另一個螢幕用不到原圖的解析度：先縮到螢幕大小的兩倍以內再解碼，
      // 不然高解析度掃描圖的像素有幾十 MB，傳過去時會把記憶體用光而閃退。
      final box = math.max(otherWidth, otherHeight) * 2;
      final (pixels, width, height) = await decodeImage(
        ResizeImage(
          provider,
          // 只顯示半張時，整張圖可以寬一倍，切完才一樣清楚
          width: (box > 0 ? box : 2560) * (rightHalf == null ? 1 : 2),
          height: box > 0 ? box : 2560,
          policy: ResizeImagePolicy.fit,
          allowUpscaling: false,
        ),
        rightHalf: rightHalf,
      );
      if (request != _request) return;
      final spanRect = span?.call(
        Size(width.toDouble(), height.toDouble()),
      );
      await _send({
        'pixels': pixels,
        'width': width,
        'height': height,
        'background': background,
        if (flip != null) 'flip': flip,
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

  /// 在另一個螢幕顯示主程式自己畫好的一張圖（RGBA 像素，例如小說的一頁）。
  /// [key] 相同時不會重送。
  static Future<void> showPixels(
    String key,
    Uint8List pixels,
    int width,
    int height, {
    required int background,
    Map<String, Object?>? flip,
  }) async {
    if (!_open || _shownKey == key) return;
    _shownKey = key;
    epoch++;
    _request++;
    await _send({
      'pixels': pixels,
      'width': width,
      'height': height,
      'background': background,
      if (flip != null) 'flip': flip,
    });
  }

  /// 能不能做跨兩屏的翻頁動畫：主畫面在上屏。另一個螢幕那邊轉軸固定在它的
  /// 上緣；主畫面這邊的轉軸用 [otherEdge]（已算進系統自動旋轉），所以掌機
  /// 直拿、上屏被系統轉成直向時也能跨屏翻。
  static bool get canHingeFlip => available && _open && mainIsTop;

  /// 另一個螢幕在主畫面內容的哪一邊。內容被使用者轉了 [userTurns] 次
  /// （RotatedBox 順時針），系統也可能轉了 [displayTurns] 次。
  static HingeEdge otherEdge(int userTurns) =>
      (mainIsTop ? HingeEdge.bottom : HingeEdge.top)
          .inContent((displayTurns + userTurns) % 4);

  /// 兩個螢幕當成一本書攤開：主畫面放的是不是前面那一頁。
  /// - 兩屏左右並排：由左到右讀時左邊的螢幕放前一頁，由右到左讀時右邊的放前一頁。
  /// - 兩屏上下疊：上面的螢幕放前一頁。
  static bool mainShowsEarlier(int userTurns, {required bool rtl}) =>
      switch (otherEdge(userTurns)) {
        HingeEdge.right => !rtl,
        HingeEdge.left => rtl,
        HingeEdge.bottom => true,
        HingeEdge.top => false,
      };

  /// 跨屏翻頁的參數：[otherIsSource] 為 true 時紙從另一個螢幕翻到主畫面，
  /// false 時從主畫面翻到另一個螢幕。[duration] 是整個翻頁的時間。
  static Map<String, Object?> flipArgs({
    required bool otherIsSource,
    required Duration duration,
  }) =>
      {
        'source': otherIsSource,
        'hinge': 'top',
        'duration': duration.inMilliseconds,
      };

  /// 另一個螢幕顯示一行訊息（例如「翻譯中」）。
  static Future<void> showMessage(String message, {required int background}) =>
      clear(message: message, background: background);

  /// 用主程式的圖片載入（含快取、重試、備用格式）解碼，回傳 RGBA 像素和寬高。
  static Future<(Uint8List, int, int)> decodeImage(
    ImageProvider provider, {
    Duration timeout = const Duration(seconds: 60),
    bool? rightHalf,
  }) async {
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
      image = await completer.future.timeout(timeout);
    } finally {
      stream.removeListener(listener);
    }
    try {
      if (rightHalf != null) image = _cropHalf(image, right: rightHalf);
      image = _limitPixels(image);
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (data == null) throw 'Empty image data';
      return (data.buffer.asUint8List(), image.width, image.height);
    } finally {
      image.dispose();
    }
  }

  /// 只留圖片的左半或右半（會釋放原圖）；兩頁掃在一起的圖用。
  static ui.Image _cropHalf(ui.Image image, {required bool right}) {
    final w = math.max(1, image.width ~/ 2);
    final h = image.height;
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawImage(
      image,
      Offset(right ? (w - image.width).toDouble() : 0, 0),
      Paint(),
    );
    final picture = recorder.endRecording();
    try {
      final half = picture.toImageSync(w, h);
      image.dispose();
      return half;
    } finally {
      picture.dispose();
    }
  }

  /// 傳給另一個螢幕的像素上限（約 32 MB）。超過就等比例縮小，
  /// 例如很長的條漫只限制寬度時，高度仍可能大到讓 App 記憶體不足。
  static const _maxPixels = 8 * 1024 * 1024;

  /// 圖片像素太多時畫成一張較小的圖（會釋放原圖）；沒超過就原樣傳回。
  static ui.Image _limitPixels(ui.Image image) {
    final pixels = image.width * image.height;
    if (pixels <= _maxPixels) return image;
    final scale = math.sqrt(_maxPixels / pixels);
    final w = math.max(1, (image.width * scale).floor());
    final h = math.max(1, (image.height * scale).floor());
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawImageRect(
      image,
      Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
      Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
      Paint()..filterQuality = FilterQuality.medium,
    );
    final picture = recorder.endRecording();
    try {
      final small = picture.toImageSync(w, h);
      image.dispose();
      return small;
    } finally {
      picture.dispose();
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

  /// 搖桿放大時，另一個螢幕那頁也照同樣的倍率放大，看推的方向那一區。
  /// [dir] 是畫面上的方向（方形範圍 -1..1，0 是置中）；[zoom] 為 1 是回到原本大小。
  static Future<void> zoomOther(double zoom, Offset dir) async {
    if (!_open) return;
    try {
      await _channel.invokeMethod('zoom', [zoom, dir.dx, dir.dy]);
    } catch (e) {
      Log.error('DualScreen', 'Failed to zoom: $e');
    }
  }

  /// 清空另一個螢幕；[message] 不是 null 時顯示一行說明文字。
  static Future<void> clear({String? message, required int background}) async {
    if (!_open) return;
    final key = 'clear:$message:$background';
    if (_shownKey == key) return;
    _shownKey = key;
    _request++;
    epoch++;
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

  static const _stickZoomSetting = 'dualScreenStickZoom';

  /// 推類比搖桿時的放大倍率範圍（每 0.25 倍一格）。
  static const stickZoomMin = 1.25;
  static const stickZoomMax = 3.0;

  /// 推類比搖桿時的放大倍率（預設 1.5 倍）。
  static double get stickZoom {
    final v = appdata.settings[_stickZoomSetting];
    if (v is! num) return 1.5;
    return ((v.toDouble() * 4).round() / 4).clamp(stickZoomMin, stickZoomMax);
  }

  static set stickZoom(double value) {
    appdata.settings[_stickZoomSetting] =
        ((value * 4).round() / 4).clamp(stickZoomMin, stickZoomMax);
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

class _DualScreenSecondaryAppState extends State<DualScreenSecondaryApp>
    with TickerProviderStateMixin {
  /// 跨屏翻頁：進行中的動畫、被翻走（或被蓋住）的舊頁、紙是不是從這裡翻走。
  AnimationController? _flip;
  CurvedAnimation? _flipCurve;
  ui.Image? _flipOld;
  bool _flipSource = true;

  void _endFlip() {
    final c = _flip, old = _flipOld;
    _flip = null;
    _flipOld = null;
    _flipCurve?.dispose();
    _flipCurve = null;
    c?.dispose();
    if (old != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
    }
  }

  void _startFlip(Map flip, ui.Image? old) {
    _endFlip();
    if (old == null) return;
    final ms = (flip['duration'] as num?)?.toInt() ?? 440;
    final c = AnimationController(
      vsync: this,
      duration: Duration(milliseconds: ms.clamp(100, 3000)),
    );
    _flip = c;
    _flipCurve = CurvedAnimation(parent: c, curve: Curves.easeInOut);
    _flipOld = old;
    _flipSource = flip['source'] == true;
    c.forward().whenComplete(() {
      if (!mounted || !identical(_flip, c)) return;
      setState(_endFlip);
    });
  }

  static const _channel = MethodChannel('venera/dual_screen_secondary');

  /// 小說分頁：展開中的套書（用 id 記，書架重新整理、順序變了也找得到）。
  String? _openSeriesId;

  /// 展開／收合套書的動畫；值 0 是書架、1 是套書裡的每一本。
  late final AnimationController _expand = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 380),
    reverseDuration: const Duration(milliseconds: 260),
  );

  /// 系統開了「移除動畫」：展開、收合直接跳到結果。
  bool get _reduceMotion => WidgetsBinding
      .instance.platformDispatcher.accessibilityFeatures.disableAnimations;

  /// 被點的套書封面原本在書架上的位置（動畫的起點）。
  Rect? _expandFrom;
  final _shelfStackKey = GlobalKey();

  @override
  void dispose() {
    _endFlip();
    _expand.dispose();
    super.dispose();
  }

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

  /// 搖桿放大：倍率和看哪個方向（方形範圍 -1..1）。換頁、換畫面時回到 1。
  double _zoom = 1.0;
  Offset _zoomDir = Offset.zero;

  /// 書架模式（不在閱讀頁時）；null 是閱讀模式。
  List<_ShelfTab>? _shelf;
  int _shelfTab = 0;

  /// 書架長按拖曳：一開始拿起的位置、現在所在的位置。
  int? _dragFrom;
  int? _dragIndex;

  /// 長按後手指有沒有移動（沒移動就是叫出選單，有移動就是拖曳）。
  bool _dragMoved = false;

  /// 最近閱讀長按選單開著的那一本。
  int? _menuIndex;

  /// 長按選單按了「刪除紀錄」，正在問要不要確定刪除。
  bool _menuConfirmDelete = false;

  /// 小說長按選單按了「加入其他套書」，正在選要加入哪一套。
  bool _menuPickSeries = false;

  /// 最近閱讀分頁標籤的連點次數（連點 8 下顯示隱藏的漫畫）。
  int _tabTaps = 0;
  DateTime _lastTabTap = DateTime(0);
  final _shelfScroll = ScrollController();
  final _shelfGridKey = GlobalKey();
  final _novelScroll = ScrollController();
  final _novelGridKey = GlobalKey();

  /// 連續捲動模式：已經收到的圖，和目前每張圖的位置；null 是不在連續捲動模式。
  final _scrollImages = <String, ui.Image>{};
  List<(String, Rect)>? _scrollItems;

  /// 這個螢幕的實際像素 ÷ 主畫面邏輯像素（換算拖曳距離用）。
  double _scrollScale = 1;

  /// 雙指縮放時上一次的倍率（只送兩次之間的變化）。
  double _lastPinch = 1.0;

  void _disposeScroll() {
    _scrollItems = null;
    final old = [..._scrollImages.values];
    _scrollImages.clear();
    if (old.isEmpty) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      for (final image in old) {
        image.dispose();
      }
    });
  }

  Future<void> _handleScroll(Map<String, Object?> args) async {
    final img = args['scrollImage'];
    if (img is Map) {
      final key = img['key'].toString();
      final image = await _fromPixels(
        img['pixels'] as Uint8List,
        img['width'] as int,
        img['height'] as int,
      );
      if (!mounted) {
        image.dispose();
        return;
      }
      setState(() {
        final old = _scrollImages[key];
        _scrollImages[key] = image;
        if (old != null) {
          WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
        }
      });
      return;
    }
    final layout = args['scroll'];
    if (layout is! Map) return;
    final items = <(String, Rect)>[
      for (final it in (layout['items'] as List? ?? const []).whereType<List>())
        if (it.length == 5)
          (
            it[0].toString(),
            Rect.fromLTWH(
              (it[1] as num).toDouble(),
              (it[2] as num).toDouble(),
              (it[3] as num).toDouble(),
              (it[4] as num).toDouble(),
            ),
          ),
    ];
    final keep = {
      for (final k in (layout['keep'] as List? ?? const [])) k.toString(),
    };
    _version++; // 還在解碼的單張圖作廢
    setState(() {
      if (_shelf != null) _disposeShelf();
      _scrollItems = items;
      _scrollScale = (layout['scale'] as num?)?.toDouble() ?? 1;
      _loading = false;
      _span = null;
      _message = null;
      final drop = _scrollImages.keys.where((k) => !keep.contains(k)).toList();
      for (final k in drop) {
        final old = _scrollImages.remove(k)!;
        WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
      }
    });
    if (_image != null) _setImage(null, null);
  }

  Widget _buildScroll(BuildContext context) {
    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ??
        View.of(context).devicePixelRatio;
    // 主畫面邏輯像素 = 這裡的邏輯像素 × dpr ÷ _scrollScale
    double toMain(double v) => v * dpr / _scrollScale;
    final size = MediaQuery.sizeOf(context);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapUp: (d) {
        final box = context.findRenderObject();
        final s = box is RenderBox && box.hasSize ? box.size : size;
        _sendGesture(
          'tap',
          d.localPosition.dx / math.max(1, s.width),
          d.localPosition.dy / math.max(1, s.height),
        );
      },
      // 單指：捲動（放大時也能左右移動）；雙指：縮放，主畫面跟著一起
      onScaleStart: (_) => _lastPinch = 1.0,
      onScaleUpdate: (d) {
        if (d.pointerCount >= 2) {
          final ratio = d.scale / _lastPinch;
          _lastPinch = d.scale;
          if ((ratio - 1).abs() > 0.001) _sendGesture('zoom', ratio, 0);
          return;
        }
        final delta = d.focalPointDelta;
        _sendGesture('scrollBy', -toMain(delta.dx), -toMain(delta.dy));
      },
      onScaleEnd: (d) {
        if (d.pointerCount > 0) return; // 還有手指在螢幕上
        final v = d.velocity.pixelsPerSecond;
        if (v.dy.abs() > 300 || v.dx.abs() > 300) {
          _sendGesture('fling', -toMain(v.dx), -toMain(v.dy));
        }
      },
      child: ClipRect(
        child: Stack(
          children: [
            for (final (key, r) in _scrollItems!)
              Positioned(
                left: r.left / dpr,
                top: r.top / dpr,
                width: r.width / dpr,
                height: r.height / dpr,
                child: RawImage(
                  image: _scrollImages[key],
                  fit: BoxFit.contain,
                  filterQuality: FilterQuality.medium,
                ),
              ),
          ],
        ),
      ),
    );
  }

  void _disposeShelf() {
    final old = _shelf;
    _shelf = null;
    if (old == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      for (final tab in old) {
        for (final item in tab.items) {
          item.cover?.dispose();
          for (final b in item.books ?? const <_ShelfItem>[]) {
            b.cover?.dispose();
          }
        }
      }
    });
  }

  _ShelfItem _parseItem(Map it) => _ShelfItem(
        it['title']?.toString() ?? '',
        it['subtitle']?.toString() ?? '',
        hidden: it['hidden'] == true,
        id: it['id']?.toString(),
        progress: (it['progress'] as num?)?.toDouble(),
        books: it['books'] is List
            ? [
                for (final b in (it['books'] as List).whereType<Map>())
                  _parseItem(b),
              ]
            : null,
      );

  Future<void> _handleShelf(Map<String, Object?> args) async {
    final tabs = args['shelf'];
    if (tabs is List) {
      final next = <_ShelfTab>[
        for (final t in tabs.whereType<Map>())
          _ShelfTab(
            t['title']?.toString() ?? '',
            [
              for (final it in (t['items'] as List? ?? const []).whereType<Map>())
                _parseItem(it),
            ],
            folders: t['folders'] is List
                ? [for (final f in t['folders'] as List) f.toString()]
                : null,
            folder: t['folder']?.toString(),
            novel: t['kind'] == 'novel',
            empty: t['empty']?.toString(),
          ),
      ];
      // 展開中的套書已經不在了（刪掉了）就收回書架
      if (_openSeriesId != null &&
          !next.any((t) => t.novel && t.items.any((i) => i.id == _openSeriesId))) {
        _openSeriesId = null;
        _expand.value = 0;
      }
      _version++; // 還在解碼的閱讀頁圖片作廢
      setState(() {
        _disposeShelf();
        _shelf = next;
        _dragFrom = _dragIndex = null;
        _menuIndex = null;
        if (_shelfTab >= next.length) _shelfTab = 0;
        _loading = false;
        _span = null;
      });
      _setImage(null, null);
      // 套書還開著：重新要這套每一本的封面
      _requestSeriesCovers();
      return;
    }
    final cover = args['shelfCover'];
    if (cover is Map && _shelf != null) {
      final shelf = _shelf!;
      final image = await _fromPixels(
        cover['pixels'] as Uint8List,
        cover['width'] as int,
        cover['height'] as int,
      );
      final tab = cover['tab'] as int, index = cover['index'] as int;
      final sub = cover['sub'] as int?;
      if (!mounted || !identical(shelf, _shelf) ||
          tab >= shelf.length || index >= shelf[tab].items.length) {
        image.dispose();
        return;
      }
      var target = shelf[tab].items[index];
      if (sub != null) {
        final books = target.books;
        if (books == null || sub >= books.length) {
          image.dispose();
          return;
        }
        target = books[sub];
      }
      setState(() {
        target.cover?.dispose();
        target.cover = image;
      });
    }
  }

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
      if (call.method == 'zoom') {
        final z = call.arguments;
        if (z is List && z.length == 3) {
          final zoom = (z[0] as num).toDouble();
          final dir = Offset((z[1] as num).toDouble(), (z[2] as num).toDouble());
          if (zoom != _zoom || dir != _zoomDir) {
            setState(() {
              _zoom = zoom;
              _zoomDir = dir;
            });
          }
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
      // 換成別的畫面：還在翻的頁直接翻完
      if (_flip != null && args['flip'] is! Map) setState(_endFlip);
      if (args.containsKey('scroll') || args.containsKey('scrollImage')) {
        final bg = args['background'];
        if (bg is int) _background = Color(bg);
        await _handleScroll(args);
        return;
      }
      // 不是連續捲動的訊息：連續捲動留著的圖都用不到了
      if (_scrollItems != null || _scrollImages.isNotEmpty) {
        setState(_disposeScroll);
      }
      if (args.containsKey('shelf') || args.containsKey('shelfCover')) {
        final bg = args['background'];
        if (bg is int) _background = Color(bg);
        await _handleShelf(args);
        return;
      }
      // 其他訊息都是閱讀頁送的：離開書架模式
      if (_shelf != null) setState(_disposeShelf);
      // 換頁、換畫面：搖桿放大回到原本大小
      _zoom = 1.0;
      _zoomDir = Offset.zero;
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
        final flip = args['flip'];
        if (flip is Map && span == null && _span == null && _image != null) {
          // 舊的那頁留著讓它翻走；新的一頁先放好在底下
          final old = _image;
          _image = null;
          _startFlip(flip, old);
        } else if (_flip != null) {
          setState(_endFlip);
        }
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

  void _sendGesture(
    String kind,
    double dx,
    double dy, [
    Map<String, Object?> extra = const {},
  ]) {
    _channel.invokeMethod('gesture', {
      'kind': kind,
      'dx': dx,
      'dy': dy,
      ...extra,
    });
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
    if (_scrollItems != null) {
      return Directionality(
        textDirection: TextDirection.ltr,
        child: ColoredBox(
          color: _background,
          child: SizedBox.expand(
            child: RotatedBox(
              quarterTurns: _quarterTurns,
              child: Builder(builder: _buildScroll),
            ),
          ),
        ),
      );
    }
    if (_shelf != null) {
      return Directionality(
        textDirection: TextDirection.ltr,
        child: ColoredBox(
          color: _background,
          child: SizedBox.expand(
            child: RotatedBox(
              quarterTurns: _quarterTurns,
              child: _buildShelf(_shelf!),
            ),
          ),
        ),
      );
    }
    final page = ColoredBox(
      color: _background,
      child: SizedBox.expand(
        child: RotatedBox(
          quarterTurns: _quarterTurns,
          // 放在 RotatedBox 裡面：滑動方向就是使用者看到的方向
            child: LayoutBuilder(builder: (context, c) => GestureDetector(
              behavior: HitTestBehavior.opaque,
              // 點的位置（0..1，使用者看到的方向）：和主畫面用同一套點擊區域
              onTapUp: (d) => _sendGesture(
                'tap',
                d.localPosition.dx / math.max(1, c.maxWidth),
                d.localPosition.dy / math.max(1, c.maxHeight),
              ),
              onPanEnd: (details) {
                final v = details.velocity.pixelsPerSecond;
                if (v.distance < 300) return;
                _sendGesture('swipe', v.dx, v.dy);
              },
              child: Stack(
                fit: StackFit.expand,
                children: [
                  // 搖桿放大：和主畫面一樣，圖片往反方向移，讓推的那一側進到畫面裡
                  if (_zoom != 1.0 && _span == null && _image != null)
                    ClipRect(
                      child: Transform(
                        alignment: Alignment.center,
                        transform: Matrix4.diagonal3Values(_zoom, _zoom, 1)
                          ..setTranslationRaw(
                            -_zoomDir.dx * c.maxWidth * (_zoom - 1) / 2,
                            -_zoomDir.dy * c.maxHeight * (_zoom - 1) / 2,
                            0,
                          ),
                        child: child,
                      ),
                    )
                  else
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
            )),
        ),
      ),
    );
    final flip = _flip, old = _flipOld;
    return Directionality(
      textDirection: TextDirection.ltr,
      child: flip == null || old == null
          ? page
          : HingeFlip(
              progress: _flipCurve ?? flip,
              // 這個螢幕是下屏：轉軸在畫面上緣（系統座標，不受內容旋轉影響）
              hinge: HingeEdge.top,
              source: _flipSource,
              oldChild: ColoredBox(
                color: _background,
                child: SizedBox.expand(
                  child: RotatedBox(
                    quarterTurns: _quarterTurns,
                    child: RawImage(
                      image: old,
                      fit: BoxFit.contain,
                      width: double.infinity,
                      height: double.infinity,
                      filterQuality: FilterQuality.medium,
                    ),
                  ),
                ),
              ),
              newChild: page,
            ),
    );
  }
}

class _ShelfTab {
  _ShelfTab(this.title, this.items,
      {this.folders, this.folder, this.novel = false, this.empty});

  final String title;
  final List<_ShelfItem> items;

  /// 收藏分頁才有：所有收藏資料夾，和目前選的那個（null 是全部）。
  final List<String>? folders;
  final String? folder;

  /// 小說分頁：點套書展開第二層；不能拖曳、沒有隱藏選單。
  final bool novel;

  /// 沒有東西時顯示的文字。
  final String? empty;
}

class _ShelfItem {
  _ShelfItem(this.title, this.subtitle,
      {this.hidden = false, this.id, this.books, this.progress});

  final String title;
  final String subtitle;

  /// 最近閱讀裡被隱藏的（連點 8 下才會顯示出來）。
  final bool hidden;
  ui.Image? cover;

  /// 小說：套書的 id。
  final String? id;

  /// 小說：套書裡的每一本（只有一本的套書是 null，點了直接打開）。
  final List<_ShelfItem>? books;

  /// 小說：閱讀進度 0..1。
  final double? progress;
}

extension on _DualScreenSecondaryAppState {
  static const _pad = EdgeInsets.fromLTRB(12, 4, 12, 12);
  static const _maxExtent = 112.0;
  static const _spacing = 10.0;
  static const _aspect = 0.56;
  static const _novelAspect = 0.52;

  /// 格子的欄數和每格大小（和 GridView 的 MaxCrossAxisExtent 算法一樣）。
  (int, double, double) _gridMetrics(double width, {double aspect = _aspect}) {
    final cross = (width - _pad.horizontal).clamp(1.0, double.infinity);
    final count = (cross / (_maxExtent + _spacing)).ceil().clamp(1, 1000);
    final childW = (cross - _spacing * (count - 1)) / count;
    return (count, childW, childW / aspect);
  }

  /// 第幾格的左上角（被擠開的格子滑動用）。
  Offset _slot(int index, {bool novel = false}) {
    final key = novel ? _novelGridKey : _shelfGridKey;
    final box = key.currentContext?.findRenderObject() as RenderBox?;
    if (box == null) return Offset.zero;
    return gridSlot(
      index: index,
      width: box.size.width,
      maxExtent: _maxExtent,
      crossGap: _spacing,
      mainGap: novel ? _spacing + 6 : _spacing,
      aspect: novel ? _novelAspect : _aspect,
      padLeft: _pad.left,
      padRight: _pad.right,
      padTop: _pad.top,
    );
  }

  /// 手指在格子區的哪一格（拖曳時用）。小說分頁的格子比例、行距不一樣。
  int? _gridIndexAt(Offset global, int length, {bool novel = false}) {
    final key = novel ? _novelGridKey : _shelfGridKey;
    final scroll = novel ? _novelScroll : _shelfScroll;
    final box = key.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || length == 0) return null;
    final p = box.globalToLocal(global);
    final (count, w, h) = _gridMetrics(box.size.width, aspect: novel ? _novelAspect : _aspect);
    final rowGap = novel ? _spacing + 6 : _spacing;
    // 太靠近上下邊緣就順便捲動
    if (scroll.hasClients) {
      final pos = scroll.position;
      double? jump;
      if (p.dy < 36) jump = pos.pixels - 12;
      if (p.dy > box.size.height - 36) jump = pos.pixels + 12;
      if (jump != null) {
        scroll.jumpTo(jump.clamp(pos.minScrollExtent, pos.maxScrollExtent));
      }
    }
    final offset = scroll.hasClients ? scroll.offset : 0.0;
    final col = ((p.dx - _pad.left) / (w + _spacing)).floor().clamp(0, count - 1);
    final row = ((p.dy - _pad.top + offset) / (h + rowGap)).floor();
    if (row < 0) return 0;
    return (row * count + col).clamp(0, length - 1);
  }

  void _dragTo(List<_ShelfItem> items, int target) {
    final current = _dragIndex;
    if (current == null || target == current) return;
    setState(() {
      final item = items.removeAt(current);
      items.insert(target, item);
      _dragIndex = target;
    });
  }

  void _onTabTap(int t) {
    final now = DateTime.now();
    final shelf = _shelf;
    final novel = shelf != null && t < shelf.length && shelf[t].novel;
    if (novel || (shelf != null && _shelfTab < shelf.length && shelf[_shelfTab].novel)) {
      // 小說分頁：再點一次收回書架；切走時也收回
      if (_openSeriesId != null) {
        if (t == _shelfTab) {
          _collapseSeries();
          return;
        }
        _openSeriesId = null;
        _expand.value = 0;
      }
      if (t != _shelfTab) {
        _tabTaps = 1;
        _lastTabTap = now;
        // 切到別的分頁：之前連點 8 下顯示出來的隱藏書又藏起來
        _sendGesture('shelfConceal', 0, 0);
        setState(() {
          _shelfTab = t;
          _dragFrom = _dragIndex = null;
          _menuIndex = null;
        });
      } else {
        // 在小說分頁連點 8 下：顯示隱藏的小說
        _tabTaps = now.difference(_lastTabTap) < const Duration(milliseconds: 700)
            ? _tabTaps + 1
            : 1;
        _lastTabTap = now;
        if (_tabTaps >= 8) {
          _tabTaps = 0;
          _sendGesture('shelfReveal', t.toDouble(), 0);
        }
      }
      return;
    }
    if (t == _shelfTab) {
      // 在同一個分頁（最近閱讀或收藏）連點 8 下：顯示這個分頁隱藏的漫畫
      _tabTaps = now.difference(_lastTabTap) < const Duration(milliseconds: 700)
          ? _tabTaps + 1
          : 1;
      _lastTabTap = now;
      if (_tabTaps >= 8) {
        _tabTaps = 0;
        _sendGesture('shelfReveal', t.toDouble(), 0);
      }
    } else {
      _tabTaps = 1;
      _lastTabTap = now;
      // 切到別的分頁：隱藏的漫畫又藏起來
      _sendGesture('shelfConceal', 0, 0);
    }
    setState(() {
      _shelfTab = t;
      _dragFrom = _dragIndex = null;
      _menuIndex = null;
    });
  }

  /// 最近閱讀、收藏長按（沒拖曳）跳出的選單：隱藏／取消隱藏；
  /// 最近閱讀另外有刪除紀錄（要再確認一次）。
  Widget _buildShelfMenu(_ShelfItem item, int index, List<_ShelfItem> items) {
    const textColor = Color(0xFFEDE7F6);
    Widget button(String text, Color color, VoidCallback onTap) {
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 12),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: color,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Text(
            text,
            style: const TextStyle(
              color: textColor,
              fontSize: 15,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      );
    }

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => setState(() => _menuIndex = null),
      child: ColoredBox(
        color: const Color(0x99000000),
        child: Center(
          child: GestureDetector(
            onTap: () {}, // 點選單本身不關閉
            child: Container(
              width: 260,
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: const Color(0xFF241F2B),
                borderRadius: BorderRadius.circular(14),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    item.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: textColor, fontSize: 15),
                  ),
                  const SizedBox(height: 14),
                  if (_isNovelTab && _menuPickSeries) ...[
                    // 小說分頁：選要加入哪一套
                    Text(
                      item.books != null ? '把這 ${item.books!.length} 本加入哪一套？' : '把這本加入哪一套？',
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: textColor, fontSize: 14),
                    ),
                    const SizedBox(height: 10),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 240),
                      child: ListView(
                        shrinkWrap: true,
                        padding: EdgeInsets.zero,
                        children: [
                          for (final (i, t) in [
                            for (var i = 0; i < items.length; i++)
                              if (i != index) (i, items[i]),
                          ]..sort((a, b) {
                              // 真的套書在前面
                              final r = (a.$2.books == null ? 1 : 0).compareTo(b.$2.books == null ? 1 : 0);
                              return r != 0 ? r : a.$2.title.compareTo(b.$2.title);
                            }))
                            Padding(
                              padding: const EdgeInsets.only(bottom: 6),
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: () {
                                  setState(() {
                                    _menuIndex = null;
                                    _menuPickSeries = false;
                                  });
                                  _sendGesture('shelfNovelJoin', _shelfTab.toDouble(), index.toDouble(),
                                      {'to': i});
                                },
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                                  decoration: BoxDecoration(
                                    color: const Color(0x22FFFFFF),
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          t.title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(color: textColor, fontSize: 14),
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      Text(
                                        t.books != null ? '${t.books!.length} 本' : '單本',
                                        style: const TextStyle(color: Color(0x99EDE7F6), fontSize: 12),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ] else if (_isNovelTab) ...[
                    // 小說分頁：加入其他套書；刪除這本（或整套），要再確認一次
                    if (!_menuConfirmDelete) ...[
                      button(item.hidden ? '取消隱藏' : '隱藏', const Color(0xFFFF7A59), () {
                        setState(() => _menuIndex = null);
                        _sendGesture('shelfNovelHide', _shelfTab.toDouble(), index.toDouble(),
                            {'hide': !item.hidden});
                      }),
                      const SizedBox(height: 8),
                      button(item.books != null ? '整套併入其他套書' : '加入其他套書', const Color(0x22FFFFFF),
                          () => setState(() => _menuPickSeries = true)),
                      const SizedBox(height: 8),
                    ],
                    if (_menuConfirmDelete) ...[
                      Text(
                        item.books != null
                            ? '確定要刪除整套 ${item.books!.length} 本嗎？\n會刪掉 App 裡的檔案和閱讀進度。'
                            : '確定要刪除這本嗎？\n會刪掉 App 裡的檔案和閱讀進度。',
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: textColor, fontSize: 14),
                      ),
                      const SizedBox(height: 12),
                      button('刪除', const Color(0xFFD9443A), () {
                        setState(() => _menuIndex = null);
                        _sendGesture('shelfNovelDelete', _shelfTab.toDouble(), index.toDouble());
                      }),
                    ] else
                      button(item.books != null ? '刪除整套' : '刪除這本', const Color(0x55D9443A),
                          () => setState(() => _menuConfirmDelete = true)),
                  ] else if (_menuConfirmDelete) ...[
                    const Text(
                      '確定要刪除這本的閱讀紀錄嗎？',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: textColor, fontSize: 14),
                    ),
                    const SizedBox(height: 12),
                    button('刪除', const Color(0xFFD9443A), () {
                      setState(() => _menuIndex = null);
                      _sendGesture('shelfDelete', _shelfTab.toDouble(),
                          index.toDouble());
                    }),
                  ] else ...[
                    button(
                      item.hidden ? '取消隱藏' : '隱藏',
                      const Color(0xFFFF7A59),
                      () {
                        setState(() => _menuIndex = null);
                        _sendGesture('shelfHide', _shelfTab.toDouble(),
                            index.toDouble(), {'hide': !item.hidden});
                      },
                    ),
                    // 刪除紀錄只有最近閱讀有（收藏分頁的不是閱讀紀錄）
                    if (_shelfTab == 0) ...[
                      const SizedBox(height: 8),
                      button('刪除紀錄', const Color(0x55D9443A),
                          () => setState(() => _menuConfirmDelete = true)),
                    ],
                  ],
                  const SizedBox(height: 8),
                  button('取消', const Color(0x22FFFFFF),
                      () => setState(() => _menuIndex = null)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  // ---------- 小說分頁：套書兩層 ----------

  static const _headerRect = Rect.fromLTWH(14, 6, 60, 86);

  int get _novelTabIndex => _shelf?.indexWhere((t) => t.novel) ?? -1;

  bool get _isNovelTab => _novelTabIndex >= 0 && _shelfTab == _novelTabIndex;

  void _requestSeriesCovers() {
    final id = _openSeriesId;
    final t = _novelTabIndex;
    if (id == null || t < 0) return;
    final i = _shelf![t].items.indexWhere((e) => e.id == id);
    if (i >= 0) _sendGesture('shelfExpand', t.toDouble(), i.toDouble());
  }

  void _openNovelItem(_ShelfTab tab, int i) {
    final item = tab.items[i];
    if (item.books == null || item.id == null) {
      _sendGesture('shelfOpen', _shelfTab.toDouble(), i.toDouble());
      return;
    }
    // 封面在書架上的位置：動畫從這裡飛到套書頁的左上角
    Rect? from;
    final coverBox = GlobalObjectKey('novelcover:$i').currentContext?.findRenderObject();
    final stackBox = _shelfStackKey.currentContext?.findRenderObject();
    if (coverBox is RenderBox && stackBox is RenderBox && coverBox.attached) {
      from = coverBox.localToGlobal(Offset.zero, ancestor: stackBox) & coverBox.size;
    }
    setState(() {
      _expandFrom = from;
      _openSeriesId = item.id;
    });
    if (_reduceMotion) {
      _expand.value = 1;
    } else {
      _expand.forward(from: 0);
    }
    _sendGesture('shelfExpand', _shelfTab.toDouble(), i.toDouble());
  }

  void _collapseSeries() {
    // 收回時封面飛回原本的位置
    final t = _novelTabIndex;
    if (t >= 0 && _openSeriesId != null) {
      final i = _shelf![t].items.indexWhere((e) => e.id == _openSeriesId);
      final coverBox = GlobalObjectKey('novelcover:$i').currentContext?.findRenderObject();
      final stackBox = _shelfStackKey.currentContext?.findRenderObject();
      if (coverBox is RenderBox && stackBox is RenderBox && coverBox.attached) {
        _expandFrom = coverBox.localToGlobal(Offset.zero, ancestor: stackBox) & coverBox.size;
      }
    }
    if (_reduceMotion) {
      setState(() {
        _expand.value = 0;
        _openSeriesId = null;
      });
      return;
    }
    _expand.reverse().whenCompleteOrCancel(() {
      if (mounted && _expand.value == 0) setState(() => _openSeriesId = null);
    });
  }

  Widget _coverBox(_ShelfItem item, {double radius = 6}) {
    const subColor = Color(0xFF9E97AD);
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: ColoredBox(
        color: const Color(0xFF2A2433),
        child: item.cover == null
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(6),
                  child: Text(
                    item.title,
                    maxLines: 4,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: subColor, fontSize: 11),
                  ),
                ),
              )
            : RawImage(
                image: item.cover,
                fit: BoxFit.cover,
                width: double.infinity,
                height: double.infinity,
                filterQuality: FilterQuality.medium,
              ),
      ),
    );
  }

  Widget _novelTile(_ShelfItem item, VoidCallback onTap, {Key? coverKey, VoidCallback? onLongPress}) {
    const textColor = Color(0xFFEDE7F6);
    const subColor = Color(0xFF9E97AD);
    const accent = Color(0xFFFF7A59);
    final stacked = item.books != null;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      onLongPress: onLongPress,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                if (stacked) ...[
                  Positioned.fill(
                    child: Transform.translate(
                      offset: const Offset(6, -5),
                      child: const DecoratedBox(
                        decoration: BoxDecoration(
                          color: Color(0xFF3A3342),
                          borderRadius: BorderRadius.all(Radius.circular(6)),
                        ),
                      ),
                    ),
                  ),
                  Positioned.fill(
                    child: Transform.translate(
                      offset: const Offset(3, -2.5),
                      child: const DecoratedBox(
                        decoration: BoxDecoration(
                          color: Color(0xFF4A4254),
                          borderRadius: BorderRadius.all(Radius.circular(6)),
                        ),
                      ),
                    ),
                  ),
                ],
                Positioned.fill(
                  child: KeyedSubtree(key: coverKey, child: _coverBox(item)),
                ),
                if ((item.progress ?? 0) > 0)
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    height: 3,
                    child: ClipRRect(
                      borderRadius: const BorderRadius.vertical(bottom: Radius.circular(6)),
                      child: FractionallySizedBox(
                        alignment: Alignment.centerLeft,
                        widthFactor: item.progress!.clamp(0.0, 1.0),
                        child: const ColoredBox(color: accent),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 4),
          Text(
            item.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: textColor, fontSize: 12, height: 1.2),
          ),
          if (item.subtitle.isNotEmpty)
            Text(
              item.subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: subColor, fontSize: 10.5),
            ),
        ],
      ),
    );
  }

  Widget _buildNovel(_ShelfTab tab) {
    const subColor = Color(0xFF9E97AD);
    final items = tab.items;
    if (items.isEmpty) {
      return Center(
        child: Text(tab.empty ?? '還沒有小說',
            textAlign: TextAlign.center,
            style: const TextStyle(color: subColor, fontSize: 15)),
      );
    }
    final openIndex =
        _openSeriesId == null ? -1 : items.indexWhere((e) => e.id == _openSeriesId);
    const delegate = SliverGridDelegateWithMaxCrossAxisExtent(
      maxCrossAxisExtent: _maxExtent,
      mainAxisSpacing: _spacing + 6,
      crossAxisSpacing: _spacing,
      childAspectRatio: 0.52,
    );
    return Stack(
      key: _shelfStackKey,
      fit: StackFit.expand,
      children: [
        // 第一層：套書
        AnimatedBuilder(
          animation: _expand,
          builder: (context, child) {
            final t = Curves.easeOut.transform(_expand.value.clamp(0.0, 1.0));
            return IgnorePointer(
              ignoring: openIndex >= 0,
              child: Opacity(
                opacity: 1 - t,
                child: Transform.scale(scale: 1 - 0.05 * t, child: child),
              ),
            );
          },
          child: GridView.builder(
            key: _novelGridKey,
            controller: _novelScroll,
            padding: _pad,
            gridDelegate: delegate,
            // 拖曳中不要讓格子跟著捲
            physics: _dragIndex != null ? const NeverScrollableScrollPhysics() : null,
            itemCount: items.length,
            findChildIndexCallback: (key) {
              final j = items.indexWhere((e) => ObjectKey(e) == key);
              return j < 0 ? null : j;
            },
            itemBuilder: (context, i) {
              final dragging = _dragIndex == i;
              // 長按不動：選單（加入套書、刪除）；長按拖曳：換位置
              return ReorderSlide(
                key: ObjectKey(items[i]),
                index: i,
                slot: (j) => _slot(j, novel: true),
                child: PressScale(child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onLongPressStart: (_) => setState(() {
                  _dragFrom = i;
                  _dragIndex = i;
                  _dragMoved = false;
                }),
                onLongPressMoveUpdate: (d) {
                  if (d.offsetFromOrigin.distance > 12) _dragMoved = true;
                  if (!_dragMoved) return;
                  final target = _gridIndexAt(d.globalPosition, items.length, novel: true);
                  if (target != null) _dragTo(items, target);
                },
                onLongPressEnd: (_) {
                  if (!_dragMoved) {
                    setState(() {
                      _menuConfirmDelete = false;
                      _menuPickSeries = false;
                      _menuIndex = _dragIndex;
                      _dragFrom = _dragIndex = null;
                    });
                    return;
                  }
                  _endDrag();
                },
                onLongPressCancel: () {
                  if (_dragIndex != null) _endDrag();
                },
                child: AnimatedScale(
                  scale: dragging ? 1.08 : 1.0,
                  duration: const Duration(milliseconds: 120),
                  child: Opacity(
                    opacity: items[i].hidden
                        ? 0.45
                        : _dragIndex != null && !dragging
                            ? 0.75
                            : 1.0,
                    child: _novelTile(
                      items[i],
                      () => _openNovelItem(tab, i),
                      coverKey: GlobalObjectKey('novelcover:$i'),
                    ),
                  ),
                ),
              )));
            },
          ),
        ),
        if (openIndex >= 0)
          AnimatedBuilder(
            animation: _expand,
            builder: (context, _) => _buildSeries(items[openIndex], openIndex, delegate),
          ),
      ],
    );
  }

  /// 第二層：封面從書架上的位置飛到左上角，標題滑進來，每一本由下往上浮出。
  Widget _buildSeries(_ShelfItem series, int index, SliverGridDelegate delegate) {
    const textColor = Color(0xFFEDE7F6);
    const subColor = Color(0xFF9E97AD);
    const accent = Color(0xFFFF7A59);
    final v = _expand.value;
    final reversing = _expand.status == AnimationStatus.reverse;
    final move = (reversing ? Curves.easeInCubic : Curves.easeInOutCubic)
        .transform((v / 0.55).clamp(0.0, 1.0));
    final from = _expandFrom ?? _headerRect;
    final rect = Rect.lerp(from, _headerRect, move)!;
    final header = Curves.easeOutCubic.transform(((v - 0.3) / 0.5).clamp(0.0, 1.0));
    final books = series.books ?? const <_ShelfItem>[];
    return Stack(
      fit: StackFit.expand,
      children: [
        // 標題和返回
        Positioned(
          left: _headerRect.right + 14,
          top: _headerRect.top,
          right: 12,
          height: _headerRect.height,
          child: Opacity(
            opacity: header,
            child: Transform.translate(
              offset: Offset(18 * (1 - header), 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    series.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        color: textColor, fontSize: 15, fontWeight: FontWeight.w700, height: 1.25),
                  ),
                  const SizedBox(height: 2),
                  Text('${books.length} 本',
                      style: const TextStyle(color: subColor, fontSize: 12)),
                  const SizedBox(height: 6),
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: _collapseSeries,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                      decoration: BoxDecoration(
                        border: Border.all(color: accent, width: 1.5),
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: const Text('‹ 回到書架',
                          style: TextStyle(color: accent, fontSize: 12, fontWeight: FontWeight.w600)),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        // 每一本
        Positioned(
          left: 0,
          right: 0,
          top: _headerRect.bottom + 8,
          bottom: 0,
          child: IgnorePointer(
            ignoring: v < 0.5,
            child: GridView.builder(
              padding: _pad,
              gridDelegate: delegate,
              itemCount: books.length,
              itemBuilder: (context, i) {
                final delay = 0.4 + math.min(i, 10) * 0.035;
                final t = Curves.easeOutCubic
                    .transform(((v - delay) / 0.3).clamp(0.0, 1.0));
                final o = ((v - delay) / 0.3).clamp(0.0, 1.0);
                return Opacity(
                  opacity: o,
                  child: Transform.translate(
                    offset: Offset(0, 28 * (1 - t)),
                    child: Transform.scale(
                      scale: 0.9 + 0.1 * t,
                      child: _novelTile(
                        books[i],
                        () => _sendGesture('shelfOpen', _shelfTab.toDouble(),
                            index.toDouble(), {'sub': i}),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
        // 飛行中的套書封面
        Positioned.fromRect(
          rect: rect,
          child: GestureDetector(
            onTap: _collapseSeries,
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(6),
                boxShadow: [
                  BoxShadow(
                    color: const Color(0x66000000),
                    blurRadius: 6 + 10 * math.sin(move * math.pi),
                    offset: Offset(0, 2 + 6 * math.sin(move * math.pi)),
                  ),
                ],
              ),
              child: _coverBox(series),
            ),
          ),
        ),
      ],
    );
  }

  void _endDrag() {
    final from = _dragFrom, to = _dragIndex;
    setState(() => _dragFrom = _dragIndex = null);
    if (from != null && to != null && from != to) {
      _sendGesture('shelfMove', _shelfTab.toDouble(), from.toDouble(), {'to': to});
    }
  }

  Widget _pill(String text, bool selected, VoidCallback onTap, {double size = 14}) {
    const accent = Color(0xFFFF7A59);
    const textColor = Color(0xFFEDE7F6);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        margin: const EdgeInsets.only(right: 8),
        padding: EdgeInsets.symmetric(horizontal: size, vertical: size / 2),
        decoration: BoxDecoration(
          color: selected ? accent : const Color(0x22FFFFFF),
          borderRadius: BorderRadius.circular(18),
        ),
        child: Text(
          text,
          style: TextStyle(
            color: selected ? const Color(0xFF1B1420) : textColor,
            fontSize: size,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }

  /// 書架：上方是分頁（最近閱讀／收藏），收藏分頁多一排資料夾；
  /// 下方是封面格子，可以捲動。點一下在主畫面打開，長按拖曳調整位置。
  Widget _buildShelf(List<_ShelfTab> shelf) {
    final items = shelf.isEmpty ? const <_ShelfItem>[] : shelf[_shelfTab].items;
    final menu = _menuIndex;
    return Stack(
      fit: StackFit.expand,
      children: [
        _buildShelfBody(shelf),
        if (menu != null && menu < items.length)
          _buildShelfMenu(items[menu], menu, items),
      ],
    );
  }

  Widget _buildShelfBody(List<_ShelfTab> shelf) {
    const accent = Color(0xFFFF7A59);
    const textColor = Color(0xFFEDE7F6);
    const subColor = Color(0xFF9E97AD);
    final tab = shelf.isEmpty ? null : shelf[_shelfTab];
    final items = tab?.items ?? <_ShelfItem>[];
    final folders = tab?.folders;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
          child: Row(
            children: [
              for (var t = 0; t < shelf.length; t++)
                _pill(
                  '${shelf[t].title}  ${shelf[t].items.length}',
                  t == _shelfTab,
                  () => _onTabTap(t),
                ),
            ],
          ),
        ),
        if (folders != null && folders.isNotEmpty)
          SizedBox(
            height: 34,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              children: [
                _pill('全部', tab!.folder == null,
                    () => _sendGesture(tab.novel ? 'shelfNovelFolder' : 'shelfFolder', -1, 0),
                    size: 12),
                for (var i = 0; i < folders.length; i++)
                  _pill(folders[i], tab.folder == folders[i],
                      () => _sendGesture(tab.novel ? 'shelfNovelFolder' : 'shelfFolder',
                          i.toDouble(), 0),
                      size: 12),
              ],
            ),
          ),
        Expanded(
          child: tab != null && tab.novel
              ? _buildNovel(tab)
              : items.isEmpty
              ? Center(
                  child: Text(
                    _shelfTab == 0 ? '還沒有閱讀紀錄' : '還沒有收藏的漫畫',
                    style: const TextStyle(color: subColor, fontSize: 15),
                  ),
                )
              : GridView.builder(
                  key: _shelfGridKey,
                  controller: _shelfScroll,
                  padding: _pad,
                  // 拖曳中不要讓格子跟著捲
                  physics: _dragIndex != null
                      ? const NeverScrollableScrollPhysics()
                      : null,
                  gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                    maxCrossAxisExtent: _maxExtent,
                    mainAxisSpacing: _spacing,
                    crossAxisSpacing: _spacing,
                    childAspectRatio: _aspect,
                  ),
                  itemCount: items.length,
                  findChildIndexCallback: (key) {
                    final j = items.indexWhere((e) => ObjectKey(e) == key);
                    return j < 0 ? null : j;
                  },
                  itemBuilder: (context, i) {
                    final item = items[i];
                    final dragging = _dragIndex == i;
                    return ReorderSlide(
                      key: ObjectKey(item),
                      index: i,
                      slot: (j) => _slot(j),
                      child: PressScale(child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => _sendGesture(
                          'shelfOpen', _shelfTab.toDouble(), i.toDouble()),
                      onLongPressStart: (_) => setState(() {
                        _dragFrom = i;
                        _dragIndex = i;
                        _dragMoved = false;
                      }),
                      onLongPressMoveUpdate: (d) {
                        // 最近閱讀固定照閱讀時間排，不能拖曳換位
                        if (_shelfTab == 0) return;
                        if (d.offsetFromOrigin.distance > 12) _dragMoved = true;
                        if (!_dragMoved) return;
                        final target = _gridIndexAt(d.globalPosition, items.length);
                        if (target != null) _dragTo(items, target);
                      },
                      onLongPressEnd: (_) {
                        // 最近閱讀、收藏長按不動：跳出隱藏選單
                        if (!_dragMoved && _shelfTab <= 1) {
                          setState(() {
                            _menuConfirmDelete = false;
                            _menuPickSeries = false;
                            _menuIndex = _dragIndex;
                            _dragFrom = _dragIndex = null;
                          });
                          return;
                        }
                        _endDrag();
                      },
                      onLongPressCancel: () {
                        if (_dragIndex != null) _endDrag();
                      },
                      child: AnimatedScale(
                        scale: dragging ? 1.08 : 1.0,
                        duration: const Duration(milliseconds: 120),
                        child: Opacity(
                          opacity: item.hidden
                              ? 0.45
                              : _dragIndex != null && !dragging
                                  ? 0.75
                                  : 1.0,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Expanded(
                                child: Container(
                                  decoration: BoxDecoration(
                                    borderRadius: BorderRadius.circular(8),
                                    border: Border.all(
                                      color: dragging ? accent : const Color(0x00000000),
                                      width: 2,
                                    ),
                                  ),
                                  child: ClipRRect(
                                    borderRadius: BorderRadius.circular(6),
                                    child: ColoredBox(
                                      color: const Color(0xFF2A2433),
                                      child: item.cover == null
                                          ? Center(
                                              child: Padding(
                                                padding: const EdgeInsets.all(6),
                                                child: Text(
                                                  item.title,
                                                  maxLines: 4,
                                                  overflow: TextOverflow.ellipsis,
                                                  textAlign: TextAlign.center,
                                                  style: const TextStyle(
                                                      color: subColor, fontSize: 11),
                                                ),
                                              ),
                                            )
                                          : RawImage(
                                              image: item.cover,
                                              fit: BoxFit.cover,
                                              filterQuality: FilterQuality.medium,
                                            ),
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                item.hidden ? '（已隱藏）${item.title}' : item.title,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    color: textColor, fontSize: 12, height: 1.2),
                              ),
                            ],
                          ),
                        ),
                      ),
                    )));
                  },
                ),
        ),
      ],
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
