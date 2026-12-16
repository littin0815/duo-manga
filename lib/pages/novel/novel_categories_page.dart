import 'package:flutter/material.dart';
import 'package:venera/components/components.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/novel/source/book_source.dart';
import 'package:venera/novel/source/novel_source_manager.dart';
import 'package:venera/novel/source/web_book.dart';
import 'package:venera/pages/novel/novel_explore_page.dart';

/// 分類頁的小說模式：每個可以瀏覽的小說書源一個分頁，裡面是它的類型，
/// 長相和漫畫書源的分類一樣；點類型打開那個類型的書單。
class NovelCategoriesView extends StatefulWidget {
  const NovelCategoriesView({super.key});

  @override
  State<NovelCategoriesView> createState() => _NovelCategoriesViewState();
}

class _NovelCategoriesViewState extends State<NovelCategoriesView>
    with TickerProviderStateMixin {
  bool _ready = false;
  List<BookSource> _sources = const [];
  TabController? _controller;

  static const _tabKey = 'novelCategoryTab';
  static const _tabsKey = 'novelCategoryPages';
  static const _tabsTitle = '小說分類頁';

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
    final saved = appdata.implicitData[_tabKey];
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
      appdata.implicitData[_tabKey] = _sources[controller.index].url;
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

  @override
  Widget build(BuildContext context) {
    if (!_ready) return const Center(child: CircularProgressIndicator());
    final controller = _controller;
    if (controller == null) {
      if (novelExploreSources().isEmpty) return NoNovelExploreSources(onBack: _load);
      return novelNoTabs(context, _tabsKey, _tabsTitle);
    }
    return Column(
      children: [
        AppTabBar(
          controller: controller,
          key: PageStorageKey('novel-categories-${_sources.length}'),
          tabs: [for (final s in _sources) Tab(text: s.name, key: Key(s.url))],
          // 和漫畫分類頁一樣：右邊的清單按鈕可以搜尋、跳到某個書源、管理分頁
          trailing: TabPageSelectorButton(
            controller: controller,
            items: [
              for (final s in _sources)
                TabPageSelectorItem(
                    label: s.name, subtitle: s.group.isEmpty ? null : s.group, searchTerms: s.url),
            ],
            onManage: () => manageNovelTabs(_tabsKey, _tabsTitle),
            title: '選擇小說源',
          ),
        ),
        Expanded(
          child: TabBarView(
            controller: controller,
            children: [for (final s in _sources) _NovelKindsTab(source: s)],
          ),
        ),
      ],
    );
  }
}

class _NovelKindsTab extends StatefulWidget {
  const _NovelKindsTab({required this.source});

  final BookSource source;

  @override
  State<_NovelKindsTab> createState() => _NovelKindsTabState();
}

class _NovelKindsTabState extends State<_NovelKindsTab>
    with AutomaticKeepAliveClientMixin {
  List<ExploreKind>? _kinds;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _kinds = null;
      _error = null;
    });
    try {
      final kinds = await loadNovelKinds(widget.source);
      if (mounted) setState(() => _kinds = kinds);
    } catch (e) {
      if (mounted) setState(() => _error = novelErrorText(e));
    }
  }

  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    if (_error != null) {
      return novelMessage(context, '讀取類型失敗：$_error', retry: () {
        forgetNovelKinds(widget.source);
        _load();
      });
    }
    final kinds = _kinds;
    if (kinds == null) return const Center(child: CircularProgressIndicator());
    if (kinds.every((k) => k.url.isEmpty)) {
      return novelMessage(context, '這個書源沒有可以瀏覽的類型');
    }
    // 依分組標題（網址空的項目）分段；沒有標題的第一段叫「類型」
    final groups = <(String, List<ExploreKind>)>[];
    for (final k in kinds) {
      if (k.url.isEmpty) {
        groups.add((k.title, []));
      } else {
        if (groups.isEmpty) groups.add(('類型', []));
        groups.last.$2.add(k);
      }
    }
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final g in groups)
            if (g.$2.isNotEmpty) ...[
              SizedBox(
                height: 56,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    g.$1,
                    style: Theme.of(context)
                        .textTheme
                        .titleMedium
                        ?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ).paddingHorizontal(16),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final k in g.$2)
                      _tag(context, k.title, () {
                        App.mainNavigatorKey!.currentContext!.to(
                          () => NovelKindBooksPage(source: widget.source, kind: k),
                        );
                      }),
                  ],
                ),
              ),
            ],
        ],
      ),
    );
  }

  /// 和漫畫分類一樣的按鈕。
  Widget _tag(BuildContext context, String label, VoidCallback onTap) {
    return Material(
      borderRadius: const BorderRadius.all(Radius.circular(8)),
      color: context.colorScheme.surfaceContainerHigh,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            child: Center(
              widthFactor: 1,
              child: Text(label, style: Theme.of(context).textTheme.bodyMedium),
            ),
          ),
        ),
      ),
    );
  }
}
