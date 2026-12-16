import 'dart:async';

import 'package:flutter/material.dart';
import 'package:venera/components/components.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/novel/novel_manager.dart';
import 'package:venera/novel/novel_models.dart';
import 'package:venera/novel/source/series_guess.dart';
import 'package:venera/novel/source/analyze_url.dart';
import 'package:venera/novel/source/novel_source_manager.dart';
import 'package:venera/novel/source/web_book.dart';
import 'package:venera/pages/novel/novel_detail_page.dart';
import 'package:venera/pages/novel/novel_shelf_page.dart';
import 'package:venera/pages/novel/novel_source_page.dart';
import 'package:venera/utils/io.dart' show Share;
import 'package:venera/utils/opencc.dart';

/// 比對用：去掉空白和書名號，繁體轉簡體（同一本書在簡體站、繁體站寫法不一樣）。
String _norm(String s) =>
    OpenCC.traditionalToSimplified(s.replaceAll(RegExp(r'[\s　·•・《》「」『』【】]'), '').toLowerCase());

/// 搜尋要用的關鍵字：原本的、簡體的、繁體的（不一樣才加）。
List<String> searchKeys(String key) =>
    {key, OpenCC.traditionalToSimplified(key), OpenCC.simplifiedToTraditional(key)}.toList();

/// 同一本書（書名＋作者）在不同書源的搜尋結果。
class OnlineBookGroup {
  OnlineBookGroup(this.first) : items = [first];

  final SearchBook first;
  final List<SearchBook> items;

  /// 書名看起來是某個系列的第幾卷。
  late final SeriesGuess? guess = SeriesGuess.parse(first.name);

  /// 同一套的比對鍵（系列名＋作者）。
  String? get setKey => guess == null ? null : '${_norm(guess!.key)}|${_norm(author)}';

  String get name => first.name;
  String get author => items.map((e) => e.author).firstWhere((a) => a.isNotEmpty, orElse: () => '');
  String get cover => items.map((e) => e.coverUrl).firstWhere((c) => c.isNotEmpty, orElse: () => '');
  String get intro => items.map((e) => e.intro).firstWhere((c) => c.isNotEmpty, orElse: () => '');
  String get lastChapter =>
      items.map((e) => e.lastChapter).firstWhere((c) => c.isNotEmpty, orElse: () => '');
}

/// 一卷一本的網站：同一系列的好幾卷合成一套。
class OnlineBookSet {
  OnlineBookSet(this.key, this.volumes);

  final String key;

  /// 照卷號排好。
  final List<OnlineBookGroup> volumes;

  String get series => volumes.first.guess!.series;
  String get author => volumes.map((e) => e.author).firstWhere((a) => a.isNotEmpty, orElse: () => '');
  String get cover => volumes.map((e) => e.cover).firstWhere((c) => c.isNotEmpty, orElse: () => '');

  String get range {
    String f(double v) => v == v.roundToDouble() ? v.toInt().toString() : v.toString();
    return '第 ${f(volumes.first.guess!.index)}–${f(volumes.last.guess!.index)} 卷';
  }

  /// 搜尋結果裡同一系列有兩卷以上（卷號不一樣）才算一套。
  static Map<String, OnlineBookSet> find(Iterable<OnlineBookGroup> groups) {
    final by = <String, List<OnlineBookGroup>>{};
    for (final g in groups) {
      final k = g.setKey;
      if (k != null) by.putIfAbsent(k, () => []).add(g);
    }
    final sets = <String, OnlineBookSet>{};
    for (final e in by.entries) {
      if (e.value.map((g) => g.guess!.index).toSet().length < 2) continue;
      // 「《刀剑神域01：…》」和「刀剑神域01：…」是同一卷：來源合在一起
      final byName = <String, OnlineBookGroup>{};
      for (final g in e.value) {
        final k = _norm(SeriesGuess.norm(g.name));
        final had = byName[k];
        if (had == null) {
          byName[k] = g;
        } else {
          // 不改原本的結果，另外做一組
          final merged = OnlineBookGroup(had.first)
            ..items.addAll(had.items.skip(1))
            ..items.addAll(g.items);
          byName[k] = merged;
        }
      }
      final v = byName.values.toList()..sort((a, b) => a.guess!.index.compareTo(b.guess!.index));
      sets[e.key] = OnlineBookSet(e.key, v);
    }
    return sets;
  }
}

/// 把一本書（一卷）的搜尋結果加進書架：依序試每個來源，第一個讀得到目錄的就用。
/// 是某一套的其中一卷時，放進同一套。
Future<Novel> addOnlineGroup(OnlineBookGroup g, {List<SearchBook>? order}) async {
  Object? lastError;
  for (final sb in order ?? g.items) {
    try {
      final wb = NovelSourceManager().webBook(sb.source);
      final info = await wb.info(sb).timeout(const Duration(seconds: 30));
      final chapters = await wb.toc(info).timeout(const Duration(seconds: 90));
      if (chapters.where((c) => !c.isVolume).isEmpty) throw '目錄是空的';
      return addOnlineInfo(info, chapters, g.guess, g.author);
    } catch (e) {
      lastError = e;
    }
  }
  throw lastError ?? '沒有來源';
}

Future<Novel> addOnlineInfo(OnlineBook info, List<OnlineChapter> chapters, SeriesGuess? guess, String author) {
  return NovelManager().addOnlineBook(
    info,
    chapters,
    setKey: guess == null ? null : '${_norm(guess.key)}|${_norm(author.isNotEmpty ? author : info.author)}',
    setTitle: guess?.series,
    setIndex: guess?.index,
  );
}

/// 用所有啟用的小說書源搜尋。
class NovelSearchPage extends StatefulWidget {
  const NovelSearchPage({super.key, this.keyword});

  /// 從主畫面搜尋頁帶進來的關鍵字：打開就直接搜。
  final String? keyword;

  @override
  State<NovelSearchPage> createState() => _NovelSearchPageState();
}

class _NovelSearchPageState extends State<NovelSearchPage> {
  late final _input = TextEditingController(text: widget.keyword ?? '');
  final _groups = <String, OnlineBookGroup>{};
  String _keyword = '';
  int _done = 0;
  int _total = 0;
  int _failed = 0;
  bool _searching = false;

  /// 每次搜尋加一；舊的搜尋看到不一樣就停下來。
  int _token = 0;

  @override
  void initState() {
    super.initState();
    NovelSourceManager().ensureLoaded().then((_) {
      if (!mounted) return;
      setState(() {});
      if ((widget.keyword ?? '').trim().isNotEmpty) _search();
    });
  }

  @override
  void dispose() {
    _token++;
    _input.dispose();
    super.dispose();
  }

  Future<void> _search() async {
    final key = _input.text.trim();
    if (key.isEmpty) return;
    FocusScope.of(context).unfocus();
    final sources = NovelSourceManager().searchable;
    final token = ++_token;
    setState(() {
      _keyword = key;
      _showLoose = false;
      _groups.clear();
      _done = 0;
      _failed = 0;
      _total = sources.length;
      _searching = true;
    });
    var next = 0;
    Future<void> worker() async {
      while (next < sources.length && token == _token) {
        final s = sources[next++];
        try {
          // 簡體、繁體都搜：簡體站用簡體字比對，搜繁體常常找不到，反過來也一樣
          final list = <SearchBook>[];
          final seen = <String>{};
          Object? lastError;
          var ok = false;
          for (final k in searchKeys(key)) {
            if (token != _token || !mounted) return;
            try {
              final r = await NovelSourceManager().webBook(s).search(k).timeout(const Duration(seconds: 20));
              ok = true;
              for (final b in r) {
                if (seen.add(b.bookUrl.isNotEmpty ? b.bookUrl : '${b.name}|${b.author}')) list.add(b);
              }
            } catch (e) {
              lastError = e;
            }
          }
          if (!ok) throw lastError ?? '搜尋失敗';
          if (token != _token || !mounted) return;
          setState(() {
            for (final b in list) {
              final k = '${_norm(b.name)}|${_norm(b.author)}';
              final g = _groups[k];
              if (g == null) {
                _groups[k] = OnlineBookGroup(b);
              } else {
                g.items.add(b);
              }
            }
          });
        } catch (_) {
          _failed++;
        }
        if (token != _token || !mounted) return;
        setState(() => _done++);
      }
    }

    await Future.wait([for (var i = 0; i < 10; i++) worker()]);
    if (token == _token && mounted) setState(() => _searching = false);
  }

  List<OnlineBookGroup> get _sorted {
    final k = _norm(_keyword);
    final list = _groups.values.toList();
    int rank(OnlineBookGroup g) {
      final n = _norm(g.name);
      if (n == k) return 0;
      if (n.startsWith(k)) return 1;
      if (n.contains(k) || _norm(g.author) == k) return 2;
      return 3;
    }

    list.sort((a, b) {
      final r = rank(a).compareTo(rank(b));
      if (r != 0) return r;
      return b.items.length.compareTo(a.items.length);
    });
    return list;
  }

  @override
  Widget build(BuildContext context) {
    final hasSources = NovelSourceManager().searchable.isNotEmpty;
    return Scaffold(
      appBar: AppBar(
        title: TextField(
          controller: _input,
          autofocus: widget.keyword == null,
          textInputAction: TextInputAction.search,
          decoration: const InputDecoration(hintText: '書名或作者', border: InputBorder.none),
          onSubmitted: (_) => _search(),
        ),
        actions: [
          IconButton(tooltip: '搜尋', icon: const Icon(Icons.search), onPressed: _search),
          IconButton(
            tooltip: '小說書源',
            icon: const Icon(Icons.source_outlined),
            onPressed: () async {
              await context.to(() => const NovelSourcePage());
              if (mounted) setState(() {});
            },
          ),
        ],
      ),
      body: !hasSources ? _noSources(context) : _results(context),
    );
  }

  Widget _noSources(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text('還沒有可以搜尋小說的書源'),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: () async {
              await context.to(() => const NovelSourcePage());
              if (mounted) setState(() {});
            },
            icon: const Icon(Icons.add),
            label: const Text('匯入書源'),
          ),
        ],
      ),
    );
  }

  /// 書名或作者有包含關鍵字（繁簡都算）。網站常常回傳只對到一兩個字的結果
  /// （搜「刀劍神域」出現一堆「XX神域」），那些放到最後、預設收起來。
  bool _relevant(OnlineBookGroup g) {
    final k = _norm(_keyword);
    if (k.isEmpty) return true;
    final n = _norm(g.name);
    final a = _norm(g.author);
    if (n.contains(k) || (a.isNotEmpty && (a.contains(k) || k.contains(a) && a.length >= 2))) return true;
    // 關鍵字有好幾段（例如「刀劍神域 Progressive」）：每一段都要對得到
    final parts = _keyword.split(RegExp(r'\s+')).map(_norm).where((p) => p.isNotEmpty).toList();
    return parts.length > 1 && parts.every((p) => n.contains(p) || a.contains(p));
  }

  bool _showLoose = false;

  /// 排好的結果：套書最前面，再來是其他相關的書。同一套的各卷合成一項。
  /// 第二個是差太多的結果。
  (List<Object>, List<OnlineBookGroup>) get _entries {
    final groups = _sorted;
    final relevant = [for (final g in groups) if (_relevant(g)) g];
    final loose = [for (final g in groups) if (!_relevant(g)) g];
    final sets = OnlineBookSet.find(relevant);
    final shown = <String>{};
    final setEntries = <Object>[];
    final others = <Object>[];
    for (final g in relevant) {
      final set = sets[g.setKey];
      if (set == null) {
        others.add(g);
      } else if (shown.add(set.key)) {
        setEntries.add(set);
      }
    }
    return ([...setEntries, ...others], loose);
  }

  Widget _results(BuildContext context) {
    final (main, loose) = _entries;
    final list = <Object>[
      ...main,
      if (loose.isNotEmpty) #looseToggle,
      if (_showLoose) ...loose,
    ];
    final pool = _groups.values.toList();
    final scheme = context.colorScheme;
    return Column(
      children: [
        if (_total > 0) ...[
          LinearProgressIndicator(value: _searching ? (_total == 0 ? null : _done / _total) : 1),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    _searching
                        ? '搜尋中 $_done / $_total 個書源，找到 ${main.length} 本'
                        : '搜尋完成：$_total 個書源，找到 ${main.length} 本'
                            '${_failed > 0 ? '（$_failed 個書源沒有回應或失敗）' : ''}',
                    style: TextStyle(color: scheme.outline, fontSize: 13),
                  ),
                ),
                if (_searching)
                  TextButton(
                    onPressed: () => setState(() {
                      _token++;
                      _searching = false;
                    }),
                    child: const Text('停止'),
                  ),
              ],
            ),
          ),
        ],
        Expanded(
          child: list.isEmpty
              ? Center(
                  child: Text(
                    _total == 0 ? '輸入書名或作者搜尋' : (_searching ? '搜尋中…' : '沒有找到'),
                    style: TextStyle(color: scheme.outline),
                  ),
                )
              : ListView.builder(
                  itemCount: list.length,
                  itemBuilder: (context, i) {
                    final e = list[i];
                    if (e == #looseToggle) {
                      return ListTile(
                        leading: Icon(_showLoose ? Icons.expand_less : Icons.expand_more, color: scheme.outline),
                        title: Text(
                          _showLoose ? '收起差比較多的結果' : '還有 ${loose.length} 本書名差比較多的結果',
                          style: TextStyle(color: scheme.outline),
                        ),
                        onTap: () => setState(() => _showLoose = !_showLoose),
                      );
                    }
                    if (e is OnlineBookSet) {
                      return ListTile(
                        leading: SizedBox(
                          width: 44,
                          height: 62,
                          child: OnlineCover(url: e.cover, referer: e.volumes.first.first.bookUrl),
                        ),
                        title: Text(e.series, maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: Text(
                          [
                            [if (e.author.isNotEmpty) e.author, '整套 ${e.volumes.length} 卷'].join(' · '),
                            e.range,
                          ].join('\n'),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        isThreeLine: true,
                        trailing: Icon(Icons.collections_bookmark_outlined, color: scheme.primary),
                        onTap: () => context.to(() => NovelOnlineSetPage(set: e, pool: pool)),
                      );
                    }
                    final g = e as OnlineBookGroup;
                    return ListTile(
                      leading: SizedBox(
                        width: 44,
                        height: 62,
                        child: OnlineCover(url: g.cover, referer: g.first.bookUrl),
                      ),
                      title: Text(g.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                      subtitle: Text(
                        [
                          [if (g.author.isNotEmpty) g.author, '${g.items.length} 個來源'].join(' · '),
                          if (g.lastChapter.isNotEmpty) '最新：${g.lastChapter}',
                        ].join('\n'),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      isThreeLine: g.lastChapter.isNotEmpty,
                      onTap: () => context.to(() => NovelOnlineBookPage(results: g.items, group: g, pool: pool)),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

/// 網路封面；沒有網址或載入失敗時顯示書本圖示。
class OnlineCover extends StatelessWidget {
  const OnlineCover({super.key, required this.url, this.referer});

  final String url;
  final String? referer;

  @override
  Widget build(BuildContext context) {
    final placeholder = Container(
      decoration: BoxDecoration(
        color: context.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Icon(Icons.menu_book_outlined, color: context.colorScheme.outline),
    );
    if (url.isEmpty || !url.startsWith('http')) return placeholder;
    return ClipRRect(
      borderRadius: BorderRadius.circular(4),
      child: Image.network(
        url,
        fit: BoxFit.cover,
        headers: {'User-Agent': defaultUserAgent, if (referer != null) 'Referer': referer!},
        errorBuilder: (_, __, ___) => placeholder,
      ),
    );
  }
}

/// 網路小說的介紹頁：選來源、看簡介，加入書架開始讀。
class NovelOnlineBookPage extends StatefulWidget {
  const NovelOnlineBookPage({super.key, required this.results, this.group, this.pool = const []});

  final List<SearchBook> results;

  /// 這本書在搜尋結果裡的那一組（用來判斷是不是某一套的其中一卷）。
  final OnlineBookGroup? group;

  /// 這次搜尋的所有結果：找同系列、同作者的書。
  final List<OnlineBookGroup> pool;

  @override
  State<NovelOnlineBookPage> createState() => _NovelOnlineBookPageState();
}

class _NovelOnlineBookPageState extends State<NovelOnlineBookPage> {
  int _index = 0;
  OnlineBook? _info;
  List<OnlineChapter>? _chapters;
  String? _error;
  bool _loading = false;
  bool _adding = false;
  int _token = 0;

  SearchBook get _current => widget.results[_index];

  /// 這本（目前這個來源）已經在書架上：顯示進度和「繼續」。
  Novel? _shelf;

  @override
  void initState() {
    super.initState();
    NovelManager().addListener(_checkShelf);
    _load();
  }

  Future<void> _checkShelf() async {
    final sb = _current;
    final found = await NovelManager().findOnline(sb.source.url, sb.bookUrl);
    if (!mounted || !identical(sb, _current)) return;
    setState(() => _shelf = found);
  }

  Future<void> _load() async {
    final token = ++_token;
    setState(() {
      _loading = true;
      _error = null;
      _info = null;
      _chapters = null;
      _shelf = null;
    });
    unawaited(_checkShelf());
    try {
      final wb = NovelSourceManager().webBook(_current.source);
      final info = await wb.info(_current).timeout(const Duration(seconds: 30));
      if (token != _token) return;
      setState(() => _info = info);
      final chapters = await wb.toc(info).timeout(const Duration(seconds: 90));
      if (token != _token) return;
      if (chapters.where((c) => !c.isVolume).isEmpty) throw '目錄是空的';
      setState(() => _chapters = chapters);
    } catch (e) {
      if (token != _token) return;
      setState(() => _error = e.toString());
    } finally {
      if (token == _token && mounted) setState(() => _loading = false);
    }
  }

  /// 按「閱讀」暫存的書（沒加入書架）；離開這頁時刪掉。
  Novel? _preview;

  @override
  void dispose() {
    NovelManager().removeListener(_checkShelf);
    _dropPreview();
    super.dispose();
  }

  void _dropPreview() {
    final p = _preview;
    _preview = null;
    if (p != null) NovelManager().discardPreview(p);
  }

  /// 只閱讀、不加入書架。
  Future<void> _readOnly() async {
    final info = _info;
    final chapters = _chapters;
    if (info == null || chapters == null) return;
    setState(() => _adding = true);
    try {
      final book = await NovelManager().addOnlineBook(info, chapters, preview: true);
      if (!mounted) return;
      _preview = book;
      await readNovel(book);
    } catch (e) {
      if (mounted) context.showMessage(message: '開啟失敗：$e');
    } finally {
      if (mounted) setState(() => _adding = false);
    }
  }

  Future<void> _add({required bool read}) async {
    final info = _info;
    final chapters = _chapters;
    if (info == null || chapters == null) return;
    setState(() => _adding = true);
    try {
      final g = widget.group;
      final book = await addOnlineInfo(info, chapters, g?.guess ?? SeriesGuess.parse(info.name), g?.author ?? info.author);
      // 先按「閱讀」暫存的那本已經放上書架了（連進度）
      _preview = null;
      if (!mounted) return;
      if (read) {
        await readNovel(book);
      } else {
        context.showMessage(message: '已加入書架');
      }
    } catch (e) {
      if (mounted) context.showMessage(message: '加入書架失敗：$e');
    } finally {
      if (mounted) setState(() => _adding = false);
    }
  }

  /// 相關書籍：同系列的其他卷在前（照卷號），再來是同作者的其他書。
  List<OnlineBookGroup> get _related {
    final me = widget.group;
    final guess = me?.guess ?? SeriesGuess.parse(_current.name);
    final author = _norm(me?.author ?? _current.author);
    final sameSeries = <OnlineBookGroup>[];
    final sameAuthor = <OnlineBookGroup>[];
    for (final g in widget.pool) {
      if (identical(g, me) || identical(g.items, widget.results)) continue;
      final gAuthor = _norm(g.author);
      if (guess != null && g.guess != null && _norm(g.guess!.key) == _norm(guess.key) && (author.isEmpty || gAuthor.isEmpty || gAuthor == author)) {
        sameSeries.add(g);
      } else if (author.isNotEmpty && gAuthor == author) {
        sameAuthor.add(g);
      }
    }
    sameSeries.sort((a, b) => a.guess!.index.compareTo(b.guess!.index));
    return [...sameSeries, ...sameAuthor].take(40).toList();
  }

  Widget _relatedRow(BuildContext context, List<OnlineBookGroup> related, String author) {
    return NovelRelatedRow(
      title: '相關書籍',
      trailing: author.isEmpty
          ? null
          : TextButton.icon(
              onPressed: () => context.to(() => NovelSearchPage(keyword: author)),
              icon: const Icon(Icons.person_search_outlined, size: 18),
              label: Text('搜尋 $author 的其他書'),
            ),
      emptyText: '這次的搜尋結果裡沒有同系列或同作者的書',
      items: [
        for (final g in related)
          NovelRelatedItem(
            title: g.name,
            cover: OnlineCover(url: g.cover, referer: g.first.bookUrl),
            onTap: () => context.to(() => NovelOnlineBookPage(results: g.items, group: g, pool: widget.pool)),
          ),
      ],
    );
  }
  @override
  Widget build(BuildContext context) {
    final scheme = context.colorScheme;
    final info = _info;
    final sb = _current;
    final chapters = _chapters;
    final header = Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 110,
            height: 156,
            child: OnlineCover(url: info?.coverUrl ?? sb.coverUrl, referer: sb.bookUrl),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SelectableText(info?.name ?? sb.name, style: Theme.of(context).textTheme.titleLarge),
                if ((info?.author ?? sb.author).isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(info?.author ?? sb.author, style: TextStyle(color: scheme.primary)),
                ],
                const SizedBox(height: 4),
                Text(
                  [
                    '來源：${sb.source.name}',
                    if (chapters != null) '${chapters.where((c) => !c.isVolume).length} 章',
                    if ((info?.kind ?? sb.kind).isNotEmpty) (info?.kind ?? sb.kind).replaceAll('\n', ' '),
                  ].join(' · '),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: scheme.outline, fontSize: 13),
                ),
                if ((info?.lastChapter ?? sb.lastChapter).isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text('最新：${info?.lastChapter ?? sb.lastChapter}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: scheme.outline, fontSize: 13)),
                ],
                const SizedBox(height: 12),
                if (_loading)
                  Row(
                    children: [
                      const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                      const SizedBox(width: 8),
                      Text(info == null ? '讀取書籍資訊…' : '讀取目錄…', style: const TextStyle(fontSize: 13)),
                    ],
                  )
                else if (_error != null)
                  Text('讀取失敗：$_error\n可以在下面換一個來源。',
                      style: TextStyle(color: scheme.error, fontSize: 13))
                else if (_shelf case final shelf?) ...[
                  // 已經在書架上：和書架上的詳情頁一樣，顯示進度和「繼續」
                  if (shelf.hasProgress) ...[
                    Text('讀到 ${(shelf.percent * 100).round()}%', style: const TextStyle(fontSize: 13)),
                    const SizedBox(height: 4),
                    LinearProgressIndicator(
                      value: shelf.percent.clamp(0.0, 1.0),
                      borderRadius: BorderRadius.circular(2),
                    ),
                    const SizedBox(height: 12),
                  ],
                  FilledButton.icon(
                    autofocus: true,
                    onPressed: () => readNovel(shelf),
                    icon: Icon(shelf.hasProgress ? Icons.play_arrow : Icons.auto_stories_outlined),
                    label: Text(shelf.hasProgress ? '繼續' : '開始'),
                  ),
                ] else
                  FilledButton.icon(
                    autofocus: true,
                    onPressed: _adding ? null : _readOnly,
                    icon: const Icon(Icons.auto_stories_outlined),
                    label: const Text('閱讀'),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
    final intro = (info?.intro ?? sb.intro).trim();
    final shelf = _shelf;
    final actions = Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          NovelActionButton(
            icon: Icons.bookmark_border_rounded,
            activeIcon: Icons.bookmark_rounded,
            isActive: shelf != null,
            isLoading: _adding,
            text: shelf != null ? '在書架' : '加入書架',
            // 在書架上：打開書架上那本的詳情頁；還沒：加入（先按「閱讀」讀過的進度會留著）
            onPressed: shelf != null
                ? () => context.to(() => NovelDetailPage(book: shelf))
                : (info == null || chapters == null ? null : () => _add(read: false)),
          ),
          NovelActionButton(
            icon: Icons.share_outlined,
            text: '分享',
            onPressed: () => Share.shareText([
              info?.name ?? sb.name,
              if ((info?.author ?? sb.author).isNotEmpty) info?.author ?? sb.author,
              sb.bookUrl,
            ].join('\n')),
          ),
        ],
      ),
    );
    return Scaffold(
      appBar: AppBar(title: Text(sb.name, maxLines: 1, overflow: TextOverflow.ellipsis)),
      body: CustomScrollView(
        slivers: [
          SliverToBoxAdapter(child: header),
          SliverToBoxAdapter(child: actions),
          if (intro.isNotEmpty)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: Text(intro, style: const TextStyle(fontSize: 14, height: 1.5)),
              ),
            ),
          SliverToBoxAdapter(
            child: _relatedRow(context, _related, (widget.group?.author ?? info?.author ?? sb.author).trim()),
          ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: Text('換來源（${widget.results.length}）', style: Theme.of(context).textTheme.titleMedium),
            ),
          ),
          SliverList.builder(
            itemCount: widget.results.length,
            itemBuilder: (context, i) {
              final r = widget.results[i];
              return ListTile(
                dense: true,
                selected: i == _index,
                title: Text(r.source.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: r.lastChapter.isEmpty
                    ? null
                    : Text(r.lastChapter, maxLines: 1, overflow: TextOverflow.ellipsis),
                trailing: i == _index ? const Icon(Icons.check, size: 18) : null,
                onTap: i == _index
                    ? null
                    : () {
                        _dropPreview();
                        setState(() => _index = i);
                        _load();
                      },
              );
            },
          ),
          const SliverToBoxAdapter(child: SizedBox(height: 24)),
        ],
      ),
    );
  }
}

/// 一套書（一卷一本的網站）：列出各卷，可以整套加入書架。
class NovelOnlineSetPage extends StatefulWidget {
  const NovelOnlineSetPage({super.key, required this.set, this.pool = const []});

  final OnlineBookSet set;
  final List<OnlineBookGroup> pool;

  @override
  State<NovelOnlineSetPage> createState() => _NovelOnlineSetPageState();
}

class _NovelOnlineSetPageState extends State<NovelOnlineSetPage> {
  bool _adding = false;

  Future<void> _addAll() async {
    final vols = widget.set.volumes;
    var cancelled = false;
    var done = 0;
    final failed = <String>[];
    setState(() => _adding = true);
    final dialog = showLoadingDialog(
      context,
      barrierDismissible: false,
      withProgress: true,
      message: '加入整套 0 / ${vols.length} 卷',
      cancelButtonText: '停止',
      onCancel: () => cancelled = true,
    );
    var next = 0;
    Future<void> worker() async {
      while (!cancelled && next < vols.length) {
        final g = vols[next++];
        try {
          await addOnlineGroup(g);
        } catch (_) {
          failed.add(g.name);
        }
        done++;
        if (!cancelled && !dialog.closed) {
          dialog.setProgress(done / vols.length);
          dialog.setMessage('加入整套 $done / ${vols.length} 卷');
        }
      }
    }

    await Future.wait([for (var i = 0; i < 3; i++) worker()]);
    if (!dialog.closed) dialog.close();
    if (!mounted) return;
    setState(() => _adding = false);
    final ok = done - failed.length;
    if (failed.isEmpty) {
      context.showMessage(message: '已把整套 $ok 卷加入書架');
    } else {
      showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text('加入了 $ok 卷，${failed.length} 卷失敗'),
          content: SingleChildScrollView(child: Text('讀不到目錄的：\n${failed.join('\n')}\n\n可以點那一卷換其他來源再加一次。')),
          actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('好'))],
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final set = widget.set;
    final scheme = context.colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text(set.series, maxLines: 1, overflow: TextOverflow.ellipsis)),
      body: CustomScrollView(
        slivers: [
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(width: 110, height: 156, child: OnlineCover(url: set.cover, referer: set.volumes.first.first.bookUrl)),
                  const SizedBox(width: 16),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SelectableText(set.series, style: Theme.of(context).textTheme.titleLarge),
                        if (set.author.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          Text(set.author, style: TextStyle(color: scheme.primary)),
                        ],
                        const SizedBox(height: 4),
                        Text('整套 ${set.volumes.length} 卷 · ${set.range}', style: TextStyle(color: scheme.outline, fontSize: 13)),
                        const SizedBox(height: 4),
                        Text('這個網站把每一卷放成一本書，加入書架後會疊成一套。',
                            style: TextStyle(color: scheme.outline, fontSize: 12)),
                        const SizedBox(height: 12),
                        FilledButton.icon(
                          autofocus: true,
                          onPressed: _adding ? null : _addAll,
                          icon: const Icon(Icons.library_add_outlined),
                          label: const Text('整套加入書架'),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: Text('各卷（點一卷可以單獨看、換來源）', style: Theme.of(context).textTheme.titleMedium),
            ),
          ),
          SliverList.builder(
            itemCount: set.volumes.length,
            itemBuilder: (context, i) {
              final g = set.volumes[i];
              return ListTile(
                leading: SizedBox(width: 40, height: 56, child: OnlineCover(url: g.cover, referer: g.first.bookUrl)),
                title: Text(g.name, maxLines: 2, overflow: TextOverflow.ellipsis),
                subtitle: Text('${g.items.length} 個來源', style: TextStyle(color: scheme.outline)),
                onTap: () => context.to(() => NovelOnlineBookPage(results: g.items, group: g, pool: widget.pool)),
              );
            },
          ),
          const SliverToBoxAdapter(child: SizedBox(height: 24)),
        ],
      ),
    );
  }
}
