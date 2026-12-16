import 'package:flutter/material.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/novel/novel_manager.dart';
import 'package:venera/novel/novel_models.dart';
import 'package:venera/pages/novel/novel_reader_page.dart';
import 'package:venera/pages/novel/novel_shelf_page.dart';
import 'package:venera/utils/io.dart';

/// 小說的介紹頁：封面、書名、進度，和漫畫一樣有「開始／繼續」，下面是目錄。
class NovelDetailPage extends StatefulWidget {
  const NovelDetailPage({super.key, required this.book});

  final Novel book;

  @override
  State<NovelDetailPage> createState() => _NovelDetailPageState();
}

class _NovelDetailPageState extends State<NovelDetailPage> {
  late Novel book = widget.book;

  /// 網路小說用的書源名稱。
  String? _sourceName;

  @override
  void initState() {
    super.initState();
    NovelManager().addListener(_reload);
    if (book.format == NovelFormat.online) {
      NovelManager().onlineMeta(book).then((m) {
        if (mounted) setState(() => _sourceName = m['sourceName']?.toString());
      }, onError: (_) {});
    }
  }

  @override
  void dispose() {
    NovelManager().removeListener(_reload);
    super.dispose();
  }

  void _reload() {
    if (!mounted) return;
    final b = NovelManager().findBook(book.id);
    if (b == null) {
      Navigator.of(context).maybePop();
      return;
    }
    setState(() => book = b);
  }

  /// 開閱讀器；[section] 是從哪一段的開頭讀，null 是接著上次。
  Future<void> _read([int? section]) async {
    await App.rootContext.to(
      () => NovelReaderPage(book: book, startSection: section),
    );
    _reload();
  }

  /// 右上「⋮」：這一本的選單（換這本書的封面、刪除這本）。
  Future<void> _bookMenu() async {
    final custom = NovelManager().hasCustomCover(book);
    final action = await showModalBottomSheet<String>(
      context: context,
      // 橫屏時預設最高只有半個螢幕多，選項會被切掉
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(title: Text(book.title, maxLines: 2, overflow: TextOverflow.ellipsis)),
            const Divider(height: 1),
            ListTile(
              autofocus: true,
              leading: const Icon(Icons.image_outlined),
              title: const Text('封面：選擇圖片…'),
              onTap: () => Navigator.pop(context, 'pick'),
            ),
            if (custom)
              ListTile(
                leading: const Icon(Icons.restore),
                title: const Text('封面：恢復原本的封面'),
                onTap: () => Navigator.pop(context, 'reset'),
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
    if (action == 'delete') {
      if (!mounted) return;
      final ok = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('刪除這本？'),
          content: const Text('會刪掉 App 裡的檔案和閱讀進度，原本匯入的檔案不受影響。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('刪除')),
          ],
        ),
      );
      if (ok == true) await NovelManager().deleteBook(book);
      return;
    }
    if (action == 'pick') {
      final f = await selectFile(ext: ['jpg', 'jpeg', 'png', 'webp']);
      if (f == null) return;
      final bytes = await File(f.path).readAsBytes();
      var ext = f.path.split('.').last.toLowerCase();
      if (ext == 'jpeg') ext = 'jpg';
      await NovelManager().setBookCover(book, bytes, ext: ext);
    } else if (action == 'reset') {
      await NovelManager().setBookCover(book, null);
    }
  }

  /// 目前讀到的那一章在目錄裡的位置。
  int? get _currentToc {
    if (!book.hasProgress || book.toc.isEmpty) return null;
    int? best;
    for (var i = 0; i < book.toc.length; i++) {
      if (book.toc[i].section <= book.section) best = i;
    }
    return best;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;
    final series = NovelManager().findSeries(book.seriesId);
    final current = _currentToc;
    final percent = (book.percent * 100).round();
    final header = Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 120,
            height: 170,
            child: NovelCover(path: NovelManager().coverPathOf(book), title: book.title),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SelectableText(book.title, style: Theme.of(context).textTheme.titleLarge),
                if (book.author.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(book.author, style: TextStyle(color: scheme.primary)),
                ],
                if (series != null && !series.isSingle) ...[
                  const SizedBox(height: 4),
                  Text('${series.title}（共 ${series.books.length} 本）',
                      style: TextStyle(color: scheme.outline, fontSize: 13)),
                ],
                const SizedBox(height: 4),
                Text(
                  [
                    switch (book.format) {
                      NovelFormat.epub => NovelManager.isLinked(book) ? 'EPUB（讀原本的檔案，未複製）' : 'EPUB',
                      NovelFormat.online => _sourceName == null ? '網路書源' : '書源：$_sourceName',
                      NovelFormat.txt => 'TXT',
                    },
                    '${book.toc.isEmpty ? book.sections.length : book.toc.length} 章',
                    if (book.year != null) '${book.year}',
                  ].join(' · '),
                  style: TextStyle(color: scheme.outline, fontSize: 13),
                ),
                const SizedBox(height: 12),
                if (book.hasProgress) ...[
                  Text(
                    current != null
                        ? '讀到：${book.toc[current].title}（$percent%）'
                        : '讀到 $percent%',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13),
                  ),
                  const SizedBox(height: 4),
                  LinearProgressIndicator(
                    value: book.percent.clamp(0.0, 1.0),
                    borderRadius: BorderRadius.circular(2),
                  ),
                  const SizedBox(height: 12),
                ],
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    if (book.hasProgress) ...[
                      FilledButton.icon(
                        autofocus: true,
                        onPressed: () => _read(),
                        icon: const Icon(Icons.play_arrow),
                        label: const Text('繼續'),
                      ),
                      OutlinedButton.icon(
                        onPressed: () => _read(0),
                        icon: const Icon(Icons.restart_alt),
                        label: const Text('從頭開始'),
                      ),
                    ] else
                      FilledButton.icon(
                        autofocus: true,
                        onPressed: () => _read(0),
                        icon: const Icon(Icons.auto_stories_outlined),
                        label: const Text('開始'),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );

    // 目錄：沒有目錄的書用段落編號
    final entries = book.toc.isNotEmpty
        ? book.toc
        : [
            for (var i = 0; i < book.sections.length; i++)
              NovelTocEntry('第 ${i + 1} 段', i),
          ];

    return Scaffold(
      appBar: AppBar(
        title: Text(book.title, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            tooltip: '更多',
            icon: const Icon(Icons.more_vert),
            onPressed: _bookMenu,
          ),
        ],
      ),
      body: CustomScrollView(
        slivers: [
          SliverToBoxAdapter(child: header),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: Text('目錄', style: Theme.of(context).textTheme.titleMedium),
            ),
          ),
          SliverList.builder(
            itemCount: entries.length,
            itemBuilder: (context, i) {
              final e = entries[i];
              final selected = book.toc.isNotEmpty
                  ? i == current
                  : book.hasProgress && e.section == book.section;
              return ListTile(
                dense: true,
                selected: selected,
                contentPadding: EdgeInsets.only(left: 16.0 + e.depth * 16, right: 16),
                title: Text(e.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                trailing: selected ? const Icon(Icons.bookmark, size: 18) : null,
                onTap: () => _read(e.section),
              );
            },
          ),
          const SliverToBoxAdapter(child: SizedBox(height: 24)),
        ],
      ),
    );
  }
}
