import 'dart:async';

import 'package:flutter/material.dart';
import 'package:venera/components/components.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/novel/source/book_source.dart';
import 'package:venera/novel/source/novel_source_manager.dart';
import 'package:venera/novel/source/web_book.dart';
import 'package:venera/pages/novel/novel_search_page.dart';
import 'package:venera/pages/novel/novel_source_page.dart';
import 'package:venera/pages/settings/settings_page.dart' show setNovelSourcePagesWidget;

/// 每個書源的分類只算一次（有的要跑 JS）。
final _kindsCache = <String, List<ExploreKind>>{};

/// 一個書源的「發現」類型（網址空的是分組標題）。
Future<List<ExploreKind>> loadNovelKinds(BookSource s) async {
  return _kindsCache[s.url] ??= await NovelSourceManager()
      .webBook(s)
      .exploreKinds()
      .timeout(const Duration(seconds: 30));
}

void forgetNovelKinds(BookSource s) => _kindsCache.remove(s.url);

/// 可以按類型瀏覽的小說書源。
List<BookSource> novelExploreSources() => [
      for (final s in NovelSourceManager().sources)
        if (s.enabled && s.canExplore) s,
    ];

/// 瀏覽頁／分類頁要顯示的書源分頁，照使用者排的順序（[settingsKey] 存書源網址）。
/// 還沒排過時是全部。
List<BookSource> novelTabSources(String settingsKey) {
  final all = novelExploreSources();
  final saved = appdata.settings[settingsKey];
  if (saved is! List) return all;
  final byUrl = {for (final s in all) s.url: s};
  return [
    for (final u in saved)
      if (byUrl[u] case final s?) s,
  ];
}

/// 分頁右邊清單按鈕的「管理」：選要哪些書源、拖曳排順序（和漫畫的一樣）。
void manageNovelTabs(String settingsKey, String title) {
  showPopUpWidget(
    App.rootContext,
    setNovelSourcePagesWidget(
      settingsIndex: settingsKey,
      title: title,
      pages: {for (final s in novelExploreSources()) s.url: s.name},
    ),
  );
}

/// 分頁全部被拿掉時的提示。
Widget novelNoTabs(BuildContext context, String settingsKey, String title) =>
    novelMessage(context, '沒有要顯示的書源', retry: () => manageNovelTabs(settingsKey, title),
        retryText: '管理');

String novelErrorText(Object e) {
  final m = e.toString();
  if (m.contains('SocketException') ||
      m.contains('timed out') ||
      m.contains('dns error') ||
      m.contains('Connection error') ||
      e is TimeoutException) {
    return '網站連不上或沒有回應';
  }
  return m.length > 150 ? '${m.substring(0, 150)}…' : m;
}

/// 小說書源的瀏覽頁，排法和漫畫的瀏覽頁一樣：上面每個書源一個分頁
/// （右邊的按鈕可以搜尋、跳到某個書源），下面是書的格子，右下角重新整理。
/// 每個書源顯示它的第一個類型；要挑類型到分類頁。
class NovelExplorePage extends StatefulWidget {
  const NovelExplorePage({super.key});

  @override
  State<NovelExplorePage> createState() => _NovelExplorePageState();
}

class _NovelExplorePageState extends State<NovelExplorePage>
    with TickerProviderStateMixin {
  bool _ready = false;
  List<BookSource> _sources = const [];
  TabController? _controller;
  final _tabKeys = <String, GlobalKey<_NovelSourceTabState>>{};

  bool _showFab = true;
  double _location = 0;

  static const _savedKey = 'novelExploreSource';
  static const _tabsKey = 'novelExplorePages';
  static const _tabsTitle = '小說瀏覽頁';

  @override
  void initState() {
    super.initState();
    appdata.settings.addListener(_onSettings);
    NovelSourceManager().ensureLoaded().then((_) => _load());
  }

  /// 管理分頁改了順序或選哪些：重新排分頁。
  void _onSettings() {
    if (!_ready) return;
    final urls = [for (final s in novelTabSources(_tabsKey)) s.url];
    if (urls.join('\n') != [for (final s in _sources) s.url].join('\n')) _load();
  }

  void _load() {
    if (!mounted) return;
    final sources = novelTabSources(_tabsKey);
    final saved = appdata.implicitData[_savedKey];
    final index = sources.indexWhere((s) => s.url == saved);
    final old = _controller;
    final controller = sources.isEmpty
        ? null
        : TabController(
            length: sources.length,
            vsync: this,
            initialIndex: index < 0 ? 0 : index,
          );
    controller?.addListener(() {
      if (controller.indexIsChanging) return;
      appdata.implicitData[_savedKey] = _sources[controller.index].url;
      appdata.writeImplicitData();
    });
    setState(() {
      _ready = true;
      _sources = sources;
      _controller = controller;
    });
    if (old != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
    }
  }

  @override
  void dispose() {
    appdata.settings.removeListener(_onSettings);
    _controller?.dispose();
    super.dispose();
  }

  void _refresh() {
    final c = _controller;
    if (c == null) return;
    _tabKeys[_sources[c.index].url]?.currentState?.refresh();
  }

  @override
  Widget build(BuildContext context) {
    if (!_ready) return const Center(child: CircularProgressIndicator());
    final controller = _controller;
    if (controller == null) {
      if (novelExploreSources().isEmpty) return NoNovelExploreSources(onBack: _load);
      return novelNoTabs(context, _tabsKey, _tabsTitle);
    }
    final items = [
      for (final s in _sources)
        TabPageSelectorItem(label: s.name, subtitle: s.group.isEmpty ? null : s.group, searchTerms: s.url),
    ];
    return Stack(
      children: [
        Positioned.fill(
          child: Column(
            children: [
              Material(
                child: AppTabBar(
                  key: PageStorageKey('novel-explore-${_sources.length}'),
                  controller: controller,
                  tabs: [for (final s in _sources) Tab(text: s.name, key: Key(s.url))],
                  trailing: TabPageSelectorButton(
                    controller: controller,
                    items: items,
                    onManage: () => manageNovelTabs(_tabsKey, _tabsTitle),
                    title: '選擇小說源',
                  ),
                ),
              ),
              Expanded(
                child: NotificationListener<ScrollNotification>(
                  // 往下捲藏起重新整理鈕，往上捲再出現（和漫畫的瀏覽頁一樣）
                  onNotification: (n) {
                    if (n.metrics.axis == Axis.horizontal) {
                      if (!_showFab) setState(() => _showFab = true);
                      return true;
                    }
                    final current = n.metrics.pixels;
                    if (current > _location && current != 0 && _showFab) {
                      setState(() => _showFab = false);
                    } else if ((current < _location - 50 || current == 0) && !_showFab) {
                      setState(() => _showFab = true);
                    }
                    if ((current > _location || current < _location - 50) && !n.metrics.outOfRange) {
                      _location = current;
                    }
                    return false;
                  },
                  child: TabBarView(
                    controller: controller,
                    children: [
                      for (final s in _sources)
                        _NovelSourceTab(
                          key: _tabKeys.putIfAbsent(s.url, () => GlobalKey()),
                          source: s,
                        ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
        Positioned(
          right: 16,
          bottom: 16,
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 150),
            transitionBuilder: (child, animation) => SlideTransition(
              position: Tween(begin: const Offset(0, 1), end: Offset.zero).animate(animation),
              child: child,
            ),
            child: _showFab
                ? FloatingActionButton(
                    key: const Key('novel-explore-fab'),
                    onPressed: _refresh,
                    tooltip: '重新整理',
                    elevation: 1,
                    hoverElevation: 2,
                    backgroundColor: context.colorScheme.surfaceContainerHigh,
                    foregroundColor: context.colorScheme.onSurfaceVariant,
                    child: const Icon(Icons.refresh),
                  )
                : const SizedBox(),
          ),
        ),
      ],
    );
  }
}

/// 一個書源的分頁：它的第一個類型的書。
class _NovelSourceTab extends StatefulWidget {
  const _NovelSourceTab({super.key, required this.source});

  final BookSource source;

  @override
  State<_NovelSourceTab> createState() => _NovelSourceTabState();
}

class _NovelSourceTabState extends State<_NovelSourceTab>
    with AutomaticKeepAliveClientMixin {
  ExploreKind? _kind;
  bool _noKind = false;
  String? _error;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _kind = null;
      _noKind = false;
      _error = null;
    });
    try {
      final kinds = await loadNovelKinds(widget.source);
      if (!mounted) return;
      final k = kinds.where((k) => k.url.isNotEmpty).firstOrNull;
      setState(() {
        _kind = k;
        _noKind = k == null;
      });
    } catch (e) {
      if (mounted) setState(() => _error = novelErrorText(e));
    }
  }

  /// 右下角的重新整理：重新抓書單（讀類型失敗時連類型一起重抓）。
  void refresh() {
    if (_kind == null) {
      forgetNovelKinds(widget.source);
      _load();
    } else {
      setState(() => _generation++);
    }
  }

  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    if (_error != null) {
      return novelMessage(context, '讀取類型失敗：$_error', retry: refresh);
    }
    if (_noKind) return novelMessage(context, '這個書源沒有可以瀏覽的類型');
    final k = _kind;
    if (k == null) return const Center(child: CircularProgressIndicator());
    return NovelExploreList(
      key: ValueKey('${widget.source.url}|${k.url}|$_generation'),
      source: widget.source,
      kind: k,
      showTitle: true,
    );
  }
}

/// 置中的一段提示，可以有「重試」。
Widget novelMessage(BuildContext context, String text, {VoidCallback? retry, String retryText = '重試'}) => Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(text, textAlign: TextAlign.center, style: TextStyle(color: context.colorScheme.outline)),
            if (retry != null) ...[
              const SizedBox(height: 12),
              OutlinedButton(onPressed: retry, child: Text(retryText)),
            ],
          ],
        ),
      ),
    );

/// 沒有可以瀏覽的小說書源時的提示。
class NoNovelExploreSources extends StatelessWidget {
  const NoNovelExploreSources({super.key, this.onBack});

  final VoidCallback? onBack;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('沒有可以瀏覽的小說書源'),
            const SizedBox(height: 4),
            Text('要有「發現」設定的書源才能按類型瀏覽',
                style: TextStyle(color: context.colorScheme.outline, fontSize: 13)),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: () async {
                await context.to(() => const NovelSourcePage());
                onBack?.call();
              },
              icon: const Icon(Icons.source_outlined),
              label: const Text('小說書源'),
            ),
          ],
        ),
      ),
    );
  }
}

/// 一個類型的書（格子和漫畫一樣，跟著「詳細／簡略」顯示設定；往下捲自動載入下一頁）。
class NovelExploreList extends StatefulWidget {
  const NovelExploreList({super.key, required this.source, required this.kind, this.showTitle = false});

  final BookSource source;
  final ExploreKind kind;

  /// 最上面顯示類型名稱（瀏覽頁用，和漫畫瀏覽頁的段落標題一樣）。
  final bool showTitle;

  @override
  State<NovelExploreList> createState() => _NovelExploreListState();
}

class _NovelExploreListState extends State<NovelExploreList> {
  final _books = <SearchBook>[];
  final _seen = <String>{};
  int _page = 0;
  bool _loading = false;
  bool _end = false;
  String? _error;
  bool _disposed = false;
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    _loadMore();
  }

  @override
  void dispose() {
    _disposed = true;
    _scroll.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (_scroll.position.pixels > _scroll.position.maxScrollExtent - 600) _loadMore();
  }

  Future<void> _loadMore() async {
    if (_loading || _end || _error != null) return;
    setState(() => _loading = true);
    try {
      final list = await NovelSourceManager()
          .webBook(widget.source)
          .explore(widget.kind.url, page: _page + 1)
          .timeout(const Duration(seconds: 30));
      if (_disposed) return;
      var added = 0;
      for (final b in list) {
        if (_seen.add('${b.bookUrl}|${b.name}')) {
          _books.add(b);
          added++;
        }
      }
      setState(() {
        _page++;
        _loading = false;
        // 沒有新的書（沒有下一頁，或每一頁都一樣）就到底了
        if (added == 0) _end = true;
      });
      // 一頁太少填不滿畫面時繼續載
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _scroll.hasClients && _scroll.position.maxScrollExtent < 200) _loadMore();
      });
    } catch (e) {
      if (_disposed) return;
      setState(() {
        _loading = false;
        _error = novelErrorText(e);
      });
    }
  }

  void _retry() {
    setState(() => _error = null);
    _loadMore();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;
    if (_books.isEmpty) {
      if (_error != null) return novelMessage(context, '載入失敗：$_error', retry: _retry);
      if (_end) return novelMessage(context, '這個類型沒有書');
      return const Center(child: CircularProgressIndicator());
    }
    Widget footer;
    if (_error != null) {
      footer = ListTile(
        title: Text('載入失敗：$_error', style: TextStyle(color: scheme.error, fontSize: 13)),
        trailing: TextButton(onPressed: _retry, child: const Text('重試')),
      );
    } else if (_end) {
      footer = Padding(
        padding: const EdgeInsets.all(16),
        child: Center(child: Text('沒有更多了', style: TextStyle(color: scheme.outline, fontSize: 13))),
      );
    } else {
      footer = const Padding(
        padding: EdgeInsets.all(16),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    return CustomScrollView(
      controller: _scroll,
      slivers: [
        if (widget.showTitle)
          SliverToBoxAdapter(
            child: SizedBox(
              height: 56,
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  widget.kind.title,
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                ),
              ).paddingHorizontal(16),
            ),
          )
        else
          const SliverPadding(padding: EdgeInsets.only(top: 4)),
        SliverGrid(
          gridDelegate: SliverGridDelegateWithComics(),
          delegate: SliverChildBuilderDelegate(
            (context, i) => OnlineBookTile(
              book: _books[i],
              onTap: () => context.to(() => NovelOnlineBookPage(results: [_books[i]])),
            ),
            childCount: _books.length,
          ),
        ),
        SliverToBoxAdapter(child: footer),
        SliverPadding(padding: EdgeInsets.only(bottom: context.padding.bottom + 72)),
      ],
    );
  }
}

/// 網路書的格子：長相和漫畫格子一樣（詳細：左封面右文字；簡略：封面加書名）。
class OnlineBookTile extends StatelessWidget {
  const OnlineBookTile({super.key, required this.book, required this.onTap});

  final SearchBook book;
  final VoidCallback onTap;

  Widget _cover(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: context.colorScheme.secondaryContainer,
        borderRadius: BorderRadius.circular(8),
        boxShadow: [
          BoxShadow(
            color: context.colorScheme.outlineVariant,
            blurRadius: 1,
            offset: const Offset(0, 1),
          ),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: OnlineCover(url: book.coverUrl, referer: book.bookUrl),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;
    if (appdata.settings['comicDisplayMode'] == 'brief') {
      return InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: Column(
          children: [
            Expanded(child: SizedBox(width: double.infinity, child: _cover(context))),
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 4, 4, 0),
              child: Text(
                book.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w500),
              ),
            ),
          ],
        ).paddingHorizontal(6).paddingVertical(8),
      );
    }
    final kind = book.kind.replaceAll('\n', ' ').trim();
    final desc = book.intro.replaceAll('\n', ' ').trim();
    return LayoutBuilder(
      builder: (context, constraints) {
        final height = (constraints.maxHeight - 28).clamp(0.0, double.infinity);
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 8, 14, 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(width: height * 0.68, height: double.infinity, child: _cover(context)),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          book.name,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
                        ),
                        if (book.author.isNotEmpty)
                          Text(
                            book.author,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
                          ).paddingTop(2),
                        if (desc.isNotEmpty || kind.isNotEmpty)
                          Expanded(
                            child: Text(
                              desc.isNotEmpty ? desc : kind,
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 12, color: scheme.outline, height: 1.3),
                            ).paddingTop(4),
                          )
                        else
                          const Spacer(),
                        Text(
                          book.lastChapter.isNotEmpty ? '最新：${book.lastChapter}' : '小說',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, color: scheme.outline),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 分類頁點一個類型打開的書單頁。
class NovelKindBooksPage extends StatelessWidget {
  const NovelKindBooksPage({super.key, required this.source, required this.kind});

  final BookSource source;
  final ExploreKind kind;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text('${kind.title} · ${source.name}', maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
      body: NovelExploreList(source: source, kind: kind),
    );
  }
}
