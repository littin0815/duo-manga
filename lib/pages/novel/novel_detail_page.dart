import 'package:flutter/material.dart';
import 'package:venera/components/components.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/dual_screen_shelf.dart';
import 'package:venera/novel/novel_manager.dart';
import 'package:venera/novel/novel_models.dart';
import 'package:venera/pages/novel/novel_reader_page.dart';
import 'package:venera/pages/novel/novel_search_page.dart';
import 'package:venera/pages/novel/novel_shelf_page.dart';
import 'package:venera/utils/io.dart';

/// 小說的介紹頁（書架上的書都用這一頁），版面照漫畫的詳情頁：
/// 封面和資訊、開始／繼續、一排小按鈕、簡介、同一套的其他本、目錄。
class NovelDetailPage extends StatefulWidget {
  const NovelDetailPage({super.key, required this.book});

  final Novel book;

  @override
  State<NovelDetailPage> createState() => _NovelDetailPageState();
}

class _NovelDetailPageState extends State<NovelDetailPage> {
  late Novel book = widget.book;

  /// 網路小說的書源資訊（source.json）。
  Map<String, dynamic>? _meta;

  bool _updating = false;

  bool get _online => book.format == NovelFormat.online;

  @override
  void initState() {
    super.initState();
    NovelManager().addListener(_reload);
    DualScreenShelf.hiddenChanges.addListener(_reload);
    if (_online) {
      NovelManager().onlineMeta(book).then((m) {
        if (mounted) setState(() => _meta = m);
      }, onError: (_) {});
    }
  }

  @override
  void dispose() {
    NovelManager().removeListener(_reload);
    DualScreenShelf.hiddenChanges.removeListener(_reload);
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

  Future<void> _updateToc() async {
    setState(() => _updating = true);
    try {
      final added = await NovelManager().updateOnlineToc(book);
      if (mounted) {
        context.showMessage(
          message: added > 0 ? '多了 $added 章' : '目錄已是最新',
        );
      }
    } catch (e) {
      if (mounted) context.showMessage(message: '更新失敗：${_shortError(e)}');
    } finally {
      if (mounted) setState(() => _updating = false);
    }
  }

  /// 錯誤訊息只留第一行（網路錯誤常常一大串）。
  static String _shortError(Object e) {
    final line = e.toString().trim().split('\n').first;
    if (e.toString().contains('dns error') || e.toString().contains('Connection error')) {
      return '連不上網站，請檢查網路';
    }
    return line.length > 80 ? '${line.substring(0, 80)}…' : line;
  }

  void _share() {
    final url = _meta?['bookUrl']?.toString() ?? '';
    Share.shareText([
      book.title,
      if (book.author.isNotEmpty) book.author,
      if (url.isNotEmpty) url,
    ].join('\n'));
  }

  /// 右上「⋮」：這一本的選單（換這本書的封面、刪除這本）。
  Future<void> _bookMenu() async {
    final custom = NovelManager().hasCustomCover(book);
    String? picked;
    await showMenuX(
      context,
      Offset(MediaQuery.sizeOf(context).width - 260, 80),
      [
        MenuEntry(
          group: MenuGroup.organize,
          icon: Icons.image_outlined,
          text: '封面：選擇圖片…',
          onClick: () => picked = 'pick',
        ),
        if (custom)
          MenuEntry(
            group: MenuGroup.organize,
            icon: Icons.restore,
            text: '封面：恢復原本的封面',
            onClick: () => picked = 'reset',
          ),
        if (book.hasProgress)
          MenuEntry(
            group: MenuGroup.organize,
            icon: Icons.history_toggle_off,
            text: '刪除閱讀紀錄（進度歸零）',
            onClick: () => picked = 'forget',
          ),
        MenuEntry(
          action: MenuAction.remove,
          destructive: true,
          icon: Icons.delete_outline,
          text: '刪除這本',
          onClick: () => picked = 'delete',
        ),
      ],
      title: book.title,
      subtitle: '小說',
    );
    final action = picked;
    if (action == 'delete') {
      if (!mounted) return;
      if (await confirmDeleteNovel(context, book.title)) {
        await NovelManager().deleteBook(book);
      }
      return;
    }
    if (action == 'forget') {
      NovelManager().forgetRead(book);
    } else if (action == 'pick') {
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
    final hidden = DualScreenShelf.isNovelHidden(book.seriesId);
    final sourceName = _meta?['sourceName']?.toString();
    final intro = (_meta?['intro']?.toString() ?? '').trim();
    final others = series == null || series.isSingle
        ? const <Novel>[]
        : series.books.where((b) => b.id != book.id).toList();

    final header = Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 120,
            height: 170,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: NovelCover(
                  path: NovelManager().coverPathOf(book), title: book.title),
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SelectableText(book.title,
                    style: Theme.of(context).textTheme.titleLarge),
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
                      NovelFormat.epub => NovelManager.isLinked(book)
                          ? 'EPUB（讀原本的檔案，未複製）'
                          : 'EPUB',
                      NovelFormat.online =>
                        sourceName == null ? '網路書源' : '書源：$sourceName',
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

    final actions = Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          NovelActionButton(
            icon: Icons.bookmark_border_rounded,
            activeIcon: Icons.bookmark_rounded,
            isActive: true,
            text: book.format == NovelFormat.online ? '已收藏' : '在本機',
          ),
          NovelActionButton(
            icon: Icons.bookmark_add_outlined,
            activeIcon: Icons.bookmark_added_rounded,
            isActive: NovelManager().isReadLater(book.id),
            text: NovelManager().isReadLater(book.id) ? '在稍後閱讀' : '稍後閱讀',
            onPressed: () => NovelManager()
                .setReadLater(book.id, !NovelManager().isReadLater(book.id)),
          ),
          NovelActionButton(
            icon: Icons.visibility_outlined,
            activeIcon: Icons.visibility_off_outlined,
            isActive: hidden,
            text: hidden ? '已隱藏' : '隱藏',
            onPressed: () =>
                DualScreenShelf.setNovelHidden(book.seriesId, !hidden),
          ),
          if (_online) ...[
            NovelActionButton(
              icon: Icons.refresh_rounded,
              text: '更新目錄',
              isLoading: _updating,
              onPressed: _updateToc,
            ),
            NovelActionButton(
              icon: Icons.swap_horiz_rounded,
              text: '其他書源',
              onPressed: () =>
                  context.to(() => NovelSearchPage(keyword: book.title)),
            ),
          ],
          NovelActionButton(
            icon: Icons.share_outlined,
            text: '分享',
            onPressed: _share,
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
          SliverToBoxAdapter(child: actions),
          if (intro.isNotEmpty)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: Text(intro,
                    style: const TextStyle(fontSize: 14, height: 1.5)),
              ),
            ),
          if (others.isNotEmpty)
            SliverToBoxAdapter(
              child: NovelRelatedRow(
                title: '同一套的其他本',
                items: [
                  for (final b in others)
                    NovelRelatedItem(
                      title: b.title,
                      cover: NovelCover(
                          path: NovelManager().coverPathOf(b), title: b.title),
                      onTap: () => context.to(() => NovelDetailPage(book: b)),
                    ),
                ],
              ),
            ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child:
                  Text('目錄', style: Theme.of(context).textTheme.titleMedium),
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
                contentPadding:
                    EdgeInsets.only(left: 16.0 + e.depth * 16, right: 16),
                title: Text(e.title,
                    maxLines: 1, overflow: TextOverflow.ellipsis),
                trailing:
                    selected ? const Icon(Icons.bookmark, size: 18) : null,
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

/// 詳情頁的一排小按鈕（長相和漫畫詳情頁的一樣）。
class NovelActionButton extends StatelessWidget {
  const NovelActionButton({
    super.key,
    required this.icon,
    required this.text,
    this.onPressed,
    this.activeIcon,
    this.isActive = false,
    this.isLoading = false,
  });

  final IconData icon;
  final IconData? activeIcon;
  final bool isActive;
  final bool isLoading;
  final String text;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;
    final foreground = isActive ? scheme.primary : scheme.onSurfaceVariant;
    return Material(
      color: isActive ? scheme.primaryContainer : scheme.surfaceContainerLow,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        onTap: isLoading || onPressed == null ? null : onPressed,
        borderRadius: BorderRadius.circular(12),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (isLoading)
                  SizedBox(
                    width: 19,
                    height: 19,
                    child: CircularProgressIndicator(
                        strokeWidth: 1.8, color: foreground),
                  )
                else
                  Icon(isActive ? (activeIcon ?? icon) : icon,
                      size: 19, color: foreground),
                const SizedBox(width: 8),
                Text(
                  text,
                  style: TextStyle(
                    color: isActive
                        ? scheme.onPrimaryContainer
                        : scheme.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class NovelRelatedItem {
  const NovelRelatedItem(
      {required this.title, required this.cover, required this.onTap});

  final String title;
  final Widget cover;
  final VoidCallback onTap;
}

/// 詳情頁的「相關書籍」一排（橫向捲動）。
class NovelRelatedRow extends StatelessWidget {
  const NovelRelatedRow({
    super.key,
    required this.title,
    required this.items,
    this.trailing,
    this.emptyText,
  });

  final String title;
  final List<NovelRelatedItem> items;
  final Widget? trailing;
  final String? emptyText;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 8, 4),
          child: Row(
            children: [
              Expanded(
                  child: Text(title,
                      style: Theme.of(context).textTheme.titleMedium)),
              if (trailing != null) trailing!,
            ],
          ),
        ),
        if (items.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text(emptyText ?? '',
                style: TextStyle(
                    color: context.colorScheme.outline, fontSize: 13)),
          )
        else
          SizedBox(
            height: 196,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              itemCount: items.length,
              separatorBuilder: (_, __) => const SizedBox(width: 12),
              itemBuilder: (context, i) {
                final it = items[i];
                return InkWell(
                  borderRadius: BorderRadius.circular(6),
                  onTap: it.onTap,
                  child: SizedBox(
                    width: 96,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SizedBox(
                          width: 96,
                          height: 136,
                          child: ClipRRect(
                              borderRadius: BorderRadius.circular(6),
                              child: it.cover),
                        ),
                        const SizedBox(height: 4),
                        Text(it.title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style:
                                const TextStyle(fontSize: 12, height: 1.25)),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
      ],
    );
  }
}
