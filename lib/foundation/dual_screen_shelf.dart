import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:venera/components/components.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/context.dart';
import 'package:venera/foundation/dual_screen.dart';
import 'package:venera/foundation/favorites.dart';
import 'package:venera/foundation/history.dart';
import 'package:venera/foundation/log.dart';
import 'package:venera/novel/novel_manager.dart';
import 'package:venera/novel/novel_models.dart';
import 'package:venera/pages/comic_details_page/comic_page.dart';
import 'package:venera/pages/novel/novel_detail_page.dart';
import 'package:venera/utils/io.dart';

/// 雙屏掌機：不在閱讀頁時，另一個螢幕顯示書架（最近閱讀、收藏）。
/// 點書架上的漫畫，就在主畫面打開那本漫畫的詳情頁；長按可以拖曳調整位置；
/// 收藏分頁可以選只顯示某一個收藏資料夾。
///
/// 閱讀頁打開時，另一個螢幕切換成閱讀（見 reader.dart）；閱讀頁關閉時再呼叫
/// [show] 回到書架。
class DualScreenShelf {
  DualScreenShelf._();

  /// 書架上每個分頁最多幾本。
  static const _maxItems = 60;

  /// 封面縮小後的寬度（實際像素），夠下螢幕的格子用就好。
  static const _coverWidth = 240;

  static const _background = 0xFF141218;

  /// 使用者自己排的順序：{分頁代號: [漫畫代號...]}。
  static const _orderSetting = 'dualShelfOrder';

  /// 收藏分頁要顯示的資料夾；null 是全部。
  static const _folderSetting = 'dualShelfFolder';

  /// 小說分頁要顯示的：null 全部、收藏、本機，或收藏的資料夾名稱。
  static const _novelFolderSetting = 'dualShelfNovelFolder';
  static const _novelFav = '\u0001fav', _novelLocal = '\u0001local';

  /// 小說分頁的選項（另一個螢幕顯示的名稱），前兩個固定是收藏、本機。
  static List<String> get _novelFolderOptions =>
      [_novelFav, _novelLocal, ...NovelManager().folderNames];

  static String _novelFolderLabel(String f) => switch (f) {
        _novelFav => '收藏',
        _novelLocal => '本機',
        _ => f,
      };

  static String? get _novelFolder {
    final f = appdata.settings[_novelFolderSetting];
    if (f is! String) return null;
    // 資料夾被刪掉或改名了就回到全部
    return _novelFolderOptions.contains(f) ? f : null;
  }

  /// 最近閱讀裡被隱藏的漫畫。
  static const _hiddenSetting = 'dualShelfHidden';

  /// 收藏分頁裡被隱藏的漫畫（跟最近閱讀分開記）。
  static const _hiddenFavSetting = 'dualShelfHiddenFav';

  /// 小說分頁裡被隱藏的套書（記套書 id）。
  static const _hiddenNovelSetting = 'dualShelfHiddenNovel';

  /// 舊版在最近閱讀「刪除紀錄」小說時只是把它藏起來；改成真的刪除紀錄後，
  /// 把那些藏起來的小說紀錄清掉（只做一次）。
  static const _migratedNovelDelete = 'dualShelfNovelDeleteMigrated';

  /// 最近閱讀（0）／漫畫（1）／小說分頁標籤連點 8 下後為 true：那個分頁隱藏的書
  /// 暫時顯示在最上面；切到別的分頁或進閱讀頁就又藏起來。
  static bool _reveal = false;
  static bool _revealFav = false;
  static bool _revealNovel = false;

  /// (分頁代號, 標題, 漫畫)
  static final _tabs = <(String, String, List<Object>)>[];

  static Set<String> _readHidden(String setting) {
    final v = appdata.settings[setting];
    return v is List ? {for (final e in v) e.toString()} : <String>{};
  }

  static Set<String> get _hidden => _readHidden(_hiddenSetting);

  static Set<String> get _hiddenFav => _readHidden(_hiddenFavSetting);

  static void _setHidden(Object comic, bool hide, {bool favorites = false}) {
    final setting = favorites ? _hiddenFavSetting : _hiddenSetting;
    final hidden = _readHidden(setting);
    final key = _comicKey(comic);
    if (hide ? !hidden.add(key) : !hidden.remove(key)) return;
    appdata.settings[setting] = hidden.toList();
    appdata.saveData();
    if (!favorites) hiddenChanges.value++;
  }

  /// 隱藏清單變動時遞增（首頁的歷史和另一個螢幕的書架共用同一份清單）。
  static final hiddenChanges = ValueNotifier<int>(0);

  /// 這本漫畫（或小說）是否在最近閱讀裡被隱藏。
  static bool isHidden(Object comic) => _hidden.contains(_comicKey(comic));

  /// 首頁的歷史長按隱藏／取消隱藏；另一個螢幕的書架也跟著更新。
  static void setHidden(Object comic, bool hide) {
    _setHidden(comic, hide);
    if (DualScreen.available && !_reading) unawaited(_refresh());
  }

  static Set<String> get _hiddenNovel => _readHidden(_hiddenNovelSetting);

  /// 這套小說（或只有一本的那本）是否在小說書架上被隱藏。
  static bool isNovelHidden(String seriesId) => _hiddenNovel.contains(seriesId);

  /// 小說書架的隱藏／取消隱藏（主畫面的選單和另一個螢幕共用）。
  static void setNovelHidden(String seriesId, bool hide) {
    final hidden = _hiddenNovel;
    if (hide ? !hidden.add(seriesId) : !hidden.remove(seriesId)) return;
    appdata.settings[_hiddenNovelSetting] = hidden.toList();
    appdata.saveData();
    hiddenChanges.value++;
    if (DualScreen.available && !_reading) unawaited(_refresh());
  }

  /// 舊版「刪除紀錄」藏起來的小說：改成真的刪除閱讀紀錄。
  static Future<void> _migrateNovelDelete() async {
    if (appdata.settings[_migratedNovelDelete] == true) return;
    final hidden = _hidden;
    final novelKeys = hidden.where((k) => k.startsWith('novel|')).toList();
    if (novelKeys.isNotEmpty) {
      await NovelManager().ensureInit();
      for (final k in novelKeys) {
        final book = NovelManager().findBook(k.substring(6));
        if (book != null) NovelManager().forgetRead(book);
        hidden.remove(k);
      }
      appdata.settings[_hiddenSetting] = hidden.toList();
      hiddenChanges.value++;
    }
    appdata.settings[_migratedNovelDelete] = true;
    appdata.saveData();
  }

  /// 每次重新整理書架就遞增；舊的封面載入發現自己被取代就停下來。
  static int _generation = 0;

  static bool _reading = false;

  static bool _listening = false;

  static Timer? _refreshTimer;

  /// App 啟動、閱讀頁關閉時呼叫：另一個螢幕顯示書架。
  static Future<void> show() async {
    if (!DualScreen.available) return;
    _reading = false;
    _listen();
    DualScreen.onShelf = _onShelfEvent;
    await DualScreen.open();
    // 書架跟著裝置平常的方向，不套用閱讀頁的旋轉
    await DualScreen.setUserTurns(0);
    try {
      await _migrateNovelDelete();
    } catch (e) {
      Log.error('DualScreenShelf', 'Failed to migrate novel deletes: $e');
    }
    await _refresh();
  }

  /// 閱讀頁打開時呼叫：書架讓位給閱讀畫面，也停止背景重新整理。
  static void enterReader() {
    _reading = true;
    _reveal = false;
    _revealFav = false;
    _revealNovel = false;
    _generation++;
    _refreshTimer?.cancel();
  }

  /// 閱讀紀錄或收藏變動時，延遲一點再重新整理（避免一次改很多筆時一直重整）。
  static void _listen() {
    if (_listening) return;
    _listening = true;
    HistoryManager().addListener(_scheduleRefresh);
    LocalFavoritesManager().addListener(_scheduleRefresh);
    NovelManager().addListener(_scheduleRefresh);
  }

  /// 小說分頁的套書（順序和另一個螢幕上的一樣）。
  static List<NovelSeries> _novels = const [];

  /// 小說分頁是第幾個分頁。
  static int get _novelTab => _tabs.length;

  static Map<String, Object?> _novelItem(Novel b) => {
        'title': b.title,
        'subtitle': b.readAt == null
            ? '未讀'
            : b.percent >= 0.995
                ? '讀完'
                : '${(b.percent * 100).round()}%',
        'progress': b.percent,
      };

  static Future<void> _sendCover(
    String? path,
    int tab,
    int index, {
    int? sub,
    required int generation,
  }) async {
    if (path == null) return;
    try {
      final (pixels, width, height) = await DualScreen.decodeImage(
        ResizeImage(FileImage(File(path)), width: _coverWidth, allowUpscaling: false),
        timeout: const Duration(seconds: 20),
      );
      if (generation != _generation) return;
      await DualScreen.showShelfCover(tab, index, pixels, width, height, sub: sub);
    } catch (e) {
      // 單一封面失敗就略過，格子上顯示書名
    }
  }

  /// 另一個螢幕展開了第 [index] 套：把這套每一本的封面送過去。
  static Future<void> _sendSeriesCovers(int index) async {
    if (index < 0 || index >= _novels.length) return;
    final generation = _generation;
    final series = _novels[index];
    for (var i = 0; i < series.books.length; i++) {
      if (generation != _generation) return;
      await _sendCover(
        NovelManager().coverPathOf(series.books[i]),
        _novelTab,
        index,
        sub: i,
        generation: generation,
      );
    }
  }

  static void _scheduleRefresh() {
    if (_reading) return;
    _refreshTimer?.cancel();
    _refreshTimer = Timer(const Duration(seconds: 1), () {
      if (!_reading) _refresh();
    });
  }

  static String _comicKey(Object c) => switch (c) {
        Novel() => 'novel|${c.id}',
        Comic() => '${c.sourceKey}|${c.id}',
        _ => '',
      };

  static String? get _folder {
    final f = appdata.settings[_folderSetting];
    if (f is! String) return null;
    // 資料夾被刪掉或改名了就回到全部
    return LocalFavoritesManager().existsFolder(f) ? f : null;
  }

  static String _favoritesTabId(String? folder) => 'fav:${folder ?? '*'}';

  /// 套用使用者排的順序：沒排過的（例如剛讀的）放最前面，照原本的順序；
  /// 排過的照使用者的順序接在後面。
  static List<Object> _applyOrder(String tabId, List<Object> comics) {
    final stored = appdata.settings[_orderSetting];
    final order = stored is Map && stored[tabId] is List
        ? (stored[tabId] as List).map((e) => e.toString()).toList()
        : const <String>[];
    if (order.isEmpty) return comics;
    final byKey = {for (final c in comics) _comicKey(c): c};
    final ordered = <Object>[];
    for (final k in order) {
      final c = byKey.remove(k);
      if (c != null) ordered.add(c);
    }
    final fresh = comics.where((c) => byKey.containsKey(_comicKey(c)));
    return [...fresh, ...ordered];
  }

  static void _saveOrder(String tabId, List<Object> comics) {
    final stored = appdata.settings[_orderSetting];
    final map = stored is Map
        ? Map<String, dynamic>.from(stored)
        : <String, dynamic>{};
    map[tabId] = comics.map(_comicKey).toList();
    appdata.settings[_orderSetting] = map;
    appdata.saveData();
  }

  static Future<void> _refresh() async {
    final generation = ++_generation;
    List<Object> recent = const [];
    List<Comic> favorites = const [];
    List<String> folders = const [];
    final folder = _folder;
    try {
      recent = HistoryManager().getRecent();
    } catch (e) {
      Log.error('DualScreenShelf', 'Failed to load history: $e');
    }
    // 最近閱讀也放讀過的小說，和漫畫照最後閱讀的時間排在一起
    try {
      await NovelManager().ensureInit();
      final novels = [
        for (final s in NovelManager().allSeries())
          for (final b in s.books)
            if (b.readAt != null) b,
      ];
      if (novels.isNotEmpty) {
        DateTime timeOf(Object o) => switch (o) {
              Novel() => o.readAt!,
              History() => o.time,
              _ => DateTime.fromMillisecondsSinceEpoch(0),
            };
        recent = [...recent, ...novels]
          ..sort((a, b) => timeOf(b).compareTo(timeOf(a)));
      }
    } catch (e) {
      Log.error('DualScreenShelf', 'Failed to load novel history: $e');
    }
    try {
      final manager = LocalFavoritesManager();
      folders = manager.folderNames;
      if (folder != null) {
        // 單一資料夾：照資料夾自己的排序
        favorites = manager.getFolderComics(folder);
      } else {
        final all = manager.getAllComics();
        // 最新收藏的在前
        all.sort((a, b) => b.time.compareTo(a.time));
        favorites = all;
      }
    } catch (e) {
      Log.error('DualScreenShelf', 'Failed to load favorites: $e');
    }
    final favId = _favoritesTabId(folder);
    // 最近閱讀：隱藏的拿掉；連點 8 下顯示時放在最上面
    final hidden = _hidden;
    // 最近閱讀固定照閱讀時間排（不套用拖曳過的順序）
    final orderedRecent = recent;
    final shownRecent = [
      if (_reveal) ...orderedRecent.where((c) => hidden.contains(_comicKey(c))),
      ...orderedRecent.where((c) => !hidden.contains(_comicKey(c))),
    ];
    // 收藏：一樣，隱藏的拿掉；連點 8 下收藏分頁時放在最上面
    final hiddenFav = _hiddenFav;
    final orderedFav = _applyOrder(favId, favorites);
    final shownFav = [
      if (_revealFav)
        ...orderedFav.where((c) => hiddenFav.contains(_comicKey(c))),
      ...orderedFav.where((c) => !hiddenFav.contains(_comicKey(c))),
    ];
    _tabs
      ..clear()
      ..add((
        'recent',
        '最近閱讀',
        shownRecent.take(_maxItems).toList(),
      ))
      ..add((
        favId,
        '漫畫',
        shownFav.take(_maxItems).toList(),
      ));

    try {
      await NovelManager().ensureInit();
      // 隱藏的拿掉；連點 8 下小說分頁時放在最上面
      final nf = _novelFolder;
      final all = switch (nf) {
        null => NovelManager().allSeries(),
        _novelFav => NovelManager().favoriteSeries(),
        _novelLocal => NovelManager().localSeries(),
        _ => NovelManager().favoriteSeries(nf),
      };
      final hiddenNovel = _hiddenNovel;
      _novels = [
        if (_revealNovel) ...all.where((s) => hiddenNovel.contains(s.id)),
        ...all.where((s) => !hiddenNovel.contains(s.id)),
      ].take(_maxItems).toList();
    } catch (e) {
      _novels = const [];
      Log.error('DualScreenShelf', 'Failed to load novels: $e');
    }
    if (generation != _generation) return;

    await DualScreen.showShelf(
      [
        for (final (id, title, comics) in _tabs)
          {
            'title': title,
            'items': [
              for (final c in comics)
                {
                  if (c is Novel) ...{
                    'title': c.title,
                    'subtitle': '小說 · ${_novelItem(c)['subtitle']}',
                  } else if (c is Comic) ...{
                    'title': c.title,
                    'subtitle': (c.subtitle ?? '').trim(),
                  },
                  if (id == 'recent'
                      ? hidden.contains(_comicKey(c))
                      : hiddenFav.contains(_comicKey(c)))
                    'hidden': true,
                },
            ],
            if (id.startsWith('fav:')) ...{
              'folders': folders,
              'folder': folder,
            },
          },
        {
          'title': '小說',
          'kind': 'novel',
          'empty': switch (_novelFolder) {
            null => '還沒有小說\n在「本機」頁切到「小說」匯入',
            _novelFav => '還沒有收藏的網路小說',
            _novelLocal => '還沒有匯入的小說',
            _ => '這個資料夾還沒有書',
          },
          'folders': [for (final f in _novelFolderOptions) _novelFolderLabel(f)],
          'folder': _novelFolder == null ? null : _novelFolderLabel(_novelFolder!),
          'items': [
            for (final s in _novels)
              {
                if (s.isSingle) ...{
                  ..._novelItem(s.books.first),
                  'id': s.id,
                } else ...{
                  'id': s.id,
                  'title': s.title,
                  'subtitle': '${s.books.length} 本',
                  'books': [for (final b in s.books) _novelItem(b)],
                },
                if (_hiddenNovel.contains(s.id)) 'hidden': true,
              },
          ],
        },
      ],
      background: _background,
    );

    // 小說封面先送（數量少），再送漫畫的
    for (var i = 0; i < _novels.length; i++) {
      if (generation != _generation) return;
      await _sendCover(
        NovelManager().seriesCoverPath(_novels[i]),
        _novelTab,
        i,
        generation: generation,
      );
    }

    // 封面一張一張載入、送過去；書架被重新整理或進了閱讀頁就停。
    // 用漫畫本身找目前的位置，使用者在載入途中拖曳換位也不會送錯格。
    for (var t = 0; t < _tabs.length; t++) {
      final comics = _tabs[t].$3;
      for (final comic in [...comics]) {
        if (generation != _generation) return;
        final ImageProvider? provider;
        if (comic is Novel) {
          final path = NovelManager().coverPathOf(comic);
          provider = path == null ? null : FileImage(File(path));
        } else {
          provider = findImageProvider(comic as Comic);
        }
        if (provider == null) continue;
        try {
          final (pixels, width, height) = await DualScreen.decodeImage(
            ResizeImage(provider, width: _coverWidth, allowUpscaling: false),
            timeout: const Duration(seconds: 20),
          );
          if (generation != _generation) return;
          final index = comics.indexOf(comic);
          if (index < 0) continue;
          await DualScreen.showShelfCover(t, index, pixels, width, height);
        } catch (e) {
          // 單一封面失敗就略過，書架上那格顯示書名
        }
      }
    }
  }

  static void _onShelfEvent(String kind, Map<String, dynamic> args) {
    int arg(String name) => (args[name] as num?)?.toInt() ?? 0;
    switch (kind) {
      case 'shelfOpen' when arg('dx') == _novelTab:
        // 小說：第 dy 套；sub 是套書裡的第幾本（只有一本的套書沒有 sub）
        final index = arg('dy');
        if (index < 0 || index >= _novels.length) return;
        final books = _novels[index].books;
        final sub = (args['sub'] as num?)?.toInt() ?? 0;
        if (sub < 0 || sub >= books.length) return;
        final book = NovelManager().findBook(books[sub].id) ?? books[sub];
        _openNovel(book);
      case 'shelfNovelDelete':
        // 小說分頁第 dy 套（或只有一本的那本）長按刪除
        final index = arg('dy');
        if (index < 0 || index >= _novels.length) return;
        unawaited(NovelManager().deleteSeries(_novels[index]));
      case 'shelfNovelJoin':
        // 小說分頁第 dy 套（或那一本）整個併到第 to 套
        final index = arg('dy'), to = arg('to');
        if (index < 0 || index >= _novels.length || to < 0 || to >= _novels.length || to == index) return;
        NovelManager().moveBooks(_novels[index].books, _novels[to].id);
      case 'shelfMove' when arg('dx') == _novelTab:
        // 小說分頁拖曳換位：另一個螢幕的位置可能少了隱藏的，換算成整個書櫃的位置
        final from = arg('dy'), to = arg('to');
        if (from < 0 || from >= _novels.length || to < 0 || to >= _novels.length) return;
        final ids = [for (final s in NovelManager().allSeries()) s.id];
        final a = ids.indexOf(_novels[from].id), b = ids.indexOf(_novels[to].id);
        if (a < 0 || b < 0) return;
        final moved = _novels.removeAt(from);
        _novels.insert(to, moved);
        NovelManager().moveSeries(a, b);
      case 'shelfNovelHide':
        // 小說分頁第 dy 套：hide 為 true 隱藏，false 取消隱藏
        final index = arg('dy');
        if (index < 0 || index >= _novels.length) return;
        setNovelHidden(_novels[index].id, args['hide'] == true);
      case 'shelfExpand':
        unawaited(_sendSeriesCovers(arg('dy')));
      case 'shelfOpen':
        _open(arg('dx'), arg('dy'));
      case 'shelfMove':
        _move(arg('dx'), arg('dy'), arg('to'));
      case 'shelfHide':
        // 第 dx 個分頁（最近閱讀／收藏）第 dy 本：hide 為 true 隱藏，false 取消隱藏
        final tab = arg('dx'), index = arg('dy');
        if (tab < 0 || tab >= _tabs.length) return;
        final comics = _tabs[tab].$3;
        if (index < 0 || index >= comics.length) return;
        _setHidden(
          comics[index],
          args['hide'] == true,
          favorites: _tabs[tab].$1 != 'recent',
        );
        unawaited(_refresh());
      case 'shelfDelete':
        // 最近閱讀第 dy 本：從閱讀紀錄刪掉（跟歷史頁的刪除一樣）
        final tab = arg('dx'), index = arg('dy');
        if (tab < 0 || tab >= _tabs.length) return;
        final comics = _tabs[tab].$3;
        if (index < 0 || index >= comics.length) return;
        final comic = comics[index];
        if (comic is Novel) {
          // 小說：刪除閱讀紀錄（進度歸零，書還在書架上）
          _setHidden(comic, false);
          final book = NovelManager().findBook(comic.id) ?? comic;
          NovelManager().forgetRead(book);
          unawaited(_refresh());
          return;
        }
        if (comic is! History) return;
        if (appdata.settings['clearReadingProgressOnSingleHistoryDelete'] ==
            true) {
          unawaited(
            HistoryManager().clearReadingProgress(comic.id, comic.type),
          );
        } else {
          HistoryManager().hide(comic.id, comic.type);
        }
        _setHidden(comic, false);
        unawaited(_refresh());
      case 'shelfReveal':
        // dx：0 最近閱讀、1 漫畫、小說分頁
        if (arg('dx') == _novelTab) {
          _revealNovel = true;
        } else if (arg('dx') == 1) {
          _revealFav = true;
        } else {
          _reveal = true;
        }
        unawaited(_refresh());
      case 'shelfConceal':
        if (!_reveal && !_revealFav && !_revealNovel) return;
        _reveal = false;
        _revealFav = false;
        _revealNovel = false;
        unawaited(_refresh());
      case 'shelfNovelFolder':
        // 小說分頁：dx 是選項的位置（收藏、本機、各資料夾），-1 是全部
        final index = arg('dx');
        final options = _novelFolderOptions;
        appdata.settings[_novelFolderSetting] =
            index >= 0 && index < options.length ? options[index] : null;
        appdata.saveData();
        unawaited(_refresh());
      case 'shelfFolder':
        // dx 是資料夾在清單裡的位置，-1 是全部
        final index = arg('dx');
        final folders = LocalFavoritesManager().folderNames;
        appdata.settings[_folderSetting] =
            index >= 0 && index < folders.length ? folders[index] : null;
        appdata.saveData();
        unawaited(_refresh());
    }
  }

  /// 另一個螢幕上把第 [tab] 個分頁的第 [from] 本拖到第 [to] 個位置
  /// （另一個螢幕已經自己換好了，這裡只記下來）。
  static void _move(int tab, int from, int to) {
    if (tab < 0 || tab >= _tabs.length) return;
    final (id, _, comics) = _tabs[tab];
    if (id == 'recent') return;
    if (from < 0 || from >= comics.length) return;
    to = to.clamp(0, comics.length - 1);
    if (from == to) return;
    final comic = comics.removeAt(from);
    comics.insert(to, comic);
    _saveOrder(id, comics);
  }

  /// 小說和漫畫一樣先開介紹頁。
  static void _openNovel(Novel book) {
    final context = App.mainNavigatorKey?.currentContext ?? App.rootContext;
    context.to(() => NovelDetailPage(book: book));
  }

  /// 另一個螢幕上點了書架的第 [tab] 個分頁、第 [index] 本漫畫。
  static void _open(int tab, int index) {
    if (tab < 0 || tab >= _tabs.length) return;
    final comics = _tabs[tab].$3;
    if (index < 0 || index >= comics.length) return;
    final comic = comics[index];
    if (comic is Novel) {
      _openNovel(NovelManager().findBook(comic.id) ?? comic);
      return;
    }
    if (comic is! Comic) return;
    App.mainNavigatorKey?.currentContext?.to(
      () => ComicPage(
        id: comic.id,
        sourceKey: comic.sourceKey,
        cover: comic.cover,
        title: comic.title,
      ),
    );
  }
}
