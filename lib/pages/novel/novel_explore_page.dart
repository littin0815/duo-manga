import 'dart:async';

import 'package:flutter/material.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/novel/source/book_source.dart';
import 'package:venera/novel/source/novel_source_manager.dart';
import 'package:venera/novel/source/web_book.dart';
import 'package:venera/pages/novel/novel_search_page.dart';
import 'package:venera/pages/novel/novel_source_page.dart';

/// 小說書源的「發現」：選書源 → 選類型 → 一頁頁的書單。
class NovelExplorePage extends StatefulWidget {
  const NovelExplorePage({super.key});

  @override
  State<NovelExplorePage> createState() => _NovelExplorePageState();
}

class _NovelExplorePageState extends State<NovelExplorePage> {
  /// 每個書源的分類只算一次（有的要跑 JS）。
  static final _kindsCache = <String, List<ExploreKind>>{};

  bool _ready = false;
  BookSource? _source;
  List<ExploreKind>? _kinds;
  String? _kindsError;
  ExploreKind? _kind;

  final _books = <SearchBook>[];
  final _seen = <String>{};
  int _page = 0;
  bool _loading = false;
  bool _end = false;
  String? _error;

  /// 換書源、換類型時加一，舊的請求回來就丟掉。
  int _token = 0;

  final _scroll = ScrollController();

  List<BookSource> get _sources => [
        for (final s in NovelSourceManager().sources)
          if (s.enabled && s.canExplore) s,
      ];

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    NovelSourceManager().ensureLoaded().then((_) {
      if (!mounted) return;
      final list = _sources;
      final saved = appdata.implicitData['novelExploreSource'];
      final s = list.where((e) => e.url == saved).firstOrNull ?? list.firstOrNull;
      setState(() => _ready = true);
      if (s != null) _selectSource(s);
    });
  }

  @override
  void dispose() {
    _token++;
    _scroll.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (_scroll.position.pixels > _scroll.position.maxScrollExtent - 600) _loadMore();
  }

  Future<void> _selectSource(BookSource s) async {
    final token = ++_token;
    appdata.implicitData['novelExploreSource'] = s.url;
    appdata.writeImplicitData();
    setState(() {
      _source = s;
      _kinds = null;
      _kindsError = null;
      _kind = null;
      _resetList();
    });
    try {
      final kinds = _kindsCache[s.url] ??= await NovelSourceManager()
          .webBook(s)
          .exploreKinds()
          .timeout(const Duration(seconds: 30));
      if (token != _token || !mounted) return;
      final savedKind = (appdata.implicitData['novelExploreKind'] as Map?)?[s.url];
      final withUrl = kinds.where((k) => k.url.isNotEmpty).toList();
      setState(() => _kinds = kinds);
      final k = withUrl.where((k) => k.title == savedKind).firstOrNull ?? withUrl.firstOrNull;
      if (k != null) _selectKind(k);
    } catch (e) {
      if (token != _token || !mounted) return;
      setState(() => _kindsError = _short(e));
    }
  }

  void _selectKind(ExploreKind k) {
    _token++;
    final saved = Map<String, dynamic>.from((appdata.implicitData['novelExploreKind'] as Map?) ?? {});
    saved[_source!.url] = k.title;
    appdata.implicitData['novelExploreKind'] = saved;
    appdata.writeImplicitData();
    setState(() {
      _kind = k;
      _resetList();
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
    _loadMore();
  }

  void _resetList() {
    _books.clear();
    _seen.clear();
    _page = 0;
    _end = false;
    _error = null;
    _loading = false;
  }

  Future<void> _loadMore() async {
    final s = _source;
    final k = _kind;
    if (s == null || k == null || _loading || _end || _error != null) return;
    final token = _token;
    setState(() => _loading = true);
    try {
      final list = await NovelSourceManager()
          .webBook(s)
          .explore(k.url, page: _page + 1)
          .timeout(const Duration(seconds: 30));
      if (token != _token || !mounted) return;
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
      if (token != _token || !mounted) return;
      setState(() {
        _loading = false;
        _error = _short(e);
      });
    }
  }

  static String _short(Object e) {
    final m = e.toString();
    if (m.contains('SocketException') || m.contains('timed out') || e is TimeoutException) {
      return '網站連不上或沒有回應';
    }
    return m.length > 150 ? '${m.substring(0, 150)}…' : m;
  }

  Future<void> _pickSource() async {
    final all = _sources;
    final picked = await showDialog<BookSource>(
      context: context,
      builder: (context) => _SourcePicker(sources: all, current: _source),
    );
    if (picked != null && picked.url != _source?.url) _selectSource(picked);
  }

  Future<void> _pickKind() async {
    final kinds = _kinds;
    if (kinds == null || kinds.isEmpty) return;
    final picked = await showModalBottomSheet<ExploreKind>(
      context: context,
      isScrollControlled: true,
      builder: (context) {
        // 依分組標題（網址空的項目）分段
        final groups = <(String?, List<ExploreKind>)>[];
        for (final k in kinds) {
          if (k.url.isEmpty) {
            groups.add((k.title, []));
          } else {
            if (groups.isEmpty) groups.add((null, []));
            groups.last.$2.add(k);
          }
        }
        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.85),
            child: ListView(
              shrinkWrap: true,
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
              children: [
                Text('類型', style: Theme.of(context).textTheme.titleMedium),
                for (final g in groups)
                  if (g.$2.isNotEmpty || g.$1 != null) ...[
                    if (g.$1 != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 12, bottom: 4),
                        child: Text(g.$1!, style: TextStyle(color: context.colorScheme.primary, fontSize: 13)),
                      )
                    else
                      const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final k in g.$2)
                          ChoiceChip(
                            label: Text(k.title),
                            selected: identical(k, _kind) || (k.title == _kind?.title && k.url == _kind?.url),
                            onSelected: (_) => Navigator.pop(context, k),
                          ),
                      ],
                    ),
                  ],
              ],
            ),
          ),
        );
      },
    );
    if (picked != null) _selectKind(picked);
  }

  @override
  Widget build(BuildContext context) {
    if (!_ready) return const Center(child: CircularProgressIndicator());
    final sources = _sources;
    if (sources.isEmpty) {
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
                  if (!mounted) return;
                  setState(() {});
                  final s = _sources.firstOrNull;
                  if (s != null && _source == null) _selectSource(s);
                },
                icon: const Icon(Icons.source_outlined),
                label: const Text('小說書源'),
              ),
            ],
          ),
        ),
      );
    }
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
          child: Row(
            children: [
              Flexible(
                child: ActionChip(
                  avatar: const Icon(Icons.source_outlined, size: 18),
                  label: Text(_source?.name ?? '選擇書源', overflow: TextOverflow.ellipsis),
                  onPressed: _pickSource,
                ),
              ),
              const SizedBox(width: 8),
              Flexible(
                child: ActionChip(
                  avatar: const Icon(Icons.category_outlined, size: 18),
                  label: Text(
                    _kind?.title ?? (_kinds == null && _kindsError == null ? '載入類型…' : '選擇類型'),
                    overflow: TextOverflow.ellipsis,
                  ),
                  onPressed: _kinds == null || _kinds!.isEmpty ? null : _pickKind,
                ),
              ),
            ],
          ),
        ),
        Expanded(child: _body(context)),
      ],
    );
  }

  Widget _body(BuildContext context) {
    final scheme = context.colorScheme;
    Widget message(String text, {VoidCallback? retry}) => Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(text, textAlign: TextAlign.center, style: TextStyle(color: scheme.outline)),
                if (retry != null) ...[
                  const SizedBox(height: 12),
                  OutlinedButton(onPressed: retry, child: const Text('重試')),
                ],
              ],
            ),
          ),
        );
    if (_kindsError != null) {
      return message('讀取類型失敗：$_kindsError', retry: () {
        _kindsCache.remove(_source!.url);
        _selectSource(_source!);
      });
    }
    if (_kinds == null) return const Center(child: CircularProgressIndicator());
    if (_kinds!.every((k) => k.url.isEmpty)) return message('這個書源沒有可以瀏覽的類型');
    if (_books.isEmpty) {
      if (_error != null) {
        return message('載入失敗：$_error', retry: () {
          setState(() => _error = null);
          _loadMore();
        });
      }
      if (_end) return message('這個類型沒有書');
      return const Center(child: CircularProgressIndicator());
    }
    return ListView.builder(
      controller: _scroll,
      itemCount: _books.length + 1,
      itemBuilder: (context, i) {
        if (i == _books.length) {
          if (_error != null) {
            return ListTile(
              title: Text('載入失敗：$_error', style: TextStyle(color: scheme.error, fontSize: 13)),
              trailing: TextButton(
                onPressed: () {
                  setState(() => _error = null);
                  _loadMore();
                },
                child: const Text('重試'),
              ),
            );
          }
          if (_end) {
            return Padding(
              padding: const EdgeInsets.all(16),
              child: Center(child: Text('沒有更多了', style: TextStyle(color: scheme.outline, fontSize: 13))),
            );
          }
          return const Padding(
            padding: EdgeInsets.all(16),
            child: Center(child: CircularProgressIndicator()),
          );
        }
        final b = _books[i];
        final sub = [
          [if (b.author.isNotEmpty) b.author, if (b.kind.isNotEmpty) b.kind.replaceAll('\n', ' ')].join(' · '),
          if (b.lastChapter.isNotEmpty) '最新：${b.lastChapter}' else if (b.intro.isNotEmpty) b.intro.replaceAll('\n', ' '),
        ].where((e) => e.isNotEmpty).join('\n');
        return ListTile(
          leading: SizedBox(width: 44, height: 62, child: OnlineCover(url: b.coverUrl, referer: b.bookUrl)),
          title: Text(b.name, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: sub.isEmpty ? null : Text(sub, maxLines: 2, overflow: TextOverflow.ellipsis),
          isThreeLine: sub.contains('\n'),
          onTap: () => context.to(() => NovelOnlineBookPage(results: [b])),
        );
      },
    );
  }
}

/// 選書源：可以篩選名稱。
class _SourcePicker extends StatefulWidget {
  const _SourcePicker({required this.sources, this.current});

  final List<BookSource> sources;
  final BookSource? current;

  @override
  State<_SourcePicker> createState() => _SourcePickerState();
}

class _SourcePickerState extends State<_SourcePicker> {
  final _filter = TextEditingController();

  @override
  void dispose() {
    _filter.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final q = _filter.text.trim().toLowerCase();
    final list = [
      for (final s in widget.sources)
        if (q.isEmpty || s.name.toLowerCase().contains(q) || s.group.toLowerCase().contains(q)) s,
    ];
    return AlertDialog(
      title: Text('選擇書源（${widget.sources.length}）'),
      contentPadding: const EdgeInsets.fromLTRB(8, 12, 8, 0),
      content: SizedBox(
        width: 420,
        height: MediaQuery.of(context).size.height * 0.6,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: TextField(
                controller: _filter,
                onChanged: (_) => setState(() {}),
                decoration: const InputDecoration(isDense: true, prefixIcon: Icon(Icons.filter_list), hintText: '篩選名稱、分組'),
              ),
            ),
            Expanded(
              child: ListView.builder(
                itemCount: list.length,
                itemBuilder: (context, i) {
                  final s = list[i];
                  final selected = s.url == widget.current?.url;
                  return ListTile(
                    dense: true,
                    selected: selected,
                    title: Text(s.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                    subtitle: s.group.isEmpty ? null : Text(s.group, maxLines: 1, overflow: TextOverflow.ellipsis),
                    trailing: selected ? const Icon(Icons.check, size: 18) : null,
                    onTap: () => Navigator.pop(context, s),
                  );
                },
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
      ],
    );
  }
}
