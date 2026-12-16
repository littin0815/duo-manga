import 'dart:async';

import 'package:flutter/material.dart';
import 'package:venera/components/components.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/novel/novel_manager.dart';
import 'package:venera/novel/novel_models.dart';
import 'package:venera/pages/novel/novel_detail_page.dart';
import 'package:venera/pages/novel/novel_reader_page.dart';
import 'package:venera/pages/novel/novel_source_page.dart';
import 'package:venera/utils/io.dart';

/// 「本地」頁上方的「漫畫 / 小說」切換。
class LocalKindSwitch extends StatelessWidget {
  const LocalKindSwitch({super.key, required this.novel, required this.onChanged});

  final bool novel;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return SegmentedButton<bool>(
      showSelectedIcon: false,
      style: const ButtonStyle(visualDensity: VisualDensity.compact),
      segments: const [
        ButtonSegment(value: false, label: Text('漫畫')),
        ButtonSegment(value: true, label: Text('小說')),
      ],
      selected: {novel},
      onSelectionChanged: (s) => onChanged(s.first),
    );
  }
}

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

/// 小說書櫃：第一層是套書（只有一本的直接是那本書），點套書展開第二層。
class NovelShelfPage extends StatefulWidget {
  const NovelShelfPage({super.key, required this.onSwitchKind});

  final ValueChanged<bool> onSwitchKind;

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
    NovelManager().ensureInit().then((_) => _reload());
  }

  @override
  void dispose() {
    NovelManager().removeListener(_reload);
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

  static const _pad = 16.0;
  static const _maxExtent = 150.0;
  static const _mainGap = 16.0;
  static const _crossGap = 14.0;
  static const _aspect = 0.56;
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
    Navigator.of(context).push(PageRouteBuilder(
      transitionDuration: const Duration(milliseconds: 520),
      reverseTransitionDuration: const Duration(milliseconds: 420),
      pageBuilder: (context, a, b) => NovelSeriesPage(seriesId: s.id),
      transitionsBuilder: (context, animation, _, child) {
        final curved = CurvedAnimation(parent: animation, curve: Curves.easeOutCubic);
        return FadeTransition(
          opacity: Tween(begin: 0.0, end: 1.0).animate(
            CurvedAnimation(parent: animation, curve: const Interval(0, 0.6)),
          ),
          child: ScaleTransition(
            scale: Tween(begin: 0.96, end: 1.0).animate(curved),
            child: child,
          ),
        );
      },
    ));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          onPressed: () => context.pop(),
        ),
        title: LocalKindSwitch(novel: true, onChanged: widget.onSwitchKind),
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
                  itemBuilder: (context, i) {
                    final s = _series[i];
                    final dragging = _dragIndex == i;
                    // 長按不動：選單；長按拖曳：換位置（和漫畫書架一樣）
                    return GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onLongPressStart: (_) => setState(() {
                        _dragFrom = _dragIndex = i;
                        _dragMoved = false;
                      }),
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
                          opacity: _dragIndex != null && !dragging ? 0.75 : 1.0,
                          child: NovelCoverTile(
                            heroTag: 'novel-series-${s.id}',
                            coverPath: NovelManager().seriesCoverPath(s),
                            title: s.title,
                            subtitle: s.isSingle
                                ? _progressText(s.books.first)
                                : '${s.books.length} 本',
                            stacked: !s.isSingle,
                            progress: s.isSingle ? s.books.first.percent : null,
                            autofocus: i == 0,
                            onTap: () => _openSeries(s),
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

/// 套書的長按選單：封面、改名、加入其他套書、刪除。
Future<void> showSeriesMenu(BuildContext context, NovelSeries s) async {
  final action = await showModalBottomSheet<String>(
    context: context,
    // 橫屏時預設最高只有半個螢幕多，選項會被切掉
    isScrollControlled: true,
    builder: (context) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            title: Text(s.title, maxLines: 2, overflow: TextOverflow.ellipsis),
            subtitle: Text('${s.books.length} 本'),
          ),
          const Divider(height: 1),
          if (!s.isSingle) ...[
            for (final m in SeriesCoverMode.values)
              ListTile(
                autofocus: m == SeriesCoverMode.first,
                leading: Icon(
                  s.coverMode == m ? Icons.radio_button_checked : Icons.radio_button_off,
                ),
                title: Text('封面：${m.label}${m == SeriesCoverMode.custom ? '…' : ''}'),
                onTap: () => Navigator.pop(context, 'cover:${m.name}'),
              ),
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: const Text('重新命名'),
              onTap: () => Navigator.pop(context, 'rename'),
            ),
          ],
          ListTile(
            autofocus: s.isSingle,
            leading: const Icon(Icons.library_add_outlined),
            title: Text(s.isSingle ? '加入其他套書…' : '整套併入其他套書…'),
            onTap: () => Navigator.pop(context, 'move'),
          ),
          ListTile(
            leading: const Icon(Icons.delete_outline),
            title: Text(s.isSingle ? '刪除這本' : '刪除整套'),
            onTap: () => Navigator.pop(context, 'delete'),
          ),
        ],
      ),
    ),
  );
  if (action == null || !context.mounted) return;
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
    duration: const Duration(milliseconds: 900),
  );

  @override
  void initState() {
    super.initState();
    _series = NovelManager().findSeries(widget.seriesId);
    NovelManager().addListener(_reload);
    // 等封面飛到位置再讓書一本一本出現
    Future.delayed(const Duration(milliseconds: 220), () {
      if (mounted) _stagger.forward();
    });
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
    final action = await showModalBottomSheet<String>(
      context: context,
      // 橫屏時預設最高只有半個螢幕多，選項會被切掉
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(title: Text(b.title, maxLines: 2, overflow: TextOverflow.ellipsis)),
            const Divider(height: 1),
            if (b.cover != null)
              ListTile(
                autofocus: true,
                leading: const Icon(Icons.image_outlined),
                title: const Text('用這本的封面當套書封面'),
                onTap: () => Navigator.pop(context, 'cover'),
              ),
            ListTile(
              autofocus: b.cover == null,
              leading: const Icon(Icons.drive_file_move_outline),
              title: const Text('移到其他套書…'),
              onTap: () => Navigator.pop(context, 'move'),
            ),
            if (!s.isSingle)
              ListTile(
                leading: const Icon(Icons.logout),
                title: const Text('移出這套（變成單獨一本）'),
                onTap: () => Navigator.pop(context, 'out'),
              ),
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: const Text('刪除這本'),
              onTap: () => Navigator.pop(context, 'delete'),
            ),
          ],
        ),
      ),
    );
    if (!mounted) return;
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
    } else if (action == 'delete') {
      await NovelManager().deleteBook(b);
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
              gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                maxCrossAxisExtent: 130,
                mainAxisSpacing: 14,
                crossAxisSpacing: 12,
                childAspectRatio: 0.55,
              ),
              itemCount: s.books.length,
              itemBuilder: (context, i) {
                final b = s.books[i];
                // 一本接一本出現：從下面浮上來
                final start = (i * 0.04).clamp(0.0, 0.6);
                final anim = CurvedAnimation(
                  parent: _stagger,
                  curve: Interval(start, (start + 0.4).clamp(0.0, 1.0),
                      curve: Curves.easeOutCubic),
                );
                return AnimatedBuilder(
                  animation: anim,
                  builder: (context, child) => Opacity(
                    opacity: anim.value,
                    child: Transform.translate(
                      offset: Offset(0, 24 * (1 - anim.value)),
                      child: Transform.scale(scale: 0.92 + 0.08 * anim.value, child: child),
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
