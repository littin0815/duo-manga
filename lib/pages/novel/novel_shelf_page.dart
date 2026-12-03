import 'dart:async';

import 'package:flutter/material.dart';
import 'package:venera/components/components.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/novel/novel_manager.dart';
import 'package:venera/novel/novel_models.dart';
import 'package:venera/pages/novel/novel_detail_page.dart';
import 'package:venera/pages/novel/novel_reader_page.dart';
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
Future<int?> importNovels(BuildContext context, {Directory? dir, File? file}) async {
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
        ? await NovelManager().importDirectory(dir, onProgress: progress)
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
    super.dispose();
  }

  void _reload() {
    if (!mounted) return;
    setState(() {
      _series = NovelManager().allSeries();
      _loading = false;
    });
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
    try {
      await importNovels(context, dir: dir, file: file);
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
                  padding: const EdgeInsets.all(16),
                  gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                    maxCrossAxisExtent: 150,
                    mainAxisSpacing: 16,
                    crossAxisSpacing: 14,
                    childAspectRatio: 0.56,
                  ),
                  itemCount: _series.length,
                  itemBuilder: (context, i) {
                    final s = _series[i];
                    return NovelCoverTile(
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
                      onLongPress: () => showSeriesMenu(context, s),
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

/// 套書的長按選單：封面、改名、刪除。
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
              leading: const Icon(Icons.delete_outline),
              title: const Text('刪除這本'),
              onTap: () => Navigator.pop(context, 'delete'),
            ),
          ],
        ),
      ),
    );
    if (action == 'cover') {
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
