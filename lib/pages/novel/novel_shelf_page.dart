import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:venera/components/components.dart';
import 'package:venera/components/reorder_slide.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/content_kind.dart';
import 'package:venera/foundation/dual_screen_shelf.dart';
import 'package:venera/novel/novel_manager.dart';
import 'package:venera/novel/novel_models.dart';
import 'package:venera/pages/novel/novel_detail_page.dart';
import 'package:venera/pages/novel/novel_reader_page.dart';
import 'package:venera/pages/novel/novel_source_page.dart';
import 'package:venera/utils/io.dart';

/// 打開一本書的介紹頁（和漫畫一樣，從那裡開始或繼續讀）。
Future<void> openNovel(BuildContext context, Novel book) {
  return context.to(() => NovelDetailPage(book: book));
}

/// 直接接著上次讀。
Future<void> readNovel(Novel book) {
  // 跟漫畫閱讀器一樣開在最外層，蓋掉側邊欄。
  return App.rootContext.to(() => NovelReaderPage(book: book));
}

/// 把資料夾（每個子資料夾是一套）或單一檔案匯入小說書庫，顯示進度與結果。
/// 回傳匯入了幾本；失敗時回傳 null。
/// [copy] 為 false 時 EPUB 不複製進 App，直接讀資料夾裡原本的檔案。
Future<int?> importNovels(BuildContext context, {Directory? dir, File? file, bool copy = true}) async {
  final dialog = showLoadingDialog(
    context,
    barrierDismissible: false,
    allowCancel: false,
    withProgress: true,
    message: '匯入中…',
  );
  NovelImportResult result;
  try {
    void progress(int done, int total, String name) {
      dialog.setProgress(total == 0 ? null : done / total);
      if (name.isNotEmpty) dialog.setMessage('匯入中 ${done + 1} / $total\n$name');
    }

    result = dir != null
        ? await NovelManager().importDirectory(dir, onProgress: progress, copy: copy)
        : await NovelManager().importFiles([file!], onProgress: progress);
  } catch (e) {
    dialog.close();
    App.rootContext.showMessage(message: '匯入失敗：$e');
    return null;
  }
  dialog.close();
  final parts = [
    '匯入 ${result.imported} 本小說',
    if (result.skipped > 0) '略過已有的 ${result.skipped} 本',
    if (result.failed.isNotEmpty) '失敗 ${result.failed.length} 本',
  ];
  if (result.failed.isEmpty) {
    App.rootContext.showMessage(message: parts.join('，'));
  } else {
    showDialog(
      context: App.rootContext,
      builder: (context) => AlertDialog(
        title: Text(parts.join('，')),
        content: SingleChildScrollView(child: Text(result.failed.join('\n'))),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('確定')),
        ],
      ),
    );
  }
  return result.imported;
}

/// 匯入資料夾前問：要不要把 EPUB 複製進 App（和漫畫匯入的「複製到 App 本機路徑」一樣）。
/// 回傳 null 是取消。上次的選擇會記住。
Future<bool?> askNovelCopy(BuildContext context) {
  var copy = appdata.implicitData['novelImportCopy'] != false;
  return showDialog<bool>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setLocal) => AlertDialog(
        title: const Text('匯入小說資料夾'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: copy,
              onChanged: (v) => setLocal(() => copy = v ?? copy),
              title: const Text('複製到 App 本機路徑'),
            ),
            Text(
              copy
                  ? '會複製一份 EPUB 到 App 裡，原本的檔案之後可以移走或刪掉。'
                  : '不複製，直接讀資料夾裡的 EPUB，不多佔空間；但原本的檔案不能移走、改名或刪掉，不然會讀不到。\nTXT 匯入時要轉成 UTF-8，還是會存一份。',
              style: TextStyle(color: Theme.of(context).colorScheme.outline, fontSize: 13),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
          FilledButton(
            onPressed: () {
              appdata.implicitData['novelImportCopy'] = copy;
              appdata.writeImplicitData();
              Navigator.pop(context, copy);
            },
            child: const Text('匯入'),
          ),
        ],
      ),
    ),
  );
}

// 書架格子的大小（書架、套書頁共用）
const _pad = 16.0;
const _maxExtent = 150.0;
const _mainGap = 16.0;
const _crossGap = 14.0;
const _aspect = 0.56;

/// 小說書櫃：第一層是套書（只有一本的直接是那本書），點套書展開第二層。
class NovelShelfPage extends StatefulWidget {
  const NovelShelfPage({super.key});

  @override
  State<NovelShelfPage> createState() => _NovelShelfPageState();
}

class _NovelShelfPageState extends State<NovelShelfPage> {
  List<NovelSeries> _series = const [];
  bool _loading = true;
  /// 匯入中留著資料夾選擇器：它被回收時會清掉暫存的資料夾。
  // ignore: unused_field
  DirectoryPicker? _picker;

  @override
  void initState() {
    super.initState();
    NovelManager().addListener(_reload);
    DualScreenShelf.hiddenChanges.addListener(_reload);
    NovelManager().ensureInit().then((_) => _reload());
  }

  @override
  void dispose() {
    NovelManager().removeListener(_reload);
    DualScreenShelf.hiddenChanges.removeListener(_reload);
    _scroll.dispose();
    super.dispose();
  }

  void _reload() {
    if (!mounted) return;
    setState(() {
      _series = NovelManager().allSeries();
      _loading = false;
    });
  }

  // ---------- 長按拖曳換位 ----------

  final _gridKey = GlobalKey();
  final _scroll = ScrollController();
  int? _dragFrom;
  int? _dragIndex;
  bool _dragMoved = false;

  /// 手指在第幾格（和 GridView 的 MaxCrossAxisExtent 算法一樣）。
  int? _indexAt(Offset global) {
    final box = _gridKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || _series.isEmpty) return null;
    final p = box.globalToLocal(global);
    // 太靠近上下邊緣就順便捲動
    if (_scroll.hasClients) {
      final pos = _scroll.position;
      double? jump;
      if (p.dy < 48) jump = pos.pixels - 14;
      if (p.dy > box.size.height - 48) jump = pos.pixels + 14;
      if (jump != null) _scroll.jumpTo(jump.clamp(pos.minScrollExtent, pos.maxScrollExtent));
    }
    final cross = (box.size.width - _pad * 2).clamp(1.0, double.infinity);
    final count = (cross / (_maxExtent + _crossGap)).ceil().clamp(1, 1000);
    final w = (cross - _crossGap * (count - 1)) / count;
    final h = w / _aspect;
    final offset = _scroll.hasClients ? _scroll.offset : 0.0;
    final col = ((p.dx - _pad) / (w + _crossGap)).floor().clamp(0, count - 1);
    final row = ((p.dy - _pad + offset) / (h + _mainGap)).floor();
    if (row < 0) return 0;
    return (row * count + col).clamp(0, _series.length - 1);
  }

  /// 第幾格的左上角（被擠開的格子滑動用）。
  Offset _slot(int index) {
    final box = _gridKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null) return Offset.zero;
    return gridSlot(
      index: index,
      width: box.size.width,
      maxExtent: _maxExtent,
      crossGap: _crossGap,
      mainGap: _mainGap,
      aspect: _aspect,
      padLeft: _pad,
      padRight: _pad,
      padTop: _pad,
    );
  }
  void _endDrag() {
    final from = _dragFrom, to = _dragIndex;
    final moved = _dragMoved;
    setState(() => _dragFrom = _dragIndex = null);
    if (from == null || to == null) return;
    if (!moved) {
      // 長按沒拖：跳出這套的選單
      showSeriesMenu(context, _series[to]);
      return;
    }
    if (from != to) NovelManager().moveSeries(from, to);
  }

  Future<void> _import({required bool folder}) async {
    DirectoryPicker? picker;
    Directory? dir;
    File? file;
    if (folder) {
      picker = _picker = DirectoryPicker();
      dir = await picker.pickDirectory();
      if (dir == null) return;
    } else {
      final f = await selectFile(ext: ['epub', 'txt']);
      if (f == null) return;
      file = File(f.path);
    }
    if (!mounted) return;
    var copy = true;
    // 選到的資料夾是暫存的複本（有些平台會這樣）就一定要複製
    if (dir != null && !dir.path.startsWith(App.cachePath)) {
      final c = await askNovelCopy(context);
      if (c == null || !mounted) {
        _picker = null;
        return;
      }
      copy = c;
    }
    try {
      await importNovels(context, dir: dir, file: file, copy: copy);
    } finally {
      // 匯入完才讓資料夾選擇器被回收（它被回收時會清掉暫存的資料夾）
      _picker = null;
    }
  }

  void _openSeries(NovelSeries s) {
    if (s.isSingle) {
      openNovel(context, s.books.first);
      return;
    }
    // 和其他頁一樣的換頁動畫
    context.to(() => NovelSeriesPage(seriesId: s.id));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          onPressed: () => context.pop(),
        ),
        title: const KindSwitch(),
        actions: [
          IconButton(
            tooltip: '小說書源',
            icon: const Icon(Icons.source_outlined),
            onPressed: () => context.to(() => const NovelSourcePage()),
          ),
          IconButton(
            tooltip: '匯入檔案（EPUB、TXT）',
            icon: const Icon(Icons.note_add_outlined),
            onPressed: () => _import(folder: false),
          ),
          IconButton(
            tooltip: '匯入資料夾（每個子資料夾是一套）',
            icon: const Icon(Icons.create_new_folder_outlined),
            onPressed: () => _import(folder: true),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _series.isEmpty
              ? _empty(context)
              : GridView.builder(
                  key: _gridKey,
                  controller: _scroll,
                  padding: const EdgeInsets.all(_pad),
                  // 拖曳中不要讓格子跟著捲
                  physics: _dragIndex != null ? const NeverScrollableScrollPhysics() : null,
                  gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                    maxCrossAxisExtent: _maxExtent,
                    mainAxisSpacing: _mainGap,
                    crossAxisSpacing: _crossGap,
                    childAspectRatio: _aspect,
                  ),
                  itemCount: _series.length,
                  // 換位置時沿用同一格的 State（被擠開的格子才能滑過去）
                  findChildIndexCallback: (key) {
                    final i = _series.indexWhere((s) => ValueKey(s.id) == key);
                    return i < 0 ? null : i;
                  },
                  itemBuilder: (context, i) {
                    final s = _series[i];
                    final dragging = _dragIndex == i;
                    // 長按不動：選單；長按拖曳：換位置（和漫畫書架一樣）
                    return ReorderSlide(
                      key: ValueKey(s.id),
                      index: i,
                      slot: _slot,
                      child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onLongPressStart: (_) {
                        HapticFeedback.lightImpact();
                        setState(() {
                          _dragFrom = _dragIndex = i;
                          _dragMoved = false;
                        });
                      },
                      onLongPressMoveUpdate: (d) {
                        if (d.offsetFromOrigin.distance > 12) _dragMoved = true;
                        if (!_dragMoved) return;
                        final target = _indexAt(d.globalPosition);
                        final cur = _dragIndex;
                        if (target == null || cur == null || target == cur) return;
                        setState(() {
                          final list = [..._series];
                          list.insert(target, list.removeAt(cur));
                          _series = list;
                          _dragIndex = target;
                        });
                      },
                      onLongPressEnd: (_) => _endDrag(),
                      onLongPressCancel: () {
                        if (_dragIndex != null) _endDrag();
                      },
                      child: AnimatedScale(
                        scale: dragging ? 1.08 : 1.0,
                        duration: const Duration(milliseconds: 120),
                        child: Opacity(
                          // 隱藏的（下方螢幕書架不顯示）變暗
                          opacity: DualScreenShelf.isNovelHidden(s.id)
                              ? 0.45
                              : _dragIndex != null && !dragging
                                  ? 0.75
                                  : 1.0,
                          child: NovelCoverTile(
                            heroTag: 'novel-series-${s.id}',
                            coverPath: NovelManager().seriesCoverPath(s),
                            title: s.title,
                            subtitle: [
                              if (DualScreenShelf.isNovelHidden(s.id)) '已隱藏',
                              s.isSingle
                                  ? _progressText(s.books.first)
                                  : '${s.books.length} 本',
                            ].join(' · '),
                            stacked: !s.isSingle,
                            progress: s.isSingle ? s.books.first.percent : null,
                            autofocus: i == 0,
                            onTap: () => _openSeries(s),
                          ),
                        ),
                      ),
                    ),
                    );
                  },
                ),
    );
  }

  Widget _empty(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.menu_book_outlined, size: 56, color: context.colorScheme.outline),
          const SizedBox(height: 12),
          const Text('還沒有小說'),
          const SizedBox(height: 4),
          Text('支援 EPUB、TXT；整個資料夾匯入時，每個子資料夾是一套書',
              style: TextStyle(color: context.colorScheme.outline, fontSize: 13)),
          const SizedBox(height: 16),
          Wrap(
            spacing: 12,
            children: [
              FilledButton.icon(
                autofocus: true,
                onPressed: () => _import(folder: true),
                icon: const Icon(Icons.create_new_folder_outlined),
                label: const Text('匯入資料夾'),
              ),
              OutlinedButton.icon(
                onPressed: () => _import(folder: false),
                icon: const Icon(Icons.note_add_outlined),
                label: const Text('匯入檔案'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

String _progressText(Novel b) {
  if (b.readAt == null) return '未讀';
  final p = (b.percent * 100).round();
  return p >= 100 ? '讀完' : '讀到 $p%';
}

/// 選一套書（加入套書用）；[exclude] 是自己這套，不列出來。
Future<NovelSeries?> pickSeries(BuildContext context, {required String exclude, required String what}) {
  final list = NovelManager().allSeries().where((s) => s.id != exclude).toList()
    ..sort((a, b) {
      // 真的套書在前面，再照名字排
      final r = (a.isSingle ? 1 : 0).compareTo(b.isSingle ? 1 : 0);
      return r != 0 ? r : a.title.compareTo(b.title);
    });
  return showDialog<NovelSeries>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text('把$what加入哪一套？'),
      contentPadding: const EdgeInsets.fromLTRB(0, 12, 0, 0),
      content: SizedBox(
        width: 460,
        height: 420,
        child: list.isEmpty
            ? const Center(child: Text('書櫃上沒有其他書'))
            : ListView.builder(
                itemCount: list.length,
                itemBuilder: (context, i) {
                  final t = list[i];
                  return ListTile(
                    autofocus: i == 0,
                    leading: SizedBox(
                      width: 36,
                      height: 50,
                      child: NovelCover(
                        path: NovelManager().seriesCoverPath(t),
                        title: t.title,
                      ),
                    ),
                    title: Text(t.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                    subtitle: Text(t.isSingle ? '單本（加入後變成一套）' : '${t.books.length} 本'),
                    onTap: () => Navigator.pop(context, t),
                  );
                },
              ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
      ],
    ),
  );
}

/// 長按選單的位置（桌面版跳出的地方）：畫面正中間。
Offset _menuAnchor(BuildContext context) {
  final size = MediaQuery.sizeOf(context);
  return Offset(size.width / 2 - 121, size.height / 2);
}

/// 刪除一本小說前再確認一次（每個刪除的地方都用這個）。
Future<bool> confirmDeleteNovel(BuildContext context, String title) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text('刪除「$title」？'),
      content: const Text('會刪掉 App 裡的檔案和閱讀進度，原本匯入的檔案不受影響。'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
        FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('刪除')),
      ],
    ),
  );
  return ok == true;
}

/// 一本小說的長按選單（首頁歷史等）：繼續讀、詳情、刪除；[extra] 是那個地方多的選項（例如隱藏）。
Future<void> showNovelMenu(BuildContext context, Novel b,
    {List<MenuEntry> extra = const []}) async {
  String? picked;
  await showMenuX(
    context,
    _menuAnchor(context),
    [
      MenuEntry(
        action: MenuAction.read,
        role: MenuEntryRole.primary,
        icon: Icons.menu_book_outlined,
        text: b.hasProgress ? '繼續讀' : '開始讀',
        subtitle: _progressText(b),
        onClick: () => picked = 'read',
      ),
      MenuEntry(
        action: MenuAction.details,
        icon: Icons.chrome_reader_mode_outlined,
        text: '詳情',
        onClick: () => picked = 'open',
      ),
      ...extra,
      MenuEntry(
        action: MenuAction.remove,
        destructive: true,
        icon: Icons.delete_outline,
        text: '刪除這本',
        onClick: () => picked = 'delete',
      ),
    ],
    title: b.title,
    subtitle: '小說 · ${_progressText(b)}',
  );
  final action = picked;
  if (action == null || !context.mounted) return;
  if (action == 'read') {
    await readNovel(b);
  } else if (action == 'open') {
    await openNovel(context, b);
  } else if (action == 'delete') {
    if (await confirmDeleteNovel(context, b.title)) {
      await NovelManager().deleteBook(b);
    }
  }
}

/// 套書（或單本）的長按選單：和漫畫一樣的底部選單，主按鈕是繼續讀。
Future<void> showSeriesMenu(BuildContext context, NovelSeries s) async {
  String? picked;
  final last = s.lastRead ?? s.books.first;
  final hidden = DualScreenShelf.isNovelHidden(s.id);
  await showMenuX(
    context,
    _menuAnchor(context),
    [
      MenuEntry(
        action: MenuAction.read,
        role: MenuEntryRole.primary,
        icon: Icons.menu_book_outlined,
        text: last.hasProgress ? '繼續讀' : '開始讀',
        subtitle: s.isSingle ? _progressText(last) : last.title,
        onClick: () => picked = 'read',
      ),
      MenuEntry(
        action: MenuAction.details,
        icon: Icons.chrome_reader_mode_outlined,
        text: s.isSingle ? '詳情' : '打開套書',
        onClick: () => picked = 'open',
      ),
      if (!s.isSingle) ...[
        for (final m in SeriesCoverMode.values)
          MenuEntry(
            group: MenuGroup.organize,
            icon: s.coverMode == m ? Icons.radio_button_checked : Icons.radio_button_off,
            isSelected: s.coverMode == m,
            text: '封面：${m.label}${m == SeriesCoverMode.custom ? '…' : ''}',
            onClick: () => picked = 'cover:${m.name}',
          ),
        MenuEntry(
          group: MenuGroup.organize,
          icon: Icons.edit_outlined,
          text: '重新命名',
          onClick: () => picked = 'rename',
        ),
      ],
      MenuEntry(
        group: MenuGroup.organize,
        icon: hidden ? Icons.visibility_outlined : Icons.visibility_off_outlined,
        text: hidden ? '取消隱藏' : '隱藏（下方螢幕書架不顯示）',
        onClick: () => DualScreenShelf.setNovelHidden(s.id, !hidden),
      ),
      MenuEntry(
        group: MenuGroup.organize,
        icon: Icons.library_add_outlined,
        text: s.isSingle ? '加入其他套書…' : '整套併入其他套書…',
        onClick: () => picked = 'move',
      ),
      MenuEntry(
        action: MenuAction.remove,
        destructive: true,
        icon: Icons.delete_outline,
        text: s.isSingle ? '刪除這本' : '刪除整套',
        onClick: () => picked = 'delete',
      ),
    ],
    title: s.title,
    subtitle: s.isSingle ? '小說 · ${_progressText(last)}' : '小說套書 · ${s.books.length} 本',
  );
  final action = picked;
  if (action == null || !context.mounted) return;
  if (action == 'read') {
    await readNovel(last);
    return;
  }
  if (action == 'open') {
    if (s.isSingle) {
      await openNovel(context, s.books.first);
    } else {
      await context.to(() => NovelSeriesPage(seriesId: s.id));
    }
    return;
  }
  if (action.startsWith('cover:')) {
    final mode = SeriesCoverMode.fromName(action.substring(6));
    if (mode == SeriesCoverMode.custom) {
      final f = await selectFile(ext: ['jpg', 'jpeg', 'png', 'webp']);
      if (f == null) return;
      final bytes = await File(f.path).readAsBytes();
      await NovelManager().setSeriesCover(s, mode,
          image: bytes, ext: f.path.split('.').last.toLowerCase());
    } else {
      await NovelManager().setSeriesCover(s, mode);
    }
  } else if (action == 'rename') {
    final controller = TextEditingController(text: s.title);
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('重新命名'),
        content: TextField(controller: controller, autofocus: true),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: const Text('確定'),
          ),
        ],
      ),
    );
    if (name != null && name.isNotEmpty) NovelManager().renameSeries(s, name);
  } else if (action == 'move') {
    final target = await pickSeries(context,
        exclude: s.id, what: s.isSingle ? '「${s.title}」' : '這 ${s.books.length} 本');
    if (target == null || !context.mounted) return;
    NovelManager().moveBooks(s.books, target.id);
    showToast(message: '已加入「${target.title}」', context: context);
  } else if (action == 'delete') {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(s.isSingle ? '刪除這本？' : '刪除整套 ${s.books.length} 本？'),
        content: const Text('會刪掉 App 裡的檔案和閱讀進度，原本匯入的檔案不受影響。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('刪除')),
        ],
      ),
    );
    if (ok == true) await NovelManager().deleteSeries(s);
  }
}

/// 一個封面格子（書櫃、套書頁共用）。[stacked] 為 true 時畫成一疊書。
class NovelCoverTile extends StatelessWidget {
  const NovelCoverTile({
    super.key,
    required this.coverPath,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.onLongPress,
    this.heroTag,
    this.stacked = false,
    this.progress,
    this.autofocus = false,
  });

  final String? coverPath;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final Object? heroTag;
  final bool stacked;
  final double? progress;
  final bool autofocus;

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;
    Widget cover = NovelCover(path: coverPath, title: title);
    if (heroTag != null) cover = Hero(tag: heroTag!, child: cover);
    return InkWell(
      autofocus: autofocus,
      borderRadius: BorderRadius.circular(10),
      onTap: onTap,
      onLongPress: onLongPress,
      child: Padding(
        padding: const EdgeInsets.all(2),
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
                        offset: const Offset(7, -6),
                        child: _shadowCard(scheme.surfaceContainerHighest),
                      ),
                    ),
                    Positioned.fill(
                      child: Transform.translate(
                        offset: const Offset(3.5, -3),
                        child: _shadowCard(scheme.surfaceContainerHigh),
                      ),
                    ),
                  ],
                  Positioned.fill(child: cover),
                  if (progress != null && progress! > 0)
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      child: ClipRRect(
                        borderRadius: const BorderRadius.vertical(bottom: Radius.circular(8)),
                        child: LinearProgressIndicator(
                          value: progress!.clamp(0.0, 1.0),
                          minHeight: 3,
                          backgroundColor: Colors.black26,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 6),
            Text(title, maxLines: 2, overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 13, height: 1.25)),
            Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, color: scheme.outline)),
          ],
        ),
      ),
    );
  }

  Widget _shadowCard(Color color) => DecoratedBox(
        decoration: BoxDecoration(
          color: color,
          borderRadius: BorderRadius.circular(8),
          boxShadow: const [BoxShadow(color: Colors.black26, blurRadius: 3)],
        ),
      );
}

/// 封面圖；沒有封面時畫書名。
/// 首頁等「漫畫、小說混在一起」的地方：小說封面右上角的小標（和漫畫套書標記同一個位置、樣式），
/// 圖示用小說的顏色（主題色）；套書用疊起來的書圖示。
class NovelKindBadge extends StatelessWidget {
  const NovelKindBadge({super.key, required this.child, this.series = false});

  final Widget child;
  final bool series;

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        child,
        Positioned(
          right: 3,
          top: 3,
          child: Container(
            padding: const EdgeInsets.all(3),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.55),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Icon(
              series ? Icons.library_books_outlined : Icons.menu_book_outlined,
              size: 12,
              color: Theme.of(context).colorScheme.primary,
            ),
          ),
        ),
      ],
    );
  }
}

class NovelCover extends StatelessWidget {
  const NovelCover({super.key, required this.path, required this.title});

  final String? path;
  final String title;

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;
    final fallback = Container(
      color: scheme.secondaryContainer,
      alignment: Alignment.center,
      padding: const EdgeInsets.all(10),
      child: Text(
        title,
        maxLines: 6,
        overflow: TextOverflow.ellipsis,
        textAlign: TextAlign.center,
        style: TextStyle(color: scheme.onSecondaryContainer, fontSize: 13),
      ),
    );
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: DecoratedBox(
        decoration: const BoxDecoration(
          boxShadow: [BoxShadow(color: Colors.black26, blurRadius: 4, offset: Offset(0, 2))],
        ),
        child: path == null
            ? fallback
            : Image.file(
                File(path!),
                fit: BoxFit.cover,
                cacheWidth: 360,
                gaplessPlayback: true,
                errorBuilder: (_, __, ___) => fallback,
              ),
      ),
    );
  }
}

/// 第二層：一套書裡的每一本。
class NovelSeriesPage extends StatefulWidget {
  const NovelSeriesPage({super.key, required this.seriesId});

  final String seriesId;

  @override
  State<NovelSeriesPage> createState() => _NovelSeriesPageState();
}

class _NovelSeriesPageState extends State<NovelSeriesPage>
    with SingleTickerProviderStateMixin {
  NovelSeries? _series;
  late final _stagger = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 360),
  );

  @override
  void initState() {
    super.initState();
    _series = NovelManager().findSeries(widget.seriesId);
    NovelManager().addListener(_reload);
    // 書一本一本出現（系統開了「移除動畫」就直接全部顯示）
    if (WidgetsBinding
        .instance.platformDispatcher.accessibilityFeatures.disableAnimations) {
      _stagger.value = 1;
    } else {
      _stagger.forward();
    }
  }

  @override
  void dispose() {
    NovelManager().removeListener(_reload);
    _stagger.dispose();
    super.dispose();
  }

  void _reload() {
    if (!mounted) return;
    final s = NovelManager().findSeries(widget.seriesId);
    if (s == null) {
      Navigator.of(context).maybePop();
      return;
    }
    setState(() => _series = s);
  }

  Future<void> _bookMenu(Novel b) async {
    final s = _series!;
    String? picked;
    await showMenuX(
      context,
      _menuAnchor(context),
      [
        MenuEntry(
          action: MenuAction.read,
          role: MenuEntryRole.primary,
          icon: Icons.menu_book_outlined,
          text: b.hasProgress ? '繼續讀' : '開始讀',
          subtitle: _progressText(b),
          onClick: () => picked = 'read',
        ),
        MenuEntry(
          action: MenuAction.details,
          icon: Icons.chrome_reader_mode_outlined,
          text: '詳情',
          onClick: () => picked = 'open',
        ),
        if (b.cover != null)
          MenuEntry(
            group: MenuGroup.organize,
            icon: Icons.image_outlined,
            text: '用這本的封面當套書封面',
            onClick: () => picked = 'cover',
          ),
        MenuEntry(
          group: MenuGroup.organize,
          icon: Icons.drive_file_move_outline,
          text: '移到其他套書…',
          onClick: () => picked = 'move',
        ),
        if (!s.isSingle)
          MenuEntry(
            group: MenuGroup.organize,
            icon: Icons.logout,
            text: '移出這套（變成單獨一本）',
            onClick: () => picked = 'out',
          ),
        MenuEntry(
          action: MenuAction.remove,
          destructive: true,
          icon: Icons.delete_outline,
          text: '刪除這本',
          onClick: () => picked = 'delete',
        ),
      ],
      title: b.title,
      subtitle: '小說 · ${_progressText(b)}',
    );
    final action = picked;
    if (action == null || !mounted) return;
    if (action == 'read') {
      await readNovel(b);
      return;
    }
    if (action == 'open') {
      await openNovel(context, b);
      return;
    }
    if (action == 'delete') {
      if (await confirmDeleteNovel(context, b.title) && mounted) {
        await NovelManager().deleteBook(b);
      }
      return;
    }
    if (action == 'move') {
      final target = await pickSeries(context, exclude: s.id, what: '「${b.title}」');
      if (target == null || !mounted) return;
      NovelManager().moveBooks([b], target.id);
      showToast(message: '已移到「${target.title}」', context: context);
    } else if (action == 'out') {
      NovelManager().moveBookOut(b);
      showToast(message: '已移出「${s.title}」', context: context);
    } else if (action == 'cover') {
      final path = NovelManager().coverPathOf(b);
      if (path == null) return;
      final bytes = await File(path).readAsBytes();
      await NovelManager().setSeriesCover(s, SeriesCoverMode.custom,
          image: bytes, ext: path.split('.').last);
    }

  }

  @override
  Widget build(BuildContext context) {
    final s = _series;
    if (s == null) return const Scaffold();
    final last = s.lastRead;
    return Scaffold(
      appBar: AppBar(
        title: Text(s.title),
        actions: [
          IconButton(
            tooltip: '套書設定',
            icon: const Icon(Icons.more_vert),
            onPressed: () => showSeriesMenu(context, s),
          ),
        ],
      ),
      body: CustomScrollView(
        slivers: [
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  SizedBox(
                    width: 96,
                    height: 136,
                    child: Hero(
                      tag: 'novel-series-${s.id}',
                      child: NovelCover(
                        path: NovelManager().seriesCoverPath(s),
                        title: s.title,
                      ),
                    ),
                  ),
                  const SizedBox(width: 16),
                  Expanded(
                    child: FadeTransition(
                      opacity: CurvedAnimation(
                        parent: _stagger,
                        curve: const Interval(0, 0.3),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(s.title,
                              style: Theme.of(context).textTheme.titleMedium,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis),
                          const SizedBox(height: 4),
                          Text('${s.books.length} 本',
                              style: TextStyle(color: context.colorScheme.outline)),
                          if (last != null) ...[
                            const SizedBox(height: 8),
                            FilledButton.tonalIcon(
                              autofocus: true,
                              onPressed: () => readNovel(last),
                              icon: const Icon(Icons.play_arrow),
                              label: Text('繼續讀：${last.title}',
                                  maxLines: 1, overflow: TextOverflow.ellipsis),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
            sliver: SliverGrid.builder(
              // 和書架同樣大小的格子
              gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                maxCrossAxisExtent: _maxExtent,
                mainAxisSpacing: _mainGap,
                crossAxisSpacing: _crossGap,
                childAspectRatio: _aspect,
              ),
              itemCount: s.books.length,
              itemBuilder: (context, i) {
                final b = s.books[i];
                // 一本接一本出現：從下面浮上來
                final start = (i * 0.05).clamp(0.0, 0.4);
                final anim = CurvedAnimation(
                  parent: _stagger,
                  curve: Interval(start, (start + 0.6).clamp(0.0, 1.0),
                      curve: Curves.easeOutCubic),
                );
                return AnimatedBuilder(
                  animation: anim,
                  builder: (context, child) => Opacity(
                    opacity: anim.value,
                    child: Transform.translate(
                      offset: Offset(0, 24 * (1 - anim.value)),
                      child: Transform.scale(scale: 0.95 + 0.05 * anim.value, child: child),
                    ),
                  ),
                  child: NovelCoverTile(
                    coverPath: NovelManager().coverPathOf(b),
                    title: b.title,
                    subtitle: _progressText(b),
                    progress: b.percent,
                    autofocus: last == null && i == 0,
                    onTap: () => openNovel(context, b),
                    onLongPress: () => _bookMenu(b),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
