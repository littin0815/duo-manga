import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:dio/dio.dart' show CancelToken, DioException;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:venera/components/components.dart';
import 'package:venera/components/page_curl.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/context.dart';
import 'package:venera/foundation/dual_screen.dart';
import 'package:venera/foundation/dual_screen_shelf.dart';
import 'package:venera/foundation/gamepad.dart';
import 'package:venera/foundation/log.dart';
import 'package:venera/novel/novel_layout.dart';
import 'package:venera/novel/novel_manager.dart';
import 'package:venera/novel/novel_updates.dart';
import 'package:venera/novel/novel_models.dart';
import 'package:venera/novel/novel_text.dart';
import 'package:venera/novel/novel_tts.dart';
import 'package:venera/utils/volume.dart';
import 'package:venera/foundation/comic_type.dart';
import 'package:venera/foundation/history.dart';
import 'package:venera/foundation/reading_statistics.dart';
import 'package:venera/foundation/page_turn_speed.dart';

/// 閱讀設定：預設全部小說共用；開了「此小說特定設定」的書用自己的一份。
/// 轉向每本書各自記。
class NovelReaderSettings {
  static const _key = 'novelReader';
  static const _bookKey = 'novelReaderBooks';

  /// 這份設定是哪本書自己的；null 是全部小說共用的。
  String? bookId;

  static const themes = <(String, Color, Color)>[
    ('白', Color(0xFFFAF8F3), Color(0xFF2B2B2B)),
    ('米黃', Color(0xFFF3E9D2), Color(0xFF3E3426)),
    ('護眼綠', Color(0xFFCFE6D0), Color(0xFF21352A)),
    ('深色', Color(0xFF000000), Color(0xFFCFC8DA)),
  ];

  /// 閱讀模式：和漫畫一樣三種翻頁、三種連續捲動；auto 是翻頁，方向跟著排版
  /// （橫排由左到右、直排由右到左）。
  static const modes = <String, String>{
    'galleryLeftToRight': '左到右',
    'galleryRightToLeft': '右到左',
    'galleryTopToBottom': '上到下',
    'continuousTopToBottom': '上到下',
    'continuousLeftToRight': '左到右',
    'continuousRightToLeft': '右到左',
  };

  double fontSize = 22;
  double lineHeight = 1.8;
  double paragraphSpacing = 0.5;
  int theme = 1;

  /// auto：中文書直拿（直向）時直排、橫拿時橫排；h：一律橫排；v：中文一律直排。
  String writing = 'auto';
  String mode = 'auto';

  /// 翻頁動畫：book 仿書本、slide 滑動、none 沒有。
  String turnStyle = 'book';
  NovelScript script = NovelScript.original;
  bool translate = false;
  String target = 'zh-TW';

  /// AI 翻譯時一句原文接一句譯文對照著排（原文在前）。
  bool bilingual = false;

  static Map<String, dynamic> _bookMap() {
    final v = appdata.settings[_bookKey];
    return v is Map ? Map<String, dynamic>.from(v) : <String, dynamic>{};
  }

  /// 這本書開了自己的設定沒有。
  static bool isBookSpecific(String bookId) => _bookMap()[bookId] is Map;

  /// 開／關這本書自己的設定。開的時候從目前共用的設定複製一份當起點。
  static void setBookSpecific(String bookId, bool enabled) {
    final map = _bookMap();
    if (enabled) {
      map[bookId] = _toMap(load());
    } else {
      map.remove(bookId);
    }
    appdata.settings[_bookKey] = map;
    appdata.saveData();
  }

  /// [bookId] 有開自己的設定就讀那份，不然讀共用的。
  static NovelReaderSettings load([String? bookId]) {
    final s = NovelReaderSettings();
    var v = appdata.settings[_key];
    if (bookId != null) {
      final own = _bookMap()[bookId];
      if (own is Map) {
        v = own;
        s.bookId = bookId;
      }
    }
    if (v is Map) {
      s.fontSize = (v['fontSize'] as num?)?.toDouble() ?? s.fontSize;
      s.lineHeight = (v['lineHeight'] as num?)?.toDouble() ?? s.lineHeight;
      s.paragraphSpacing =
          (v['paragraphSpacing'] as num?)?.toDouble() ?? s.paragraphSpacing;
      s.theme = ((v['theme'] as num?)?.toInt() ?? s.theme).clamp(0, themes.length - 1);
      s.writing = v['writing'] as String? ?? s.writing;
      final mode = v['mode'] as String?;
      s.mode = mode != null && modes.containsKey(mode) ? mode : 'auto';
      final turn = v['turnStyle'] as String?;
      s.turnStyle = const ['book', 'slide', 'none'].contains(turn) ? turn! : 'book';
      s.script = NovelScript.fromName(v['script'] as String?);
      s.translate = v['translate'] == true;
      s.target = v['target'] as String? ?? s.target;
      s.bilingual = v['bilingual'] == true;
    }
    return s;
  }

  static Map<String, dynamic> _toMap(NovelReaderSettings s) => {
        'fontSize': s.fontSize,
        'lineHeight': s.lineHeight,
        'paragraphSpacing': s.paragraphSpacing,
        'theme': s.theme,
        'writing': s.writing,
        'mode': s.mode,
        'turnStyle': s.turnStyle,
        'script': s.script.name,
        'translate': s.translate,
        'target': s.target,
        'bilingual': s.bilingual,
      };

  void save() {
    final id = bookId;
    if (id == null) {
      appdata.settings[_key] = _toMap(this);
    } else {
      final map = _bookMap();
      map[id] = _toMap(this);
      appdata.settings[_bookKey] = map;
    }
    appdata.saveData();
  }

  Color get background => themes[theme].$2;
  Color get textColor => themes[theme].$3;

  static int turnsOf(String bookId) {
    final v = appdata.settings['novelTurns'];
    final t = v is Map ? v[bookId] : null;
    return t is num && const [0, 1, 3].contains(t.toInt()) ? t.toInt() : 0;
  }

  static void setTurns(String bookId, int turns) {
    final v = appdata.settings['novelTurns'];
    final map = v is Map ? Map<String, dynamic>.from(v) : <String, dynamic>{};
    map[bookId] = turns;
    appdata.settings['novelTurns'] = map;
    appdata.saveData();
  }
}

/// 一頁（含頁尾）：翻頁動畫要畫的東西。
typedef _Snap = (NovelPage?, (String, String));

/// 進行中的翻頁動畫。[to] 還沒有時整個畫面蓋著 [from]（正在排下一章）。
class _Turn {
  _Turn(this.from, this.forward);

  final _Snap from;
  _Snap? to;
  final bool forward;

  /// 跨兩屏翻頁（紙繞著兩屏之間的轉軸翻過去，下屏同步做另一半）。
  bool cross = false;

  /// 拖曳翻頁：放手決定翻過去後才真的換頁。
  VoidCallback? commit;
}

class NovelReaderPage extends StatefulWidget {
  const NovelReaderPage({super.key, required this.book, this.startSection});

  final Novel book;

  /// 從第幾段的開頭讀起；null 是接著上次讀到的地方。
  final int? startSection;

  @override
  State<NovelReaderPage> createState() => _NovelReaderPageState();
}

class _NovelReaderPageState extends State<NovelReaderPage>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  // ---------- 閱讀統計：App 在前景、閱讀器開著的時間（和漫畫一樣每 30 秒記一次） ----------
  final _readingTime = ReadingTimeTracker();
  Timer? _readingCheckpoint;

  void _startReadingTime() {
    if (_readingTime.isActive) return;
    _readingTime.start();
    _readingCheckpoint ??= Timer.periodic(
      const Duration(seconds: 30),
      (_) => _recordReading(_readingTime.checkpoint()),
    );
  }

  void _stopReadingTime() {
    _readingCheckpoint?.cancel();
    _readingCheckpoint = null;
    _recordReading(_readingTime.stop());
  }

  void _recordReading(ReadingTimeSlice? slice) {
    if (slice == null || slice.duration <= Duration.zero) return;
    HistoryManager().recordReadingDuration(
      id: book.id,
      type: ComicType.novel,
      title: book.title,
      subtitle: book.author,
      cover: NovelManager().coverPathOf(book) ?? '',
      startedAt: slice.startedAt,
      duration: slice.duration,
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _startReadingTime();
    } else if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) {
      _stopReadingTime();
    }
  }

  late final Novel book = widget.book;
  late var settings = NovelReaderSettings.load(book.id);
  late int turns = NovelReaderSettings.turnsOf(book.id);

  late int section = (widget.startSection ?? book.section)
      .clamp(0, math.max(0, book.sections.length - 1));

  /// 要回到的位置（段內字元位置）；排好版後換算成頁。
  late int _anchor = widget.startSection == null ? book.offset : 0;
  int spread = 0;

  SectionLayout? layout;
  NovelStyle? style;
  NovelPainter? painter;
  Size? _mainSize;
  Size? _laidOutFor;

  /// 每段排好的版：section -> (版面代號, 版面)。
  final _layouts = <int, (String, SectionLayout)>{};

  /// 轉換過（翻譯、簡繁）的內容：section -> (轉換代號, 內容)。
  final _blocks = <int, (String, List<NovelBlock>)>{};
  final _images = <String, ui.Image>{};

  bool _menu = false;
  bool _panel = false;
  String? _busy;
  bool _navigating = false;
  int _otherRequest = 0;
  bool _skipAnchor = false;
  String? _error;

  VolumeListener? _volume;

  // 翻頁動畫
  late final AnimationController _anim = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 360),
  );
  _Turn? _turn;
  double _dragDist = 0;

  /// 拖曳在另一個方向（橫排時是上下）移動的距離：上下滑比左右多，就當作上下滑翻頁。
  double _dragCross = 0;
  bool _dragTried = false;

  // 連續捲動
  final _scroll = ScrollController();
  final _panelScroll = ScrollController();
  static const _pad = 24.0;
  Timer? _scrollIdle;
  final _sent = <String>{};
  final _stripLoading = <String>{};
  int _stripEpoch = -1;
  String? _lastStrip;
  bool _stripScheduled = false;

  bool get dual => DualScreen.available;
  bool get _continuous => settings.mode.startsWith('continuous');
  int get perSpread => dual && !_continuous ? 2 : 1;

  /// 主畫面放前面那一頁：依閱讀方向和另一個螢幕在畫面上的位置決定
  /// （左到右時左邊的螢幕放前一頁、右到左時右邊的、上下疊時上面的）。
  bool get _mainFirst => DualScreen.mainShowsEarlier(turns, rtl: _rtl);

  /// 一組裡主畫面是第幾頁。
  int get _mainSlot => perSpread == 1 || _mainFirst ? 0 : 1;

  /// 實際用的閱讀模式（auto 換成對應排版的翻頁方向）。
  String get _mode {
    if (_continuous) {
      // 連續捲動跟著文字走：橫排只能上下捲，直排只能左右捲
      if (style?.vertical != true) return 'continuousTopToBottom';
      return settings.mode == 'continuousLeftToRight'
          ? 'continuousLeftToRight'
          : 'continuousRightToLeft';
    }
    if (settings.mode != 'auto') return settings.mode;
    return style?.vertical == true ? 'galleryRightToLeft' : 'galleryLeftToRight';
  }

  bool get _rtl => _mode.endsWith('RightToLeft');
  bool get _ttb => _mode.endsWith('TopToBottom');
  Axis get _axis => _ttb ? Axis.vertical : Axis.horizontal;

  CurlDirection get _curlDir => _ttb
      ? CurlDirection.up
      : _rtl
          ? CurlDirection.right
          : CurlDirection.left;

  bool get _bilingual => settings.translate && settings.bilingual;

  bool get _cjkBook {
    if (settings.translate) {
      final cjkTarget =
          settings.target.startsWith('zh') || settings.target.startsWith('ja');
      // 對照模式原文也在頁上：原文不是中日文就不能直排
      return cjkTarget && (!settings.bilingual || _originalCjk);
    }
    return _originalCjk;
  }

  bool get _originalCjk {
    final lang = book.language.toLowerCase();
    return book.format == NovelFormat.txt ||
        lang.startsWith('zh') ||
        lang.startsWith('ja') ||
        RegExp(r'[一-鿿]').hasMatch(book.title);
  }

  @override
  void initState() {
    super.initState();
    // 打開來讀就算看過新章節了（追更）
    NovelUpdates().markRead(book.id);
    WidgetsBinding.instance.addObserver(this);
    _startReadingTime();
    // 和漫畫共用「開始讀就移出稍後閱讀」設定
    if (appdata.settings['autoRemoveFromReadLater'] == true) {
      NovelManager().setReadLater(book.id, false);
    }
    NovelManager().sectionWeights(book).then((w) {
      _weights = w;
      _saveProgress();
    }, onError: (_) {});
    DualScreenShelf.enterReader();
    Gamepad.addOverride(_onKey);
    DualScreen.onGesture = _onOtherGesture;
    unawaited(DualScreen.open().then((_) => DualScreen.setUserTurns(turns)));
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    // 和漫畫閱讀器共用「音量鍵翻頁」設定
    if (appdata.settings['enableTurnPageByVolumeKey'] == true) {
      _volume = VolumeListener(
        onDown: () => _turnPage(true),
        onUp: () => _turnPage(false),
      )..listen();
    }
    _scroll.addListener(_onScroll);
    DualScreen.geometryVersion.addListener(_onGeometry);
  }

  /// 系統自動旋轉後，另一個螢幕該用直向還是橫向排版跟著變。
  void _onGeometry() {
    if (mounted && _mainSize != null) _relayout();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stopReadingTime();
    _gapTimer?.cancel();
    _playerIdle?.cancel();
    if (_player || _speaking) {
      _speaking = false;
      unawaited(NovelTts.stop());
      unawaited(NovelTts.keepAlive(false));
    }
    if (NovelTts.onDone == _onTtsDone) NovelTts.onDone = null;
    if (NovelTts.onError == _onTtsError) NovelTts.onError = null;
    _noticeTimer?.cancel();
    _saveProgress();
    _volume?.cancel();
    _scrollIdle?.cancel();
    _anim.dispose();
    DualScreen.geometryVersion.removeListener(_onGeometry);
    _scroll.dispose();
    _panelScroll.dispose();
    Gamepad.removeOverride(_onKey);
    if (DualScreen.onGesture == _onOtherGesture) DualScreen.onGesture = null;
    for (final (_, l) in _layouts.values) {
      l.dispose();
    }
    _layouts.clear();
    painter?.dispose();
    final imgs = [..._images.values];
    _images.clear();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      for (final i in imgs) {
        i.dispose();
      }
    });
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    unawaited(DualScreenShelf.show());
    super.dispose();
  }

  // ---------- 版面 ----------

  double get _dpr => MediaQuery.maybeDevicePixelRatioOf(context) ?? 1;

  /// 另一個螢幕的大小（主畫面的邏輯像素）。
  Size get _otherSize {
    final w = DualScreen.otherWidth / _dpr, h = DualScreen.otherHeight / _dpr;
    if (w <= 0 || h <= 0) return _mainSize ?? const Size(400, 600);
    final s = Size(w, h);
    // App 內的旋轉加上系統自動旋轉（直拿時上屏被轉成直向），合起來是奇數次
    // 就表示另一個螢幕要當直向排版
    return (turns + DualScreen.displayTurns).isOdd ? s.flipped : s;
  }

  /// 另一個螢幕的像素密度 ÷ 主畫面的。兩塊面板密度不同（RP Duo 上屏 401 PPI、
  /// 下屏 356 PPI），照這個換算，兩邊的字看起來才會一樣大（同雙屏瀏覽器）。
  double get _ppiScale {
    final m = _mainSize;
    if (!dual || m == null) return 1;
    final mMax = math.max(m.width, m.height) * _dpr;
    final mMin = math.min(m.width, m.height) * _dpr;
    final oMax = math.max(DualScreen.otherWidth, DualScreen.otherHeight);
    final oMin = math.min(DualScreen.otherWidth, DualScreen.otherHeight);
    bool near(double a, int b) => (a - b).abs() < 64;
    // (上屏長邊, 短邊, PPI), (下屏長邊, 短邊, PPI)
    final devices = <((int, int, double), (int, int, double))>[
      ((1920, 1080, 401), (1280, 960, 356)), // Retroid Pocket Duo
      (
        (1920, 1080, 2202.9 / 6.0),
        (1240, 1080, 1644.4 / 3.92),
      ), // AYN Thor
    ];
    for (final (top, bottom) in devices) {
      for (final (main, other) in [(top, bottom), (bottom, top)]) {
        if (near(mMax, main.$1) &&
            near(mMin, main.$2) &&
            oMax == other.$1 &&
            oMin == other.$2) {
          return other.$3 / main.$3;
        }
      }
    }
    return 1;
  }

  /// 另一個螢幕的大小，換成「看起來和主畫面一樣大」的單位。
  Size get _otherLogical => _otherSize / _ppiScale;

  /// 連續模式一塊的大小：沿捲動方向是主畫面的長度，另一邊取兩個螢幕中較窄的
  /// （雙屏時兩邊的字才接得起來、一樣大）。
  Size get _tileSize {
    final main = _mainSize!;
    var cross = _ttb ? main.width : main.height;
    if (dual) {
      final o = _otherLogical;
      cross = math.min(cross, _ttb ? o.width : o.height);
    }
    final along = _ttb ? main.height : main.width;
    return _ttb ? Size(cross, along) : Size(along, cross);
  }

  double get _tileExtent => _ttb ? _tileSize.height : _tileSize.width;

  List<Size> get _sizes {
    if (_continuous) return [_tileSize];
    final main = _mainSize!;
    if (!dual) return [main];
    final other = _otherLogical;
    return _mainSlot == 0 ? [main, other] : [other, main];
  }

  NovelStyle _makeStyle(Size main) {
    final cjk = _cjkBook;
    final vertical = cjk &&
        (settings.writing == 'v' ||
            (settings.writing == 'auto' && main.height > main.width));
    var margin = const EdgeInsets.fromLTRB(28, 26, 28, 34);
    if (_continuous) {
      // 文字順著捲動方向流下去，接縫那兩邊不留白，看起來是連續的一長條
      margin = vertical
          ? const EdgeInsets.symmetric(vertical: 26)
          : const EdgeInsets.symmetric(horizontal: 28);
    }
    return NovelStyle(
      fontSize: settings.fontSize,
      lineHeight: settings.lineHeight,
      paragraphSpacing: settings.paragraphSpacing,
      margin: margin,
      textColor: settings.textColor,
      background: settings.background,
      vertical: vertical,
      cjk: cjk,
      // 直排選「左到右」：欄也由左往右排，第一欄在最左邊
      columnsLtr: vertical &&
          (settings.mode == 'continuousLeftToRight' ||
              settings.mode == 'galleryLeftToRight'),
    );
  }

  String get _transformKey =>
      '${settings.translate ? settings.target : '-'}|${_bilingual ? 'bi' : ''}|${settings.script.name}';

  Future<List<NovelBlock>> _loadBlocks(int s) async {
    final key = _transformKey;
    final cached = _blocks[s];
    if (cached != null && cached.$1 == key) return cached.$2;
    var blocks = await NovelManager().loadSection(book, s);
    if (settings.translate) {
      if (!NovelTranslator.isConfigured) {
        throw '還沒有設定 AI 翻譯服務：請到「設定 → 圖片翻譯」設定 AI 服務';
      }
      // 對照模式逐句翻譯：一句原文接一句譯文
      blocks = await (_bilingual
          ? NovelTranslator.translateBilingual
          : NovelTranslator.translate)(
        book,
        s,
        blocks,
        settings.target,
        onProgress: (done, total) {
          if (s != section || !mounted) return;
          _setBusy('AI 翻譯中 $done / $total ${_bilingual ? '句' : '段'}');
        },
      );
    }
    blocks = convertScript(blocks, settings.script);
    // 只留目前這段附近的
    _blocks.removeWhere((k, _) => (k - section).abs() > 2);
    _blocks[s] = (key, blocks);
    return blocks;
  }

  String _layoutKey() =>
      '${style!.signature(_mainSize!)}|${_sizes.map((s) => '${s.width.round()}x${s.height.round()}').join(',')}|$_transformKey';

  Future<SectionLayout> _loadLayout(int s) async {
    final key = _layoutKey();
    final cached = _layouts[s];
    if (cached != null && cached.$1 == key) return cached.$2;
    final blocks = await _loadBlocks(s);
    final l = NovelLayout.paginate(blocks, _sizes, style!);
    final replaced = _layouts.remove(s)?.$2;
    if (replaced != null) _disposeLater(replaced.dispose);
    // 只留前後各一段
    final far = _layouts.keys.where((k) => (k - section).abs() > 1).toList();
    for (final k in far) {
      final old = _layouts.remove(k)!.$2;
      if (!identical(old, layout)) _disposeLater(old.dispose);
    }
    _layouts[s] = (key, l);
    return l;
  }

  /// 畫面可能還在用舊的版面：等新的畫上去之後再釋放。
  void _disposeLater(VoidCallback dispose) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      WidgetsBinding.instance.addPostFrameCallback((_) => dispose());
      WidgetsBinding.instance.scheduleFrame();
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  void _setBusy(String? message) {
    if (!mounted) return;
    setState(() => _busy = message);
    if (message != null && dual) {
      DualScreen.showMessage(message, background: settings.background.toARGB32());
    }
  }

  /// 目前看到的第一個字。
  int? _currentStart() {
    final l = layout;
    if (l == null || l.pages.isEmpty) return null;
    if (_continuous) return l.pages[_contIndex.clamp(0, l.pages.length - 1)].start;
    return _currentPage(0)?.start;
  }

  /// 版面大小、樣式或內容轉換變了：重新排目前這段，回到同一個位置。
  Future<void> _relayout() async {
    if (_mainSize == null) return;
    if (!_skipAnchor) {
      final start = _currentStart();
      if (start != null) _anchor = start;
    }
    _skipAnchor = false;
    _finishTurnNow();
    style = _makeStyle(_mainSize!);
    final oldPainter = painter;
    if (oldPainter != null) _disposeLater(oldPainter.dispose);
    painter = NovelPainter(style!);
    _laidOutFor = _mainSize;
    _lastStrip = null;
    await _show(section, anchor: _anchor);
  }

  /// 顯示第 [s] 段：[anchor] 是要回到的字元位置；[last] 為 true 是跳到最後。
  Future<bool> _show(int s, {int anchor = 0, bool last = false}) async {
    if (book.sections.isEmpty) {
      setState(() => _error = '這本書沒有內容');
      return false;
    }
    s = s.clamp(0, book.sections.length - 1);
    final needsWork = _layouts[s]?.$1 != (_mainSize == null ? null : _layoutKey());
    if (needsWork) _setBusy(settings.translate ? 'AI 翻譯中…' : '排版中…');
    try {
      final l = await _loadLayout(s);
      if (!mounted) return false;
      final spreads = (l.pages.length + perSpread - 1) ~/ perSpread;
      setState(() {
        section = s;
        layout = l;
        spread = last
            ? spreads - 1
            : (l.pageOf(anchor) ~/ perSpread).clamp(0, math.max(0, spreads - 1));
        _busy = null;
        _error = null;
      });
      if (_continuous) {
        final index = last ? l.pages.length - 1 : l.pageOf(anchor);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !_scroll.hasClients) return;
          final p = _scroll.position;
          final target = last
              ? p.maxScrollExtent
              : index == 0
                  ? 0.0
                  : _pad + index * _tileExtent;
          _scroll.jumpTo(target.clamp(p.minScrollExtent, p.maxScrollExtent));
          _afterChange();
        });
      } else {
        _afterChange();
      }
      return true;
    } catch (e, st) {
      Log.error('Novel', 'Failed to open section $s: $e', st);
      if (!mounted) return false;
      setState(() {
        _busy = null;
        _error = e.toString();
      });
      if (dual) {
        DualScreen.showMessage(e.toString(), background: settings.background.toARGB32());
      }
      return false;
    }
  }

  NovelPage? _pageAt(int spreadIndex, int slot) {
    final l = layout;
    if (l == null) return null;
    final i = spreadIndex * perSpread + slot;
    return i >= 0 && i < l.pages.length ? l.pages[i] : null;
  }

  NovelPage? _currentPage(int slot) => _pageAt(spread, slot);

  int get _spreadCount {
    final l = layout;
    if (l == null) return 1;
    return (l.pages.length + perSpread - 1) ~/ perSpread;
  }

  /// 連續模式：畫面最上（最前）那一塊是第幾塊。
  int get _contIndex {
    final l = layout;
    if (l == null || l.pages.isEmpty || !_scroll.hasClients) return 0;
    final i = ((_scroll.position.pixels - _pad + 1) / _tileExtent).floor();
    return i.clamp(0, l.pages.length - 1);
  }

  String get _chapterTitle {
    String title = book.title;
    for (final t in book.toc) {
      if (t.section <= section) title = t.title;
    }
    return title;
  }

  (String, String) _footerAt(int spreadIndex, int slot) {
    final l = layout;
    if (l == null) return ('', '');
    final i = spreadIndex * perSpread + slot;
    return (settings.script.apply(_chapterTitle), '${i + 1} / ${l.pages.length}');
  }

  (String, String) _footer(int slot) => _footerAt(spread, slot);

  _Snap _snap() => (_currentPage(_mainSlot), _footer(_mainSlot));

  // ---------- 翻頁 ----------

  Future<bool> _next() async {
    if (_navigating || layout == null) return false;
    if (spread + 1 < _spreadCount) {
      setState(() => spread++);
      _afterChange();
      return true;
    }
    if (section + 1 >= book.sections.length) {
      context.showMessage(message: '已經是最後一頁');
      return false;
    }
    _navigating = true;
    try {
      return await _show(section + 1);
    } finally {
      _navigating = false;
    }
  }

  Future<bool> _prev() async {
    if (_navigating || layout == null) return false;
    if (spread > 0) {
      setState(() => spread--);
      _afterChange();
      return true;
    }
    if (section == 0) {
      context.showMessage(message: '已經是第一頁');
      return false;
    }
    _navigating = true;
    try {
      return await _show(section - 1, last: true);
    } finally {
      _navigating = false;
    }
  }

  Future<void> _jumpSection(int s) async {
    if (_navigating) return;
    _finishTurnNow();
    _navigating = true;
    try {
      await _show(s);
    } finally {
      _navigating = false;
    }
  }

  /// 往前／往後翻一頁（按鍵、點擊、音量鍵、另一個螢幕都走這裡）。
  Future<void> _turnPage(bool forward) async {
    if (!mounted || layout == null) return;
    if (_continuous) return _scrollTurn(forward);
    _finishTurnNow();
    if (settings.turnStyle == 'none') {
      forward ? await _next() : await _prev();
      return;
    }
    final turn = _Turn(_snap(), forward)..cross = _crossFlip;
    // 先用目前這頁蓋住畫面，換頁（可能要排下一章）好了再開始翻
    setState(() => _turn = turn);
    // 跨屏：下屏的新頁和翻頁指令一起送過去，兩邊各翻一半
    if (turn.cross) {
      // 往後翻：放後一頁那個螢幕的紙翻到放前一頁的螢幕；往前翻相反
      _pendingFlip = DualScreen.flipArgs(
        otherIsSource: forward == _mainFirst,
        duration: _flipDuration,
      );
    }
    final changed = forward ? await _next() : await _prev();
    _pendingFlip = null;
    if (!mounted || !identical(_turn, turn)) return;
    if (!changed) {
      setState(() => _turn = null);
      return;
    }
    // 新的那頁有插圖：等讀好再翻，不然翻過來的是「插圖載入中」
    final images = _imagesLoading;
    if (images != null) {
      await images.timeout(_imageWait, onTimeout: () => false);
      if (!mounted || !identical(_turn, turn)) return;
    }
    setState(() => turn.to = _snap());
    // 每次都從頭翻（上一次翻完動畫值停在終點，不重設的話下一頁就沒有動畫）
    _anim.value = _reversed(turn) ? 1 : 0;
    if (turn.cross) {
      // 等下屏收到新頁再一起開始（訊息送達、解碼大約幾十毫秒）
      final push = _otherPush;
      if (push != null) {
        await push.timeout(const Duration(milliseconds: 600), onTimeout: () {});
      }
      await Future.delayed(const Duration(milliseconds: 40));
      if (!mounted || !identical(_turn, turn)) return;
    }
    await _animateTurn(turn, complete: true);
  }

  // ---------- 朗讀 ----------

  /// 朗讀工具列開著：可以點句子選起點、播放暫停、上一句下一句。
  bool _player = false;

  /// 正在唸。工具列開著但沒在唸，就是暫停或還沒開始。
  bool _speaking = false;

  /// 暫停在句子中間，按播放可以接著唸（台灣語音才做得到）。
  bool _resumable = false;

  /// 工具列上方展開的小面板：'rate' 語速、'volume' 音量。
  String? _playerExtra;

  /// 工具列閒置一陣子就縮成半透明小圓鈕，點一下再展開。
  bool _playerMini = false;
  Timer? _playerIdle;
  static const _playerIdleDelay = Duration(seconds: 4);

  /// 有人在用工具列：展開，重新計時，閒置久了再縮小。
  void _touchPlayer() {
    _playerIdle?.cancel();
    if (_playerMini && mounted) setState(() => _playerMini = false);
    _playerIdle = Timer(_playerIdleDelay, () {
      if (!mounted || !_player) return;
      // 語速、音量面板開著表示還在調，先不要縮
      if (_playerExtra != null) {
        _touchPlayer();
        return;
      }
      setState(() => _playerMini = true);
    });
  }

  /// 每送一句加一；原生端回報的 done 不是最新這句就不理（被打斷的舊句子）。
  int _ttsGen = 0;
  List<TtsChunk> _ttsChunks = const [];

  /// 目前這句（唸到的、暫停的或點選的）；-1 是還沒有。
  int _ttsIndex = -1;
  int _ttsSection = -1;

  /// 唸到目前這句時翻到的位置；使用者自己翻走了，下一句就改從看到的那頁唸。
  (int, int)? _ttsAt;

  /// 句子之間的停頓。
  Timer? _gapTimer;

  String? get _ttsLang {
    if (settings.translate) return settings.target;
    final lang = book.language.trim();
    if (lang.isNotEmpty) return lang;
    return _originalCjk ? 'zh-TW' : 'en';
  }

  void _openPlayer() {
    NovelTts.onDone = _onTtsDone;
    NovelTts.onError = _onTtsError;
    // 朗讀時音量鍵恢復調整音量（不翻頁）
    _volume?.cancel();
    setState(() {
      _player = true;
      _menu = false;
      _panel = false;
    });
    _touchPlayer();
    _showNotice('點一下文字選從哪一句開始；直接按 ▶ 從這頁開頭唸');
  }

  void _closePlayer() {
    _stopTts();
    _playerIdle?.cancel();
    if (!mounted) return;
    _volume?.listen();
    setState(() {
      _player = false;
      _playerMini = false;
      _playerExtra = null;
      _ttsIndex = -1;
    });
    _refreshHighlight();
  }

  /// 停止（工具列還開著，停在目前這句）。
  void _stopTts() {
    _ttsGen++;
    _ttsAt = null;
    _gapTimer?.cancel();
    _resumable = false;
    unawaited(NovelTts.stop());
    unawaited(NovelTts.keepAlive(false));
    if (!mounted) return;
    _speaking = false;
    _refreshHighlight();
  }

  void _onTtsError(String message) {
    if (!mounted) return;
    _showNotice(message);
    _stopTts();
  }

  /// 閱讀頁自己的提示（幾秒後消失）。
  String? _notice;
  Timer? _noticeTimer;

  void _showNotice(String message) {
    _noticeTimer?.cancel();
    setState(() => _notice = message);
    _noticeTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) setState(() => _notice = null);
    });
  }

  Future<void> _togglePlay() => _speaking ? _pause() : _play();

  Future<void> _pause() async {
    if (!_speaking) return;
    _gapTimer?.cancel();
    setState(() => _speaking = false);
    unawaited(NovelTts.keepAlive(false));
    final gen = _ttsGen;
    final resumable = await NovelTts.pause();
    if (gen != _ttsGen) return;
    _resumable = resumable;
    // 系統語音的暫停其實是停掉了：之後就算回報唸完也不理
    if (!resumable) _ttsGen++;
  }

  /// 播放：暫停中就接著唸；點選過（而且還在畫面上）的句子從那句唸；不然從這頁開頭唸。
  Future<void> _play() async {
    if (layout == null || _speaking) return;
    // 選的下載語音檔案不齊（例如中國口音改用完整版模型）：先問要不要下載
    final speaker = NovelTts.speakerOf(NovelTts.voice);
    if (speaker != null && !await NovelTts.primeReady(speaker)) {
      if (!mounted || !await _downloadPrimeDialog(speaker) || !mounted) return;
    }
    NovelTts.onDone = _onTtsDone;
    NovelTts.onError = _onTtsError;
    final valid = _ttsSection == section && _ttsIndex >= 0 && _ttsIndex < _ttsChunks.length;
    setState(() => _speaking = true);
    unawaited(NovelTts.keepAlive(true, title: book.title));
    if (valid && _resumable) {
      _resumable = false;
      if (await NovelTts.resume()) return;
      if (!_speaking || !mounted) return;
      await _speakCurrent();
      return;
    }
    _resumable = false;
    if (valid && _chunkVisible(_ttsIndex)) {
      await _speakCurrent();
      return;
    }
    await _ttsFrom(_currentStart() ?? 0);
  }

  /// 這一段的句子（[force] 重新讀，例如要開始唸時，翻譯可能換過）。
  Future<bool> _loadChunks({bool force = false}) async {
    if (!force && _ttsSection == section && _ttsChunks.isNotEmpty) return true;
    final s = section;
    try {
      final blocks = await _loadBlocks(s);
      if (!mounted || s != section) return false;
      if (_ttsSection != s) _ttsIndex = -1;
      _ttsSection = s;
      _ttsChunks = NovelTts.chunks(blocks);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 第 [i] 句在不在目前看得到的頁上。
  bool _chunkVisible(int i) {
    final l = layout;
    if (l == null || i < 0 || i >= _ttsChunks.length) return false;
    final p = l.pageOf(_ttsChunks[i].start);
    if (_continuous) return p >= _contIndex && p <= _contIndex + 1;
    return p ~/ perSpread == spread;
  }

  /// 從這一段的 [offset] 那句開始唸。
  Future<void> _ttsFrom(int offset) async {
    if (!await _loadChunks(force: true)) {
      _stopTts();
      return;
    }
    if (!_speaking || !mounted) return;
    _ttsIndex = _ttsChunks.indexWhere((c) => c.end > offset);
    if (_ttsIndex < 0) return _ttsNextSection();
    await _speakCurrent();
  }

  /// 點了這一段的第 [offset] 個字：選它所在的那句（正在唸就直接跳過去唸）。
  Future<void> _selectOffset(int offset) async {
    if (!await _loadChunks()) return;
    if (!mounted || _ttsChunks.isEmpty) return;
    var i = _ttsChunks.indexWhere((c) => c.end > offset);
    if (i < 0) i = _ttsChunks.length - 1;
    _resumable = false;
    _ttsIndex = i;
    if (_speaking) {
      await _speakCurrent();
    } else {
      _refreshHighlight();
    }
  }

  /// 上一句／下一句。還沒有目前這句就從這頁開頭那句算。
  Future<void> _stepSentence(int delta) async {
    if (!await _loadChunks()) return;
    if (!mounted || _ttsChunks.isEmpty) return;
    var i = _ttsIndex;
    if (i < 0 || (!_speaking && !_chunkVisible(i))) {
      final start = _currentStart() ?? 0;
      i = _ttsChunks.indexWhere((c) => c.end > start);
      if (i < 0) i = _ttsChunks.length - 1;
    } else {
      i += delta;
    }
    if (i >= _ttsChunks.length) {
      if (_speaking) {
        _ttsGen++;
        unawaited(NovelTts.stop());
        await _ttsNextSection();
      }
      return;
    }
    if (i < 0) i = 0;
    _resumable = false;
    _ttsIndex = i;
    if (_speaking) {
      await _speakCurrent();
    } else {
      await _ttsShow(_ttsChunks[i].start);
      _refreshHighlight();
    }
  }

  /// 正在唸（或暫停、點選）的那句在這一段裡的位置（畫高亮用）；沒有是 null。
  (int, int)? get _ttsRange {
    if (!_player || _ttsSection != section) return null;
    if (_ttsIndex < 0 || _ttsIndex >= _ttsChunks.length) return null;
    final c = _ttsChunks[_ttsIndex];
    return (c.start, c.end);
  }

  /// 另一個螢幕上次送的頁有沒有畫高亮（有的話換句時要重送，把它擦掉）。
  bool _otherHighlighted = false;

  /// 目前這組的第 [slot] 頁有沒有唸到的字。
  bool _onPage(int slot) {
    final r = _ttsRange;
    final l = layout;
    if (r == null || l == null) return false;
    final i = spread * perSpread + slot;
    if (i < 0 || i >= l.pages.length) return false;
    final end = i + 1 < l.pages.length ? l.pages[i + 1].start : 1 << 30;
    return r.$1 < end && r.$2 > l.pages[i].start;
  }

  /// 換句或停止時重畫高亮：主畫面重建就好；另一個螢幕要重送那頁的圖。
  void _refreshHighlight() {
    if (!mounted) return;
    setState(() {});
    if (dual && !_continuous && (_otherHighlighted || _onPage(1 - _mainSlot))) {
      unawaited(_pushOtherWith(null));
    }
  }

  Future<void> _speakCurrent() async {
    final c = _ttsChunks[_ttsIndex];
    if (NovelTts.follow) await _ttsShow(c.start);
    if (!_speaking || !mounted) return;
    _refreshHighlight();
    _ttsAt = _continuous || !NovelTts.follow ? null : (section, spread);
    final id = '${++_ttsGen}';
    final next = _ttsIndex + 1 < _ttsChunks.length
        ? settings.script.apply(_ttsChunks[_ttsIndex + 1].text)
        : null;
    await NovelTts.speak(settings.script.apply(c.text), id, lang: _ttsLang, next: next);
  }

  /// 螢幕關著（或 App 在背景）：Flutter 不畫畫面，翻頁動畫會一直等不到下一格而卡住，
  /// 朗讀就停了。這時翻頁、換章都直接換，不跑動畫。
  bool get _screenOff => !SchedulerBinding.instance.framesEnabled;

  /// 確定唸的這句在畫面上：下一頁就照平常翻過去，跳得比較遠直接跳。
  Future<void> _ttsShow(int offset) async {
    final l = layout;
    if (l == null || l.pages.isEmpty) return;
    final index = l.pageOf(offset);
    if (_continuous) {
      if ((index > _contIndex || index < _contIndex) && _scroll.hasClients) {
        final p = _scroll.position;
        final to = (_pad + index * _tileExtent).clamp(p.minScrollExtent, p.maxScrollExtent);
        if (_screenOff) {
          _scroll.jumpTo(to);
          return;
        }
        await _scroll.animateTo(
          (_pad + index * _tileExtent).clamp(p.minScrollExtent, p.maxScrollExtent),
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeOutCubic,
        );
      }
      return;
    }
    final target = index ~/ perSpread;
    if (target == spread) return;
    if (target == spread + 1 && !_screenOff) {
      await _turnPage(true);
    } else {
      _finishTurnNow();
      setState(() => spread = target);
      _afterChange();
    }
  }

  void _onTtsDone(String id) {
    if (!_speaking || !mounted || id != '$_ttsGen') return;
    final at = _ttsAt;
    // 唸的時候使用者自己翻頁或換章：改從看到的那頁開頭唸
    if (section != _ttsSection || (at != null && at != (section, spread))) {
      unawaited(_ttsFrom(_currentStart() ?? 0));
      return;
    }
    _ttsIndex++;
    void go() {
      if (!_speaking || !mounted) return;
      if (_ttsIndex >= _ttsChunks.length) {
        unawaited(_ttsNextSection());
      } else {
        unawaited(_speakCurrent());
      }
    }

    final gap = NovelTts.gap;
    _gapTimer?.cancel();
    if (gap > 0) {
      _gapTimer = Timer(Duration(milliseconds: gap), go);
    } else {
      go();
    }
  }

  Future<void> _ttsNextSection() async {
    if (section + 1 >= book.sections.length) {
      _stopTts();
      if (mounted) _showNotice('已經唸完了');
      return;
    }
    if (!NovelTts.continueChapter) {
      _stopTts();
      if (mounted) _showNotice('這一章唸完了');
      return;
    }
    if (!_continuous && spread == _spreadCount - 1 && !_screenOff) {
      await _turnPage(true);
    } else {
      await _jumpSection(section + 1);
    }
    if (!_speaking || !mounted) return;
    await _ttsFrom(0);
  }

  /// 換語速：正在唸就用新語速重唸這句。
  void _setTtsRate(double r) {
    setState(() => NovelTts.rate = r);
    _respeak();
  }

  /// 設定改了（語速、音調、聲音）：正在唸或暫停中，這句用新設定重唸。
  void _respeak() {
    _resumable = false;
    if (_speaking && _ttsIndex >= 0 && _ttsIndex < _ttsChunks.length) {
      unawaited(_speakCurrent());
    }
  }

  /// 換聲音；台灣語音還沒下載就先問要不要下載。
  Future<void> _setTtsVoice(String v) async {
    if (v == NovelTts.voice) return;
    final speaker = NovelTts.speakerOf(v);
    if (speaker != null && !await NovelTts.primeReady(speaker)) {
      if (!mounted || !await _downloadPrimeDialog(speaker)) return;
    }
    if (!mounted) return;
    setState(() => NovelTts.voice = v);
    _respeak();
  }

  /// 點在 [fx]、[fy]（0..1）的位置是第幾個字；[other] 是另一個螢幕。
  int? _hitText(double fx, double fy, bool other) {
    final p = painter;
    final l = layout;
    final size = _mainSize;
    if (p == null || l == null || size == null) return null;
    if (_continuous) {
      if (other || !_scroll.hasClients) return null;
      final tile = _tileSize;
      final ext = _tileExtent;
      final pos = Offset(fx * size.width, fy * size.height);
      final off = _scroll.position.pixels;
      final double along;
      final double cross;
      if (_ttb) {
        along = pos.dy + off - _pad;
        cross = pos.dx - (size.width - tile.width) / 2;
      } else {
        along = (_rtl ? size.width - pos.dx : pos.dx) + off - _pad;
        cross = pos.dy - (size.height - tile.height) / 2;
      }
      final i = (along / ext).floor();
      if (i < 0 || i >= l.pages.length) return null;
      final within = along - i * ext;
      final local = _ttb
          ? Offset(cross, within)
          : Offset(_rtl ? ext - within : within, cross);
      return p.offsetAt(l.pages[i], local);
    }
    if (other && !dual) return null;
    final slot = other ? 1 - _mainSlot : _mainSlot;
    final page = _currentPage(slot);
    if (page == null) return null;
    final s = other ? _otherLogical : size;
    return p.offsetAt(page, Offset(fx * s.width, fy * s.height));
  }

  /// 朗讀工具列（像影片播放器）：浮在畫面下方，選單打開時藏起來。
  /// 朗讀工具列：閒置時縮成半透明小圓鈕，用的時候是完整的一條。
  Widget _buildPlayer(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final Widget child;
    if (_playerMini) {
      child = Opacity(
        key: const ValueKey('mini'),
        opacity: 0.5,
        child: Material(
          color: cs.surfaceContainerHigh,
          elevation: 4,
          shape: const CircleBorder(),
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: _touchPlayer,
            child: SizedBox(
              width: 56,
              height: 56,
              child: Icon(
                _speaking ? Icons.graphic_eq : Icons.play_arrow,
                size: 30,
                color: cs.primary,
              ),
            ),
          ),
        ),
      );
    } else {
      // 工具列上任何一點按都算在用，重新計時
      child = Listener(
        key: const ValueKey('full'),
        onPointerDown: (_) => _touchPlayer(),
        child: _buildPlayerBar(context),
      );
    }
    return AnimatedSwitcher(
      duration: _menuDuration,
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeInCubic,
      transitionBuilder: (child, animation) => FadeTransition(
        opacity: animation,
        child: ScaleTransition(scale: animation, child: child),
      ),
      child: child,
    );
  }

  Widget _buildPlayerBar(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final rate = NovelTts.rate;
    final volume = NovelTts.volume;
    Widget extra;
    switch (_playerExtra) {
      case 'rate':
        extra = Wrap(
          spacing: 8,
          children: [
            for (final r in NovelTts.rates)
              ChoiceChip(
                label: Text(NovelTts.rateLabel(r)),
                selected: rate == r,
                onSelected: (_) => _setTtsRate(r),
              ),
          ],
        );
      case 'volume':
        extra = SizedBox(
          width: 300,
          child: Row(
            children: [
              const Icon(Icons.volume_down, size: 20),
              Expanded(
                child: Slider(
                  value: volume,
                  onChanged: (v) => setState(() => NovelTts.volume = v),
                ),
              ),
              const Icon(Icons.volume_up, size: 20),
              SizedBox(
                width: 44,
                child: Text('${(volume * 100).round()}%', textAlign: TextAlign.end),
              ),
            ],
          ),
        );
      default:
        extra = const SizedBox.shrink();
    }
    return Material(
      color: cs.surfaceContainerHigh.withValues(alpha: 0.95),
      elevation: 6,
      borderRadius: BorderRadius.circular(28),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            AnimatedSize(
              duration: _menuDuration,
              curve: Curves.easeOutCubic,
              child: _playerExtra == null
                  ? const SizedBox(width: 0)
                  : Padding(padding: const EdgeInsets.fromLTRB(8, 8, 8, 0), child: extra),
            ),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  tooltip: '關閉朗讀',
                  onPressed: _closePlayer,
                  icon: const Icon(Icons.close),
                ),
                IconButton(
                  tooltip: '上一句',
                  onPressed: () => _stepSentence(-1),
                  icon: const Icon(Icons.skip_previous),
                ),
                IconButton.filled(
                  tooltip: _speaking ? '暫停' : '播放',
                  iconSize: 32,
                  // 全 App 的圖標色會蓋過實心按鈕的前景色，圖標就和底色一樣看不見
                  style: IconButton.styleFrom(foregroundColor: cs.onPrimary),
                  onPressed: _togglePlay,
                  icon: Icon(_speaking ? Icons.pause : Icons.play_arrow),
                ),
                IconButton(
                  tooltip: '下一句',
                  onPressed: () => _stepSentence(1),
                  icon: const Icon(Icons.skip_next),
                ),
                TextButton(
                  onPressed: () => setState(
                      () => _playerExtra = _playerExtra == 'rate' ? null : 'rate'),
                  child: Text(NovelTts.rateLabel(rate),
                      style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
                ),
                IconButton(
                  tooltip: '音量',
                  isSelected: _playerExtra == 'volume',
                  onPressed: () => setState(
                      () => _playerExtra = _playerExtra == 'volume' ? null : 'volume'),
                  icon: Icon(volume == 0 ? Icons.volume_off : Icons.volume_up),
                ),
                IconButton(
                  tooltip: '語音設定',
                  onPressed: _showTtsSettings,
                  icon: const Icon(Icons.tune),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// 語音設定：聲音、語速、音調、音量、停頓、翻頁與換章。
  Future<void> _showTtsSettings() async {
    // 各語音包（欣然、男聲、中國口音）下載好了沒，沒下載的話要下載多少 MB
    const packSpeakers = [0, 1, 1000];
    var ready = <bool>[false, false, false];
    var needMB = <int>[0, 0, 0];
    Future<void> refresh() async {
      ready = [for (final s in packSpeakers) await NovelTts.primeReady(s)];
      needMB = [for (final s in packSpeakers) await NovelTts.primeDownloadMB(s)];
    }

    await refresh();
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => _rotated(context, (context) {
        return StatefulBuilder(builder: (context, setDialog) {
          final cs = Theme.of(context).colorScheme;
          final prime = NovelTts.speakerOf(NovelTts.voice) != null;
          Widget label(String text) => Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                child: Text(text, style: TextStyle(fontSize: 13, color: cs.primary)),
              );
          Widget slider(String title, String value, Widget child) => Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Row(
                  children: [
                    SizedBox(width: 72, child: Text(title)),
                    Expanded(child: child),
                    SizedBox(width: 56, child: Text(value, textAlign: TextAlign.end)),
                  ],
                ),
              );
          Future<void> pick(String v) async {
            await _setTtsVoice(v);
            await refresh();
            setDialog(() {});
          }

          Widget primeTile(String value, String name, String desc, {Widget? extra}) {
            final speaker = NovelTts.speakerOf(value)!;
            final group = NovelTts.packOf(speaker);
            final delete = ready[group]
                ? IconButton(
                    tooltip: '刪除這個語音',
                    onPressed: () async {
                      await _deletePrime(speaker);
                      await refresh();
                      setDialog(() {});
                    },
                    icon: const Icon(Icons.delete_outline),
                  )
                : null;
            return RadioListTile<String>(
              value: value,
              title: Text(name),
              subtitle: Text(ready[group]
                  ? '$desc，離線'
                  : '$desc；需下載約 ${needMB[group]} MB'),
              secondary: extra == null && delete == null
                  ? null
                  : Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (extra != null) extra,
                        if (delete != null) delete,
                      ],
                    ),
            );
          }

          return AlertDialog(
            title: const Text('語音設定'),
            contentPadding: const EdgeInsets.only(top: 8, bottom: 8),
            content: SizedBox(
              width: 460,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    label('聲音'),
                    RadioGroup<String>(
                      groupValue: NovelTts.voice,
                      onChanged: (v) {
                        if (v != null) pick(v);
                      },
                      child: Column(
                        children: [
                          const RadioListTile<String>(
                            value: NovelTts.systemVoice,
                            title: Text('系統語音'),
                            subtitle: Text('用手機裝的文字轉語音引擎'),
                          ),
                          primeTile(NovelTts.primeVoice, '欣然（台灣女聲）', '開源 PrimeTTS，中英文'),
                          primeTile(NovelTts.anchenVoice, '安辰（台灣男聲）', '開源 PrimeTTS，和柏文共用一個檔'),
                          primeTile(NovelTts.bowenVoice, '柏文（台灣男聲）', '開源 PrimeTTS，和安辰共用一個檔'),
                          primeTile(
                            NovelTts.kokoroVoice,
                            '中國口音：${NovelTts.kokoroName(NovelTts.kokoroSid)}',
                            '開源 Kokoro，100 個男女聲可挑',
                            extra: IconButton(
                              tooltip: '挑聲音、試聽',
                              onPressed: () async {
                                await _pickKokoroVoice();
                                await refresh();
                                setDialog(() {});
                              },
                              icon: const Icon(Icons.record_voice_over_outlined),
                            ),
                          ),
                        ],
                      ),
                    ),
                    ListTile(
                      leading: const Icon(Icons.settings_voice_outlined),
                      title: const Text('系統文字轉語音設定'),
                      subtitle: const Text('換引擎、下載語音資料（系統語音用）'),
                      onTap: () async {
                        if (!await NovelTts.openSystemSettings() && mounted) {
                          _showNotice('打不開系統的文字轉語音設定');
                        }
                      },
                    ),
                    label('聲音調整'),
                    slider(
                      '語速',
                      NovelTts.rateLabel(NovelTts.rate),
                      Slider(
                        value: NovelTts.rate.clamp(0.5, 3.0),
                        min: 0.5,
                        max: 3.0,
                        divisions: 10,
                        onChanged: (v) => setDialog(() => NovelTts.rate = v),
                        onChangeEnd: (_) {
                          setState(() {});
                          _respeak();
                        },
                      ),
                    ),
                    slider(
                      '音調',
                      prime ? '—' : NovelTts.pitch.toStringAsFixed(2),
                      Slider(
                        value: NovelTts.pitch.clamp(0.5, 2.0),
                        min: 0.5,
                        max: 2.0,
                        divisions: 6,
                        onChanged: prime ? null : (v) => setDialog(() => NovelTts.pitch = v),
                        onChangeEnd: (_) => _respeak(),
                      ),
                    ),
                    if (prime)
                      Padding(
                        padding: const EdgeInsets.only(left: 104, bottom: 4),
                        child: Text('台灣語音不能調音調',
                            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                      ),
                    slider(
                      '音量',
                      '${(NovelTts.volume * 100).round()}%',
                      Slider(
                        value: NovelTts.volume,
                        onChanged: (v) {
                          setDialog(() => NovelTts.volume = v);
                          setState(() {});
                        },
                      ),
                    ),
                    slider(
                      '句間停頓',
                      NovelTts.gap == 0 ? '無' : '${(NovelTts.gap / 1000).toStringAsFixed(2)} 秒',
                      Slider(
                        value: NovelTts.gap.toDouble().clamp(0, 1500),
                        min: 0,
                        max: 1500,
                        divisions: 6,
                        onChanged: (v) => setDialog(() => NovelTts.gap = v.round()),
                      ),
                    ),
                    label('播放'),
                    SwitchListTile(
                      title: const Text('唸到下一頁自動翻頁'),
                      value: NovelTts.follow,
                      onChanged: (v) => setDialog(() => NovelTts.follow = v),
                    ),
                    SwitchListTile(
                      title: const Text('一章唸完接著唸下一章'),
                      value: NovelTts.continueChapter,
                      onChanged: (v) => setDialog(() => NovelTts.continueChapter = v),
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('完成')),
            ],
          );
        });
      }),
    );
    if (mounted) setState(() {});
  }

  Future<void> _deletePrime(int speaker) async {
    final mb = await NovelTts.primeDeleteMB(speaker);
    if (!mounted) return;
    final pack = NovelTts.packOf(speaker);
    final what = switch (pack) {
      0 => '「欣然」',
      1 => '男聲「安辰」和「柏文」（兩個共用一個檔）',
      _ => '中國口音（Kokoro 的 100 個聲音共用一個檔）',
    };
    final using = NovelTts.speakerOf(NovelTts.voice);
    final switchBack = using != null && NovelTts.packOf(using) == pack;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => _rotated(context, (context) {
        return AlertDialog(
          title: const Text('刪除台灣語音？'),
          content: Text('會刪掉下載的$what語音，可省下約 $mb MB'
              '${switchBack ? '，朗讀改回系統語音' : ''}。之後要用可以再下載。'),
          actions: [
            TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.of(context).pop(true), child: const Text('刪除')),
          ],
        );
      }),
    );
    if (ok != true) return;
    final speaking = _speaking;
    if (speaking) _stopTts();
    await NovelTts.deletePrime(speaker);
    if (!mounted) return;
    setState(() {});
    _showNotice('已刪除下載的語音');
  }

  /// 挑中國口音（Kokoro）的聲音：100 個男女聲，每個都能試聽；點名字就用那個聲音。
  Future<void> _pickKokoroVoice() async {
    if (!await NovelTts.primeReady(1000)) {
      if (!mounted || !await _downloadPrimeDialog(1000)) return;
    }
    if (!mounted) return;
    // 試聽會打斷正在唸的句子：先停下來（停在這句，之後按播放從這句唸）
    if (_speaking) _stopTts();
    const sample = '你好，很高興認識你。今天的天氣真不錯，我們一起去公園散步吧！';
    int? playing;
    NovelTts.onDone = (id) {
      if (id.startsWith('preview')) playing = null;
    };
    await showDialog<void>(
      context: context,
      builder: (context) => _rotated(context, (context) {
        return StatefulBuilder(builder: (context, setPicker) {
          final cs = Theme.of(context).colorScheme;
          final chosen = NovelTts.voice == NovelTts.kokoroVoice ? NovelTts.kokoroSid : null;
          return AlertDialog(
            title: const Text('中國口音：挑一個聲音'),
            contentPadding: const EdgeInsets.only(top: 8, bottom: 8),
            content: SizedBox(
              width: 420,
              height: 420,
              child: ListView(
                children: [
                  for (final (sid, name) in NovelTts.kokoroVoices)
                    ListTile(
                      selected: chosen == sid,
                      leading: Icon(
                        chosen == sid ? Icons.radio_button_checked : Icons.radio_button_off,
                        color: chosen == sid ? cs.primary : null,
                      ),
                      title: Text(name),
                      trailing: IconButton(
                        tooltip: '試聽',
                        onPressed: () {
                          setPicker(() => playing = sid);
                          unawaited(NovelTts.preview(1000 + sid, sample, 'preview$sid'));
                        },
                        icon: Icon(playing == sid ? Icons.graphic_eq : Icons.play_circle_outline),
                      ),
                      onTap: () {
                        NovelTts.kokoroSid = sid;
                        NovelTts.voice = NovelTts.kokoroVoice;
                        setPicker(() {});
                      },
                    ),
                ],
              ),
            ),
            actions: [
              FilledButton(onPressed: () => Navigator.of(context).pop(), child: const Text('完成')),
            ],
          );
        });
      }),
    );
    await NovelTts.stop();
    NovelTts.onDone = _onTtsDone;
    if (mounted) setState(() {});
  }

  /// 下載語音的對話框（問 → 下載進度）；下載好回傳 true。
  /// [speaker] 0 是欣然，1、2 是男聲安辰、柏文（共用一個檔），1000 起是中國口音 Kokoro。
  Future<bool> _downloadPrimeDialog(int speaker) async {
    final mb = await NovelTts.primeDownloadMB(speaker);
    if (!mounted) return false;
    final pack = NovelTts.packOf(speaker);
    final (title, body) = switch (pack) {
      0 => ('下載台灣女聲「欣然」', '開源語音 PrimeTTS，台灣口音，中英文都能唸，不用網路也能朗讀。'),
      1 => (
          '下載台灣男聲「安辰」「柏文」',
          '開源語音 PrimeTTS，台灣口音，中英文都能唸，不用網路也能朗讀。\n'
              '安辰和柏文在同一個檔裡，下載一次兩個男聲都能用。'
        ),
      _ => (
          '下載中國口音語音',
          '開源語音 Kokoro，中國口音，中英文都能唸，不用網路也能朗讀。\n'
              '100 個男女聲在同一個檔裡，下載一次就能全部試聽、挑一個喜歡的。'
        ),
    };
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => _rotated(context, (context) {
        return AlertDialog(
          title: Text(title),
          content: Text(
            '$body\n'
            '要從 Hugging Face 下載約 $mb MB，'
            '建議用 Wi-Fi。不想要了可以在朗讀的聲音旁邊按垃圾桶刪除。',
          ),
          actions: [
            TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.of(context).pop(true), child: const Text('下載')),
          ],
        );
      }),
    );
    if (ok != true || !mounted) return false;
    final progress = ValueNotifier<double>(0);
    final cancel = CancelToken();
    String? error;
    final task = NovelTts.downloadPrime(speaker, (p) => progress.value = p, cancel).then(
      (_) {},
      onError: (Object e) {
        if (e is DioException && CancelToken.isCancel(e)) return;
        error = '$e';
      },
    );
    var closed = false;
    unawaited(task.whenComplete(() {
      if (!closed && mounted) Navigator.of(context, rootNavigator: true).maybePop();
    }));
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => _rotated(context, (context) {
        return AlertDialog(
          title: Text(title),
          content: ValueListenableBuilder<double>(
            valueListenable: progress,
            builder: (context, p, _) => Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                LinearProgressIndicator(value: p),
                const SizedBox(height: 8),
                Text('${(p * 100).toStringAsFixed(0)}%　'
                    '${(p * mb).round()} / $mb MB'),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () {
                cancel.cancel();
              },
              child: const Text('取消'),
            ),
          ],
        );
      }),
    );
    closed = true;
    await task;
    progress.dispose();
    if (!mounted) return false;
    if (cancel.isCancelled) return false;
    if (error != null) {
      _showNotice('下載失敗：$error');
      return false;
    }
    final ready = await NovelTts.primeReady(speaker);
    if (!ready && mounted) _showNotice('下載不完整，請再試一次');
    return ready;
  }

  static Duration get _flipDuration => pageTurnDuration(440);

  /// 雙屏翻頁模式：紙從一個螢幕翻到另一個螢幕。
  bool get _crossFlip =>
      perSpread == 2 &&
      settings.turnStyle == 'book' &&
      DualScreen.canHingeFlip &&
      !WidgetsBinding
          .instance.platformDispatcher.accessibilityFeatures.disableAnimations;

  /// 下一次送到另一個螢幕的頁要帶的翻頁指令。
  Map<String, Object?>? _pendingFlip;
  Future<void>? _otherPush;

  /// 動畫值：書本往前一頁翻時是那頁從 1 翻回 0；其他都是 0 到 1。
  bool _reversed(_Turn t) =>
      settings.turnStyle == 'book' && !t.forward && !t.cross;

  Future<void> _animateTurn(_Turn turn, {required bool complete}) async {
    final end = complete != _reversed(turn) ? 1.0 : 0.0;
    // 系統開了「移除動畫」：直接翻到結果
    if (WidgetsBinding
        .instance.platformDispatcher.accessibilityFeatures.disableAnimations) {
      _anim.value = end;
      if (!mounted || !identical(_turn, turn)) return;
      if (complete) turn.commit?.call();
      setState(() => _turn = null);
      return;
    }
    try {
      await _anim
          .animateTo(
            end,
            curve: turn.cross ? Curves.easeInOut : Curves.easeInOutCubic,
            duration: turn.cross ? _flipDuration : pageTurnDuration(360),
          )
          .orCancel;
    } on TickerCanceled {
      return;
    }
    if (!mounted || !identical(_turn, turn)) return;
    if (complete) turn.commit?.call();
    setState(() => _turn = null);
  }

  /// 動畫還沒跑完又翻頁：直接跳到結果。
  void _finishTurnNow() {
    final t = _turn;
    if (t == null) return;
    _anim.stop();
    _turn = null;
    t.commit?.call();
    if (mounted) setState(() {});
  }

  // 拖曳翻頁（翻頁模式、同一章裡）：紙跟著手指翻
  void _dragStart(DragStartDetails d) {
    _dragDist = 0;
    _dragCross = 0;
    _dragTried = false;
  }

  /// 橫排時上下滑（上下移動比左右多）：放手時照上下方向翻頁，跟另一個螢幕一樣。
  bool get _verticalSwipe => !_ttb && _dragCross.abs() > _dragDist.abs();

  void _dragUpdate(DragUpdateDetails d, Size size) {
    if (_menu || _panel) return;
    _dragDist += _ttb ? d.delta.dy : d.delta.dx;
    _dragCross += _ttb ? d.delta.dx : d.delta.dy;
    if (_turn == null) {
      if (_dragTried || _dragDist.abs() < 10 || _verticalSwipe) return;
      _dragTried = true;
      final forward = _ttb || !_rtl ? _dragDist < 0 : _dragDist > 0;
      final target = spread + (forward ? 1 : -1);
      if (settings.turnStyle == 'none' ||
          _crossFlip ||
          target < 0 ||
          target >= _spreadCount) {
        return; // 放手時再照一般方式翻（跨兩屏翻頁不跟著手指）
      }
      final turn = _Turn(_snap(), forward)
        ..to = (_pageAt(target, _mainSlot), _footerAt(target, _mainSlot));
      turn.commit = () {
        spread = target;
        _afterChange();
      };
      _anim.stop();
      setState(() => _turn = turn);
    }
    final turn = _turn;
    if (turn == null || turn.commit == null) return;
    final sign = (_ttb || !_rtl) == turn.forward ? -1 : 1;
    final extent = _ttb ? size.height : size.width;
    final p = (_dragDist * sign / extent).clamp(0.0, 1.0);
    _anim.value = _reversed(turn) ? 1 - p : p;
  }

  void _dragEnd(DragEndDetails d) {
    final v = _ttb ? d.velocity.pixelsPerSecond.dy : d.velocity.pixelsPerSecond.dx;
    final turn = _turn;
    if (turn != null && turn.commit != null) {
      final sign = (_ttb || !_rtl) == turn.forward ? -1 : 1;
      final p = _reversed(turn) ? 1 - _anim.value : _anim.value;
      final go = p > 0.3 || v * sign > 600;
      _dragDist = 0;
      unawaited(_animateTurn(turn, complete: go));
      return;
    }
    // 橫排上下滑：往上滑下一頁、往下滑上一頁（和另一個螢幕的手勢一樣）
    if (_verticalSwipe) {
      final vy = d.velocity.pixelsPerSecond.dy;
      if (_dragCross.abs() > 40 || vy.abs() > 300) {
        _turnPage((_dragCross != 0 ? _dragCross : vy) < 0);
      }
      _dragDist = 0;
      _dragCross = 0;
      return;
    }
    // 沒有跟著手指翻（例如要換章）：照滑動方向翻一頁
    if (_dragDist.abs() > 40 || v.abs() > 300) {
      final dist = _dragDist != 0 ? _dragDist : v;
      final forward = _ttb || !_rtl ? dist < 0 : dist > 0;
      _turnPage(forward);
    }
    _dragDist = 0;
  }

  // ---------- 連續捲動 ----------

  Future<void> _scrollTurn(bool forward) async {
    if (!_scroll.hasClients || style == null) return;
    final pos = _scroll.position;
    // 一次捲半個主畫面，前後內容接得上、不會跳太遠
    final step = math.max(100.0, pos.viewportDimension * 0.5);
    if (forward) {
      if (pos.pixels >= pos.maxScrollExtent - 1) {
        if (section + 1 >= book.sections.length) {
          context.showMessage(message: '已經是最後一頁');
        } else {
          await _jumpSection(section + 1);
        }
        return;
      }
      await _scroll.animateTo(
        math.min(pos.maxScrollExtent, pos.pixels + step),
        duration: const Duration(milliseconds: 360),
        curve: Curves.easeOutCubic,
      );
    } else {
      if (pos.pixels <= pos.minScrollExtent + 1) {
        if (section == 0) {
          context.showMessage(message: '已經是第一頁');
          return;
        }
        if (_navigating) return;
        _navigating = true;
        try {
          await _show(section - 1, last: true);
        } finally {
          _navigating = false;
        }
        return;
      }
      await _scroll.animateTo(
        math.max(pos.minScrollExtent, pos.pixels - step),
        duration: const Duration(milliseconds: 360),
        curve: Curves.easeOutCubic,
      );
    }
  }

  void _onScroll() {
    if (!_continuous) return;
    _scheduleStrip();
    _scrollIdle?.cancel();
    _scrollIdle = Timer(const Duration(milliseconds: 250), () {
      if (mounted) _afterChange();
    });
  }

  void _scheduleStrip() {
    if (!dual || !_continuous || _stripScheduled) return;
    _stripScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _stripScheduled = false;
      _syncStrip();
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  /// 連續模式：另一個螢幕接著主畫面往下（主畫面在下屏時是往上）顯示，
  /// 每一塊只送一次，之後捲動只送位置。
  void _syncStrip() {
    final l = layout;
    if (!mounted || l == null || painter == null || !_scroll.hasClients) return;
    if (_stripEpoch != DualScreen.epoch) {
      _stripEpoch = DualScreen.epoch;
      _sent.clear();
      _lastStrip = null;
    }
    final f = _dpr * _ppiScale; // 主畫面邏輯像素 → 另一個螢幕實際像素
    final other = _otherLogical;
    final tile = _tileSize;
    final t = _tileExtent;
    final c = _ttb ? tile.width : tile.height;
    final pos = _scroll.position;
    final o = pos.pixels, lm = pos.viewportDimension;
    final lo = _ttb ? other.height : other.width;
    // 另一個螢幕接在主畫面後面（主畫面放前段時）或前面
    final b = _mainFirst ? o + lm : o - lo;
    final crossOther = _ttb ? other.width : other.height;
    final crossPos = (crossOther - c) / 2;
    final sig = _layoutKey().hashCode;
    final items = <List<Object>>[];
    final visible = <String>{};
    for (var i = 0; i < l.pages.length; i++) {
      final a0 = _pad + i * t, a1 = a0 + t;
      if (a1 <= b || a0 >= b + lo) continue;
      final key = 'n$section:$i:$sig';
      visible.add(key);
      final along = _rtl ? lo - (a1 - b) : a0 - b;
      final r = _ttb
          ? Rect.fromLTWH(crossPos, along, c, t)
          : Rect.fromLTWH(along, crossPos, t, c);
      items.add([key, r.left * f, r.top * f, r.width * f, r.height * f]);
      if (!_sent.contains(key) && !_stripLoading.contains(key)) {
        unawaited(_loadStripTile(l, i, key, tile, f));
      } else if (_sent.remove(key)) {
        _sent.add(key); // 最近用過的移到最後
      }
    }
    while (_sent.length > 12) {
      final old = _sent.firstWhere((k) => !visible.contains(k), orElse: () => '');
      if (old.isEmpty) break;
      _sent.remove(old);
    }
    final background = settings.background.toARGB32();
    final signature = [
      for (final it in items)
        '${it[0]}:${(it[1] as double).round()}:${(it[2] as double).round()}',
      ..._sent,
      '$background',
    ].join(',');
    if (signature == _lastStrip) return;
    _lastStrip = signature;
    unawaited(DualScreen.showScroll(
      {'items': items, 'keep': [..._sent], 'scale': f},
      background: background,
    ));
  }

  Future<void> _loadStripTile(
    SectionLayout l,
    int i,
    String key,
    Size tile,
    double f,
  ) async {
    _stripLoading.add(key);
    final epoch = DualScreen.epoch;
    try {
      final image = await painter!.render(tile, f, l.pages[i], images: _images);
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      final w = image.width, h = image.height;
      image.dispose();
      if (!mounted || data == null || epoch != DualScreen.epoch || !identical(l, layout)) {
        return;
      }
      await DualScreen.showScrollImage(key, data.buffer.asUint8List(), w, h);
      if (!mounted || epoch != DualScreen.epoch) return;
      _sent.add(key);
      _lastStrip = null;
      _scheduleStrip();
    } catch (e) {
      Log.error('Novel', 'Failed to render strip tile: $e');
    } finally {
      _stripLoading.remove(key);
    }
  }

  // ---------- 進度、圖片、另一個螢幕 ----------

  /// 每一段的字數（算整本書的進度）；還沒算好或網路書是 null。
  List<int>? _weights;

  void _saveProgress() {
    final l = layout;
    if (l == null || l.pages.isEmpty) return;
    final int index;
    if (_continuous) {
      index = _contIndex;
    } else {
      index = math.min(spread * perSpread, l.pages.length - 1);
    }
    final page = l.pages[index];
    // 畫面上的頁算讀過：讀到最後一頁就是 100%
    final shown = _continuous ? 1 : perSpread;
    final within = ((index + shown) / l.pages.length).clamp(0.0, 1.0);
    final percent = NovelManager.bookPercent(book, section, within, _weights);
    NovelManager().saveProgress(book, section, page.start, percent);
  }

  void _afterChange() {
    _saveProgress();
    final images = _loadImages();
    _imagesLoading = images;
    unawaited(images);
    if (_continuous) {
      _scheduleStrip();
    } else {
      unawaited(_pushOther());
    }
    if (mounted) setState(() {});
    // 快到這段的結尾：先把下一段排好
    final nearEnd = _continuous
        ? _contIndex >= (layout?.pages.length ?? 0) - 3
        : spread >= _spreadCount - 2;
    if (nearEnd && section + 1 < book.sections.length) {
      final next = section + 1;
      Future.delayed(const Duration(milliseconds: 300), () {
        if (!mounted) return;
        if (!settings.translate ||
            NovelTranslator.isCached(book, settings.target, next)) {
          unawaited(_loadLayout(next).then((_) {}, onError: (_) {}));
        }
      });
    }
  }

  /// 載入目前附近要用的插圖；有新載入的回傳 true。
  Future<bool> _loadImages() async {
    final l = layout;
    if (l == null) return false;
    final wanted = <String>{};
    // 前後各多留一組，翻回去、翻過去都不用重新讀
    final from = _continuous ? _contIndex - 1 : (spread - 1) * perSpread;
    final to = _continuous ? _contIndex + 4 : (spread + 2) * perSpread;
    for (var i = math.max(0, from); i < math.min(to, l.pages.length); i++) {
      final img = l.pages[i].image;
      if (img != null) wanted.add(img);
    }
    // 翻頁動畫還在畫舊的那頁（可能是上一章的插圖）：翻完之前不能釋放
    final turning = _turn?.from.$1?.image;
    if (turning != null) wanted.add(turning);
    // 用不到的圖釋放掉
    for (final k in _images.keys.where((k) => !wanted.contains(k)).toList()) {
      final img = _images.remove(k)!;
      WidgetsBinding.instance.addPostFrameCallback((_) => img.dispose());
    }
    var changed = false;
    for (final path in wanted) {
      if (_images.containsKey(path)) continue;
      try {
        final bytes = await NovelManager().loadImage(book, path);
        if (bytes == null) continue;
        final codec = await ui.instantiateImageCodec(bytes);
        final frame = await codec.getNextFrame();
        codec.dispose();
        if (!mounted) {
          frame.image.dispose();
          return false;
        }
        if (_images.containsKey(path)) {
          frame.image.dispose(); // 同時有另一次載入先讀好了
          continue;
        }
        _images[path] = frame.image;
        changed = true;
      } catch (e) {
        Log.warning('Novel', 'Failed to load image $path: $e');
      }
    }
    if (changed && mounted) {
      setState(() {});
      _lastStrip = null;
      _sent.clear();
      // 翻頁模式另一個螢幕由 _pushOther 等插圖讀好再送
      if (_continuous) _scheduleStrip();
    }
    return changed;
  }

  /// 正在載入的插圖（翻頁要等它好了再開始翻，翻頁動畫才看得到插圖）。
  Future<bool>? _imagesLoading;

  static const _imageWait = Duration(milliseconds: 800);

  /// 送另一個螢幕的頁：先等這組頁的插圖讀好，不然另一個螢幕會先拿到「插圖
  /// 載入中」，讀好之後重送一次又會打斷翻頁動畫。
  Future<void> _pushOther() {
    final flip = _pendingFlip;
    _pendingFlip = null;
    final images = _imagesLoading;
    Future<void> run() async {
      var late = false;
      if (images != null) {
        await images.timeout(_imageWait, onTimeout: () {
          late = true;
          return false;
        });
      }
      await _pushOtherWith(flip);
      // 插圖太久才讀好：讀好後再送一次（這時候翻頁也翻完了）
      if (late && images != null && await images && mounted) {
        await _pushOtherWith(null);
      }
    }

    final push = run();
    _otherPush = push;
    return push;
  }

  Future<void> _pushOtherWith(Map<String, Object?>? flip) async {
    if (!dual || _continuous || painter == null || layout == null) return;
    final request = ++_otherRequest;
    final slot = 1 - _mainSlot;
    final page = _currentPage(slot);
    final size = _otherLogical;
    final scale = _dpr * _ppiScale;
    final (fl, fr) = page == null ? ('', '') : _footer(slot);
    final hl = _onPage(slot) ? _ttsRange : null;
    _otherHighlighted = hl != null;
    final key = '${book.id}|$section|$spread|$slot|${_layoutKey()}|'
        '${settings.theme}|${page?.image != null && _images.containsKey(page!.image)}|$hl';
    try {
      final image = await painter!.render(size, scale, page,
          images: _images, footerLeft: fl, footerRight: fr, highlight: hl);
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      final w = image.width, h = image.height;
      image.dispose();
      if (data == null || request != _otherRequest || !mounted) return;
      await DualScreen.showPixels(key, data.buffer.asUint8List(), w, h,
          background: settings.background.toARGB32(), flip: flip);
    } catch (e) {
      Log.error('Novel', 'Failed to render other page: $e');
    }
  }

  // ---------- 操作 ----------

  bool _onKey(KeyEvent event) {
    if (!mounted || ModalRoute.of(context)?.isCurrent == false) return false;
    final key = event.logicalKey;
    final down = event is! KeyUpEvent;
    final back = key == LogicalKeyboardKey.gameButtonB ||
        key == LogicalKeyboardKey.escape ||
        DualScreenKeys.match(key) == DualScreenKeyAction.menu;
    if (_panel || _menu) {
      // 選單開著：B／選單鍵一層一層關，其他鍵照常移動焦點
      if (back) {
        if (event is KeyDownEvent) {
          setState(() => _panel ? _panel = false : _menu = false);
        }
        return true;
      }
      return false;
    }
    final action = DualScreenKeys.match(key);
    if (action != null) {
      if (down) {
        switch (action) {
          case DualScreenKeyAction.nextPage:
            _turnPage(true);
          case DualScreenKeyAction.prevPage:
            _turnPage(false);
          case DualScreenKeyAction.menu:
            setState(() => _menu = true);
        }
      }
      return true;
    }
    void run(VoidCallback f) {
      if (down) f();
    }

    if (key == LogicalKeyboardKey.arrowDown || key == LogicalKeyboardKey.pageDown) {
      run(() => _turnPage(true));
      return true;
    }
    if (key == LogicalKeyboardKey.arrowUp || key == LogicalKeyboardKey.pageUp) {
      run(() => _turnPage(false));
      return true;
    }
    if (key == LogicalKeyboardKey.arrowRight) {
      run(() => _turnPage(!_rtl));
      return true;
    }
    if (key == LogicalKeyboardKey.arrowLeft) {
      run(() => _turnPage(_rtl));
      return true;
    }
    if (key == LogicalKeyboardKey.gameButtonLeft1) {
      if (event is KeyDownEvent && section > 0) _jumpSection(section - 1);
      return true;
    }
    if (key == LogicalKeyboardKey.gameButtonRight1) {
      if (event is KeyDownEvent && section + 1 < book.sections.length) {
        _jumpSection(section + 1);
      }
      return true;
    }
    if (key == LogicalKeyboardKey.gameButtonStart ||
        key == LogicalKeyboardKey.gameButtonSelect ||
        key == LogicalKeyboardKey.enter) {
      if (event is KeyDownEvent) setState(() => _menu = true);
      return true;
    }
    if (back) {
      if (event is KeyDownEvent) {
        // 朗讀工具列開著：先關工具列
        _player ? _closePlayer() : Navigator.of(context).maybePop();
      }
      return true;
    }
    return false;
  }

  void _onOtherGesture(String kind, double dx, double dy) {
    if (!mounted) return;
    if (kind == 'tap') {
      // 和主畫面同一套：兩邊翻頁、中間開關選單
      _tapAt(dx, dy, other: true);
      return;
    }
    if (_menu || _panel) return;
    if (_continuous) {
      if (!_scroll.hasClients) return;
      final pos = _scroll.position;
      final d = _ttb ? dy : (_rtl ? -dx : dx);
      if (kind == 'scrollBy') {
        _scroll.jumpTo((pos.pixels + d).clamp(pos.minScrollExtent, pos.maxScrollExtent));
      } else if (kind == 'fling' && pos is ScrollPositionWithSingleContext) {
        pos.goBallistic(d);
      }
      return;
    }
    if (kind == 'swipe') {
      final bool forward;
      if (_ttb || dy.abs() > dx.abs()) {
        forward = dy < 0;
      } else {
        forward = _rtl ? dx > 0 : dx < 0;
      }
      _turnPage(forward);
    }
  }

  /// 點了畫面上 [fx]（0..1）的位置；[other] 是另一個螢幕。
  void _tapAt(double fx, double fy, {bool other = false}) {
    if (_panel) {
      setState(() => _panel = false);
      return;
    }
    if (_menu) {
      setState(() => _menu = false);
      return;
    }
    if (_player) {
      // 朗讀工具列開著：點到字就選那一句
      if (_playerExtra != null) {
        setState(() => _playerExtra = null);
        return;
      }
      final offset = _hitText(fx, fy, other);
      if (offset != null) {
        unawaited(_selectOffset(offset));
        // 選了句子，工具列展開好讓人按播放
        _touchPlayer();
        return;
      }
    }
    if (fx < 0.3) {
      _turnPage(_rtl);
    } else if (fx > 0.7) {
      _turnPage(!_rtl);
    } else {
      setState(() => _menu = true);
    }
  }

  void _changeSettings(VoidCallback f) {
    // 先記下現在讀到哪（換閱讀模式後就算不出來了）
    final start = _currentStart();
    if (start != null) _anchor = start;
    _skipAnchor = true;
    setState(f);
    settings.save();
    _relayout();
  }

  void _rotate() {
    setState(() {
      turns = switch (turns) { 0 => 3, 3 => 1, _ => 0 };
    });
    NovelReaderSettings.setTurns(book.id, turns);
    DualScreen.setUserTurns(turns);
    // 大小變了，LayoutBuilder 會觸發重新排版
  }

  /// 對話框跟著閱讀畫面一起轉向（目錄、跳頁）。
  Widget _rotated(BuildContext context, WidgetBuilder builder) {
    final t = turns % 4;
    if (t == 0) return builder(context);
    EdgeInsets rotate(EdgeInsets e) => switch (t) {
          1 => EdgeInsets.fromLTRB(e.top, e.right, e.bottom, e.left),
          2 => EdgeInsets.fromLTRB(e.right, e.bottom, e.left, e.top),
          _ => EdgeInsets.fromLTRB(e.bottom, e.left, e.top, e.right),
        };
    final mq = MediaQuery.of(context);
    return MediaQuery(
      data: mq.copyWith(
        size: t.isOdd ? mq.size.flipped : mq.size,
        padding: rotate(mq.padding),
        viewPadding: rotate(mq.viewPadding),
        viewInsets: rotate(mq.viewInsets),
      ),
      child: RotatedBox(quarterTurns: t, child: Builder(builder: builder)),
    );
  }

  Future<void> _showToc() async {
    final current = section;
    final index = await showDialog<int>(
      context: context,
      builder: (context) => _rotated(context, (context) {
        var initial = 0;
        for (var i = 0; i < book.toc.length; i++) {
          if (book.toc[i].section <= current) initial = i;
        }
        return Dialog(
          child: SizedBox(
            width: 420,
            height: math.min(560, MediaQuery.sizeOf(context).height * 0.85),
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text('目錄', style: Theme.of(context).textTheme.titleMedium),
                ),
                const Divider(height: 1),
                Expanded(
                  child: ListView.builder(
                    controller: ScrollController(
                      initialScrollOffset: math.max(0, initial - 3) * 48.0,
                    ),
                    itemCount: book.toc.length,
                    itemExtent: 48,
                    itemBuilder: (context, i) {
                      final t = book.toc[i];
                      return ListTile(
                        autofocus: i == initial,
                        selected: i == initial,
                        contentPadding: EdgeInsets.only(left: 16.0 + t.depth * 16, right: 16),
                        title: Text(
                          settings.script.apply(t.title),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        onTap: () => Navigator.of(context).pop(t.section),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        );
      }),
    );
    if (index != null && mounted) {
      setState(() => _menu = false);
      await _jumpSection(index);
    }
  }

  // ---------- 畫面 ----------

  void _paintSnap(Canvas canvas, Size size, _Snap? s) {
    final p = painter;
    if (p == null || s == null) return;
    p.paint(canvas, size, s.$1,
        images: _images, footerLeft: s.$2.$1, footerRight: s.$2.$2);
  }

  @override
  Widget build(BuildContext context) {
    final t = turns % 4;
    return PopScope(
      onPopInvokedWithResult: (_, __) => _saveProgress(),
      child: Scaffold(
        backgroundColor: settings.background,
        body: RotatedBox(
          quarterTurns: t,
          child: LayoutBuilder(builder: (context, c) {
            final size = c.biggest;
            _mainSize = size;
            if (_laidOutFor != size) {
              _laidOutFor = size;
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted) _relayout();
              });
            }
            // 每一層都有固定的 key：中間插入翻頁動畫那一層時，後面的工具列不會
            // 被錯配成別的元件（上方工具列會從畫面中間滑過去，看起來像閃一下選單）
            return Stack(
              fit: StackFit.expand,
              children: [
                if (_continuous)
                  GestureDetector(
                    key: const ValueKey('continuous'),
                    behavior: HitTestBehavior.opaque,
                    onTapUp: (d) => _tapAt(
                      d.localPosition.dx / size.width,
                      d.localPosition.dy / size.height,
                    ),
                    child: _buildContinuous(),
                  )
                else
                  GestureDetector(
                    key: const ValueKey('paged'),
                    behavior: HitTestBehavior.opaque,
                    onTapUp: (d) => _tapAt(
                      d.localPosition.dx / size.width,
                      d.localPosition.dy / size.height,
                    ),
                    onPanStart: _dragStart,
                    onPanUpdate: (d) => _dragUpdate(d, size),
                    onPanEnd: _dragEnd,
                    child: painter == null
                        ? const SizedBox.expand()
                        : CustomPaint(
                            size: size,
                            painter: _PagePainter(
                              painter!,
                              _currentPage(_mainSlot),
                              _images,
                              _footer(_mainSlot),
                              '$section|$spread|${_images.length}|${style.hashCode}',
                              highlight: _ttsRange,
                            ),
                          ),
                  ),
                if (_turn != null && painter != null && _turn!.cross)
                  Positioned.fill(
                    key: const ValueKey('flip'),
                    child: IgnorePointer(
                      child: HingeFlip(
                        progress: _anim,
                        // 轉軸在朝向另一個螢幕的那一邊
                        hinge: DualScreen.otherEdge(t),
                        // 主畫面放後一頁時，往後翻是紙從這裡翻走；放前一頁時相反
                        source: _turn!.forward != _mainFirst,
                        oldChild: CustomPaint(
                          painter: _PagePainter(painter!, _turn!.from.$1, _images,
                              _turn!.from.$2, 'from'),
                        ),
                        newChild: _turn!.to == null
                            ? null
                            : CustomPaint(
                                painter: _PagePainter(painter!, _turn!.to!.$1,
                                    _images, _turn!.to!.$2, 'to'),
                              ),
                      ),
                    ),
                  )
                else if (_turn != null && painter != null)
                  Positioned.fill(
                    key: const ValueKey('turn'),
                    child: IgnorePointer(
                      child: CustomPaint(
                        painter: _TurnPainter(
                          turn: _turn!,
                          anim: _anim,
                          style: settings.turnStyle,
                          direction: _curlDir,
                          paper: Color.lerp(
                            settings.background,
                            Colors.white,
                            settings.background.computeLuminance() < 0.2 ? 0.1 : 0.45,
                          )!,
                          paintSnap: _paintSnap,
                        ),
                      ),
                    ),
                  ),
                if (_busy != null || _error != null)
                  KeyedSubtree(
                    key: const ValueKey('toast'),
                    child: _buildToast(context),
                  ),
                if (_notice != null)
                  Positioned(
                    key: const ValueKey('notice'),
                    left: 0,
                    right: 0,
                    // 朗讀工具列開著時往上移，不要被擋住
                    bottom: _player && !_menu && !_panel ? 120 : 48,
                    child: IgnorePointer(
                      child: Center(
                        child: Container(
                          margin: const EdgeInsets.symmetric(horizontal: 32),
                          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                          decoration: BoxDecoration(
                            color: Theme.of(context)
                                .colorScheme
                                .inverseSurface
                                .withValues(alpha: 0.92),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Text(
                            _notice!,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              color: Theme.of(context).colorScheme.onInverseSurface,
                              fontSize: 15,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                if (_player && !_menu && !_panel)
                  Positioned(
                    key: const ValueKey('player'),
                    left: 0,
                    right: 0,
                    bottom: 16,
                    child: SafeArea(
                      top: false,
                      child: Center(child: _buildPlayer(context)),
                    ),
                  ),
                ..._buildMenu(context),
              ],
            );
          }),
        ),
      ),
    );
  }

  Widget _buildContinuous() {
    final l = layout;
    final p = painter;
    if (l == null || p == null || _mainSize == null) return const SizedBox.expand();
    final tile = _tileSize;
    return ListView.builder(
      controller: _scroll,
      scrollDirection: _axis,
      reverse: _rtl,
      padding: _ttb
          ? const EdgeInsets.symmetric(vertical: _pad)
          : const EdgeInsets.symmetric(horizontal: _pad),
      itemExtent: _tileExtent,
      itemCount: l.pages.length,
      itemBuilder: (context, i) => Center(
        child: CustomPaint(
          size: tile,
          painter: _PagePainter(
            p,
            l.pages[i],
            _images,
            ('', ''),
            '$section|$i|${_images.length}|${style.hashCode}',
            highlight: _ttsRange,
          ),
        ),
      ),
    );
  }

  Widget _buildToast(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Center(
      child: Container(
        margin: const EdgeInsets.all(32),
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
        decoration: BoxDecoration(
          color: cs.inverseSurface.withValues(alpha: 0.92),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_error == null) ...[
              SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: cs.onInverseSurface,
                ),
              ),
              const SizedBox(width: 12),
            ],
            Flexible(
              child: Text(
                _error ?? _busy!,
                textAlign: TextAlign.center,
                style: TextStyle(color: cs.onInverseSurface, fontSize: 15),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ---------- 選單（和漫畫閱讀器一樣的上下工具列） ----------

  static const _menuDuration = Duration(milliseconds: 180);

  List<Widget> _buildMenu(BuildContext context) {
    final open = _menu || _panel;
    return [
      Positioned(
        key: const ValueKey('menuTop'),
        top: 0,
        left: 0,
        right: 0,
        child: IgnorePointer(
          ignoring: !open,
          child: AnimatedSlide(
            duration: _menuDuration,
            curve: Curves.easeOutCubic,
            offset: open ? Offset.zero : const Offset(0, -1),
            child: _buildTop(context),
          ),
        ),
      ),
      Positioned(
        key: const ValueKey('menuBottom'),
        bottom: 0,
        left: 0,
        right: 0,
        child: IgnorePointer(
          ignoring: !open,
          child: AnimatedSlide(
            duration: _menuDuration,
            curve: Curves.easeOutCubic,
            offset: open ? Offset.zero : const Offset(0, 1),
            child: open ? _buildBottom(context) : const SizedBox(height: 120),
          ),
        ),
      ),
    ];
  }

  BoxDecoration _barDecoration(BuildContext context, {required bool top}) {
    final side = BorderSide(color: Colors.grey.withValues(alpha: 0.5), width: 0.5);
    return BoxDecoration(
      color: Theme.of(context).colorScheme.surface.withValues(alpha: 0.92),
      border: top ? Border(bottom: side) : Border(top: side),
    );
  }

  Widget _buildTop(BuildContext context) {
    final percent = (book.percent * 100).toStringAsFixed(1);
    return BlurEffect(
      child: Container(
        decoration: _barDecoration(context, top: true),
        child: SafeArea(
          bottom: false,
          child: SizedBox(
            height: 56,
            child: Row(
              children: [
                const SizedBox(width: 8),
                BackButton(onPressed: () => Navigator.of(context).maybePop()),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Text(
                        settings.script.apply(book.title),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 16),
                      ),
                      Text(
                        '${settings.script.apply(_chapterTitle)}　$percent%',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 16),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBottom(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final l = layout;
    final count = l == null
        ? 1
        : _continuous
            ? l.pages.length
            : _spreadCount;
    final current = (_continuous ? _contIndex : spread).clamp(0, math.max(0, count - 1));

    void jumpTo(int i) {
      if (_continuous) {
        if (!_scroll.hasClients) return;
        final p = _scroll.position;
        _scroll.jumpTo((i == 0 ? 0.0 : _pad + i * _tileExtent)
            .clamp(p.minScrollExtent, p.maxScrollExtent));
      } else {
        _finishTurnNow();
        setState(() => spread = i);
        _afterChange();
      }
    }

    final bar = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const SizedBox(height: 8),
        Row(
          children: [
            const SizedBox(width: 8),
            IconButton.filledTonal(
              tooltip: '上一章',
              autofocus: !_panel,
              onPressed: section > 0 ? () => _jumpSection(section - 1) : null,
              icon: const Icon(Icons.first_page),
            ),
            Expanded(
              child: count > 1
                  ? Directionality(
                      textDirection: _rtl ? TextDirection.rtl : TextDirection.ltr,
                      child: Slider(
                        value: current.toDouble(),
                        min: 0,
                        max: (count - 1).toDouble(),
                        divisions: count - 1,
                        onChanged: (v) => jumpTo(v.round()),
                      ),
                    )
                  : const SizedBox(),
            ),
            Material(
              color: cs.tertiaryContainer,
              borderRadius: BorderRadius.circular(8),
              child: InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: () => _showJumpDialog(count, current.toInt(), jumpTo),
                child: Container(
                  height: 32,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  alignment: Alignment.center,
                  child: Text('${current + 1} / $count', style: const TextStyle(fontSize: 13)),
                ),
              ),
            ),
            const SizedBox(width: 4),
            IconButton.filledTonal(
              tooltip: '下一章',
              onPressed: section + 1 < book.sections.length
                  ? () => _jumpSection(section + 1)
                  : null,
              icon: const Icon(Icons.last_page),
            ),
            const SizedBox(width: 8),
          ],
        ),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            _barButton(
              _player ? Icons.voice_over_off_outlined : Icons.record_voice_over_outlined,
              _player ? '關閉朗讀' : '朗讀',
              _player ? _closePlayer : _openPlayer,
              selected: _player,
            ),
            _barButton(Icons.toc, '目錄', _showToc),
            _barButton(Icons.text_fields, '字體排版',
                () => setState(() => _panel = !_panel), selected: _panel),
            _barButton(
              settings.theme == 3 ? Icons.light_mode_outlined : Icons.dark_mode_outlined,
              settings.theme == 3 ? '淺色' : '深色',
              () => _changeSettings(() => settings.theme = settings.theme == 3 ? 1 : 3),
            ),
            _barButton(Icons.screen_rotation_outlined, '轉向', _rotate),
            const SizedBox(width: 8),
          ],
        ),
        const SizedBox(height: 4),
      ],
    );

    return BlurEffect(
      child: Container(
        decoration: _barDecoration(context, top: false),
        child: SafeArea(
          top: false,
          // 手把移動焦點時看得出停在哪
          child: Theme(
            data: Theme.of(context).copyWith(
              focusColor: cs.primary.withValues(alpha: 0.35),
            ),
            child: FocusTraversalGroup(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  AnimatedSize(
                    duration: _menuDuration,
                    curve: Curves.easeOutCubic,
                    alignment: Alignment.bottomCenter,
                    child: _panel
                        ? Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              _buildPanel(context),
                              const Divider(height: 1, thickness: 0.5),
                            ],
                          )
                        : const SizedBox(width: double.infinity),
                  ),
                  bar,
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _barButton(IconData icon, String label, VoidCallback onPressed,
      {bool selected = false}) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: IconButton(
        tooltip: label,
        isSelected: selected,
        icon: Icon(icon),
        onPressed: onPressed,
      ),
    );
  }

  Future<void> _showJumpDialog(int count, int current, void Function(int) jumpTo) async {
    final controller = TextEditingController(text: '${current + 1}');
    final page = await showDialog<int>(
      context: context,
      builder: (context) => _rotated(context, (context) {
        void submit() => Navigator.of(context).pop(int.tryParse(controller.text.trim()));
        return AlertDialog(
          title: const Text('跳到頁'),
          content: TextField(
            controller: controller,
            autofocus: true,
            keyboardType: TextInputType.number,
            decoration: InputDecoration(suffixText: '/ $count'),
            onSubmitted: (_) => submit(),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('取消')),
            FilledButton(onPressed: submit, child: const Text('確定')),
          ],
        );
      }),
    );
    controller.dispose();
    if (page != null && mounted) jumpTo((page - 1).clamp(0, count - 1));
  }

  /// 字體、排版、閱讀模式的設定，開在工具列上面。
  Widget _buildPanel(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final size = _mainSize ?? const Size(400, 600);
    final wide = size.width >= 720;
    final rowWidth = wide ? (size.width - 32 - 24) / 2 : size.width - 32;

    Widget row(String title, Widget child) => SizedBox(
          width: rowWidth,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              children: [
                SizedBox(
                  width: 64,
                  child: Text(title,
                      style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
                ),
                Expanded(
                  child: Align(alignment: Alignment.centerLeft, child: child),
                ),
              ],
            ),
          ),
        );

    Widget segments<T>(List<(T, String)> options, T selected, ValueChanged<T> onChanged) {
      return SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: SegmentedButton<T>(
          showSelectedIcon: false,
          style: ButtonStyle(
            visualDensity: VisualDensity.compact,
            // 選中的那格要一眼看得出來
            backgroundColor: WidgetStateProperty.resolveWith(
              (s) => s.contains(WidgetState.selected) ? cs.primaryContainer : null,
            ),
            foregroundColor: WidgetStateProperty.resolveWith(
              (s) => s.contains(WidgetState.selected) ? cs.onPrimaryContainer : null,
            ),
            side: WidgetStateProperty.resolveWith(
              (s) => s.contains(WidgetState.focused)
                  ? BorderSide(color: cs.primary, width: 2)
                  : BorderSide(color: cs.outline),
            ),
          ),
          segments: [
            for (final (v, label) in options) ButtonSegment(value: v, label: Text(label)),
          ],
          selected: {selected},
          emptySelectionAllowed: true,
          onSelectionChanged: (s) {
            if (s.isNotEmpty) onChanged(s.first);
          },
        ),
      );
    }

    // 方向的選項跟著模式走：連續捲動時橫排只能上下、直排只能左右
    final directions = _continuous
        ? [
            for (final k in style?.vertical == true
                ? const ['continuousRightToLeft', 'continuousLeftToRight']
                : const ['continuousTopToBottom'])
              (k, NovelReaderSettings.modes[k]!),
          ]
        : [
            ('auto', '自動'),
            for (final k in const [
              'galleryLeftToRight',
              'galleryRightToLeft',
              'galleryTopToBottom',
            ])
              (k, NovelReaderSettings.modes[k]!),
          ];

    void setTranslate(String? target) {
      if (target != null && !NovelTranslator.isConfigured) {
        context.showMessage(message: '請先到「設定 → 圖片翻譯」設定 AI 服務');
        return;
      }
      _changeSettings(() {
        settings.translate = target != null;
        if (target != null) settings.target = target;
      });
    }

    final specific = settings.bookId != null;
    // 和漫畫閱讀設定一樣：開了就只改這本，關了改全部小說共用的
    final scope = Material(
      color: cs.surfaceContainerLow,
      borderRadius: BorderRadius.circular(10),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SwitchListTile(
            dense: true,
            title: const Text('啟用此小說特定設定', style: TextStyle(fontSize: 13)),
            subtitle: Text(
              specific ? '正在編輯這本小說的設定' : '正在編輯全部小說共用的設定',
              style: const TextStyle(fontSize: 12),
            ),
            value: specific,
            onChanged: (v) {
              NovelReaderSettings.setBookSpecific(book.id, v);
              _changeSettings(() => settings = NovelReaderSettings.load(book.id));
            },
          ),
          if (specific)
            TextButton.icon(
              icon: const Icon(Icons.restart_alt, size: 16),
              label: const Text('清除這本小說的特定設定'),
              onPressed: () {
                // 重新從共用的設定複製一份
                NovelReaderSettings.setBookSpecific(book.id, false);
                NovelReaderSettings.setBookSpecific(book.id, true);
                _changeSettings(() => settings = NovelReaderSettings.load(book.id));
              },
            ),
        ],
      ),
    );

    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: size.height * 0.55),
      child: Scrollbar(
       controller: _panelScroll,
       thumbVisibility: true,
       child: SingleChildScrollView(
        controller: _panelScroll,
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
        child: Wrap(
          spacing: 24,
          children: [
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: SizedBox(width: size.width - 32, child: scope),
            ),
            row(
              '字級',
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton.outlined(
                    autofocus: true,
                    tooltip: '縮小',
                    icon: const Icon(Icons.text_decrease),
                    onPressed: settings.fontSize > 14
                        ? () => _changeSettings(() => settings.fontSize -= 2)
                        : null,
                  ),
                  SizedBox(
                    width: 48,
                    child: Text('${settings.fontSize.round()}',
                        textAlign: TextAlign.center, style: const TextStyle(fontSize: 16)),
                  ),
                  IconButton.outlined(
                    tooltip: '放大',
                    icon: const Icon(Icons.text_increase),
                    onPressed: settings.fontSize < 44
                        ? () => _changeSettings(() => settings.fontSize += 2)
                        : null,
                  ),
                ],
              ),
            ),
            row(
              '行距',
              segments<double>(
                const [(1.5, '緊'), (1.8, '標準'), (2.1, '寬')],
                settings.lineHeight,
                (v) => _changeSettings(() => settings.lineHeight = v),
              ),
            ),
            row(
              '背景',
              Wrap(
                spacing: 4,
                children: [
                  for (var i = 0; i < NovelReaderSettings.themes.length; i++)
                    Tooltip(
                      message: NovelReaderSettings.themes[i].$1,
                      child: InkWell(
                        customBorder: const CircleBorder(),
                        onTap: () => _changeSettings(() => settings.theme = i),
                        // 可點範圍 48
                        child: Padding(
                         padding: const EdgeInsets.all(6),
                         child: Container(
                          width: 36,
                          height: 36,
                          decoration: BoxDecoration(
                            color: NovelReaderSettings.themes[i].$2,
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: settings.theme == i ? cs.primary : cs.outlineVariant,
                              width: settings.theme == i ? 3 : 1,
                            ),
                          ),
                          child: Center(
                            child: Text(
                              '文',
                              style: TextStyle(
                                color: NovelReaderSettings.themes[i].$3,
                                fontSize: 14,
                              ),
                            ),
                          ),
                        ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            row(
              '文字方向',
              segments<String>(
                const [('auto', '自動'), ('h', '橫排'), ('v', '直排')],
                settings.writing,
                (v) => _changeSettings(() => settings.writing = v),
              ),
            ),
            row(
              '閱讀模式',
              segments<bool>(
                const [(false, '翻頁'), (true, '連續捲動')],
                _continuous,
                (v) {
                  if (v == _continuous) return;
                  _changeSettings(() => settings.mode = v
                      ? (style?.vertical == true
                          ? 'continuousRightToLeft'
                          : 'continuousTopToBottom')
                      : 'auto');
                },
              ),
            ),
            row(
              '方向',
              segments<String>(
                directions,
                _continuous ? _mode : settings.mode,
                (v) => _changeSettings(() => settings.mode = v),
              ),
            ),
            if (!_continuous)
              row(
                '翻頁動畫',
                segments<String>(
                  const [('book', '書本'), ('slide', '滑動'), ('none', '無')],
                  settings.turnStyle,
                  (v) {
                    setState(() => settings.turnStyle = v);
                    settings.save();
                  },
                ),
              ),
            if (!_continuous)
              row(
                '翻頁速度',
                segments<String>(
                  [for (final e in pageTurnSpeeds.entries) (e.key, e.value)],
                  appdata.settings['pageTurnSpeed']?.toString() ?? 'normal',
                  (v) {
                    setState(() => appdata.settings['pageTurnSpeed'] = v);
                    appdata.saveData();
                  },
                ),
              ),
            row(
              '簡繁',
              segments<NovelScript>(
                [for (final s in NovelScript.values) (s, s.label)],
                settings.script,
                (v) => _changeSettings(() => settings.script = v),
              ),
            ),
            row(
              'AI 翻譯',
              segments<String>(
                const [('-', '關'), ('zh-TW', '繁中'), ('zh', '簡中')],
                settings.translate ? settings.target : '-',
                (v) => setTranslate(v == '-' ? null : v),
              ),
            ),
            if (settings.translate)
              row(
                '譯文排法',
                segments<bool>(
                  const [(false, '只有譯文'), (true, '中英對照')],
                  settings.bilingual,
                  (v) => _changeSettings(() => settings.bilingual = v),
                ),
              ),
          ],
        ),
       ),
      ),
    );
  }
}

class _PagePainter extends CustomPainter {
  _PagePainter(this.painter, this.page, this.images, this.footer, this.key,
      {this.highlight});

  final NovelPainter painter;
  final NovelPage? page;
  final Map<String, ui.Image> images;
  final (String, String) footer;
  final String key;

  /// 朗讀中的那句。
  final (int, int)? highlight;

  @override
  void paint(Canvas canvas, Size size) {
    painter.paint(canvas, size, page,
        images: images,
        footerLeft: footer.$1,
        footerRight: footer.$2,
        highlight: highlight);
  }

  @override
  bool shouldRepaint(_PagePainter old) =>
      old.key != key ||
      old.highlight != highlight ||
      !identical(old.page, page) ||
      !identical(old.painter, painter);
}

/// 翻頁動畫：書本（捲起來翻走）或滑動。
class _TurnPainter extends CustomPainter {
  _TurnPainter({
    required this.turn,
    required this.anim,
    required this.style,
    required this.direction,
    required this.paper,
    required this.paintSnap,
  }) : super(repaint: anim);

  final _Turn turn;
  final Animation<double> anim;
  final String style;
  final CurlDirection direction;
  final Color paper;
  final void Function(Canvas canvas, Size size, _Snap? snap) paintSnap;

  @override
  void paint(Canvas canvas, Size size) {
    final to = turn.to;
    if (to == null) {
      paintSnap(canvas, size, turn.from);
      return;
    }
    final t = anim.value;
    if (style == 'slide') {
      final vertical = direction == CurlDirection.up;
      final extent = vertical ? size.height : size.width;
      // 往後翻：頁面往「下一頁的反方向」移；往前翻相反
      final out = direction == CurlDirection.right ? 1.0 : -1.0;
      final s = turn.forward ? out : -out;
      final a = s * t * extent;
      final b = a - s * extent;
      Offset o(double v) => vertical ? Offset(0, v) : Offset(v, 0);
      canvas.save();
      canvas.clipRect(Offset.zero & size);
      canvas.translate(o(a).dx, o(a).dy);
      paintSnap(canvas, size, turn.from);
      canvas.restore();
      canvas.save();
      canvas.clipRect(Offset.zero & size);
      canvas.translate(o(b).dx, o(b).dy);
      paintSnap(canvas, size, to);
      canvas.restore();
      return;
    }
    // 書本：往前翻是目前這頁翻走、露出下一頁；往後翻是前一頁翻回來蓋上
    final front = turn.forward ? turn.from : to;
    final under = turn.forward ? to : turn.from;
    PageCurlPainter(
      front: null,
      under: null,
      progress: t,
      direction: direction,
      paper: paper,
      drawFront: (c, s) => paintSnap(c, s, front),
      drawUnder: (c, s) => paintSnap(c, s, under),
    ).paint(canvas, size);
  }

  @override
  bool shouldRepaint(_TurnPainter old) =>
      !identical(old.turn, turn) || old.turn.to != turn.to || old.style != style;
}
