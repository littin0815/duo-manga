/// 用書源規則搜尋、讀書籍資訊、目錄、正文。不依賴 Flutter：
/// 網路請求和 JS 由呼叫的人提供（[Fetcher]、[SourceJsRunner]）。
library;

import 'dart:convert';
import 'dart:isolate';

import 'book_source.dart';
import 'analyze_url.dart';
import 'rule_engine.dart';

class SearchBook {
  SearchBook({
    required this.source,
    required this.name,
    required this.bookUrl,
    this.author = '',
    this.kind = '',
    this.intro = '',
    this.coverUrl = '',
    this.lastChapter = '',
    this.wordCount = '',
  });

  final BookSource source;
  final String name;
  final String author;
  final String kind;
  final String intro;
  final String coverUrl;
  final String bookUrl;
  final String lastChapter;
  final String wordCount;

  Map<String, Object?> toJs() => {
        'name': name,
        'author': author,
        'kind': kind,
        'intro': intro,
        'coverUrl': coverUrl,
        'bookUrl': bookUrl,
        'origin': source.url,
        'originName': source.name,
        'latestChapterTitle': lastChapter,
        'wordCount': wordCount,
      };
}

class OnlineBook {
  OnlineBook({
    required this.source,
    required this.name,
    required this.bookUrl,
    required this.tocUrl,
    this.author = '',
    this.kind = '',
    this.intro = '',
    this.coverUrl = '',
    this.lastChapter = '',
    this.tocContent,
    this.tocRaw,
  });

  final BookSource source;
  final String name;
  final String author;
  final String kind;
  final String intro;
  final String coverUrl;
  final String bookUrl;
  final String tocUrl;
  final String lastChapter;

  /// 目錄網址就是詳情頁時，直接用已經抓到的內容。
  final Object? tocContent;

  /// [tocContent] 原本的文字。
  final String? tocRaw;

  Map<String, Object?> toJs() => {
        'name': name,
        'author': author,
        'kind': kind,
        'intro': intro,
        'coverUrl': coverUrl,
        'bookUrl': bookUrl,
        'tocUrl': tocUrl,
        'origin': source.url,
        'originName': source.name,
        'latestChapterTitle': lastChapter,
      };

  Map<String, Object?> toJson() => {
        'sourceUrl': source.url,
        'sourceName': source.name,
        'name': name,
        'author': author,
        'kind': kind,
        'intro': intro,
        'coverUrl': coverUrl,
        'bookUrl': bookUrl,
        'tocUrl': tocUrl,
        'lastChapter': lastChapter,
      };

  static OnlineBook fromJson(BookSource source, Map json) => OnlineBook(
        source: source,
        name: json['name']?.toString() ?? '',
        author: json['author']?.toString() ?? '',
        kind: json['kind']?.toString() ?? '',
        intro: json['intro']?.toString() ?? '',
        coverUrl: json['coverUrl']?.toString() ?? '',
        bookUrl: json['bookUrl']?.toString() ?? '',
        tocUrl: json['tocUrl']?.toString() ?? '',
        lastChapter: json['lastChapter']?.toString() ?? '',
      );
}

/// 發現的一個分類；[url] 是空的就是分組標題。
class ExploreKind {
  const ExploreKind(this.title, this.url);

  final String title;
  final String url;
}

class OnlineChapter {
  const OnlineChapter(this.title, this.url, {this.isVolume = false});

  final String title;
  final String url;

  /// 分卷標題（沒有正文）。
  final bool isVolume;
}

class WebBook {
  WebBook(this.source, {required this.fetch, this.js, Map<String, String>? vars})
      : vars = vars ?? {};

  final BookSource source;
  final Fetcher fetch;
  final SourceJsRunner? js;

  /// 這個書源的變數（@put、java.put）。
  final Map<String, String> vars;

  static const _maxPages = 40;

  RuleContext _ctx(String baseUrl, [Map<String, Object?>? extra]) => RuleContext(
        baseUrl: baseUrl,
        js: js,
        vars: vars,
        jsVars: {'source': source.url, ...?extra},
      );

  /// 抓一頁，回傳解析好的內容（HTML 文件或 JSON）。
  Future<Object> _load(String url, RuleContext ctx, {String? key, int? page}) async {
    final req = await AnalyzeUrl.build(url, source: source, ctx: ctx, key: key, page: page);
    if (req.webView) throw RuleError('這個書源要用 WebView 開網頁，還不支援');
    final res = await fetch(req);
    if (res.code >= 400) throw RuleError('網站回應錯誤 ${res.code}');
    ctx.baseUrl = res.url;
    ctx.content = res.body;
    final parsed = await parseOffThread(res.body);
    ctx.parsed = parsed;
    return parsed;
  }

  /// 大的網頁在背景 isolate 解析，避免主執行緒卡住（畫面沒反應、系統跳「沒有回應」）。
  static Future<Object> parseOffThread(String body) async {
    if (body.length < 20000) return AnalyzeRule.parseContent(body);
    try {
      return await Isolate.run(() => AnalyzeRule.parseContent(body));
    } catch (_) {
      return AnalyzeRule.parseContent(body);
    }
  }

  // ---------- 搜尋 ----------

  Future<List<SearchBook>> search(String key, {int page = 1}) async {
    final searchUrl = source.searchUrl;
    if (searchUrl == null) return const [];
    final ctx = _ctx(source.baseUrl, {'key': key, 'page': page});
    final content = await _load(searchUrl, ctx, key: key, page: page);
    final rule = AnalyzeRule(ctx);
    final pattern = source.bookUrlPattern;
    if (pattern != null && _matches(pattern, ctx.baseUrl)) {
      final info = await _parseInfo(content, ctx.baseUrl, ctx, null);
      return info.name.isEmpty ? const [] : [_fromInfo(info)];
    }
    final r = source.ruleSearch;
    final list = await rule.getElements(r['bookList'], content);
    if (list.isEmpty) {
      // 有些網站搜尋到唯一一本時直接轉到詳情頁
      if ((source.ruleBookInfo['name'] ?? '').isNotEmpty) {
        try {
          final info = await _parseInfo(content, ctx.baseUrl, ctx, null);
          if (info.name.isNotEmpty) return [_fromInfo(info)];
        } catch (_) {}
      }
      return const [];
    }
    return _bookList(list, r, rule, ctx);
  }

  // ---------- 發現（類型瀏覽） ----------

  /// 這個書源的分類。網址是空的項目是分組標題。
  Future<List<ExploreKind>> exploreKinds() async {
    var text = source.exploreUrl?.trim() ?? '';
    if (text.isEmpty) return const [];
    Object? value = text;
    final js = this.js;
    String? code;
    if (text.startsWith('@js:')) {
      code = text.substring(4);
    } else if (text.startsWith('<js>')) {
      final end = text.lastIndexOf('</');
      code = text.substring(4, end > 4 ? end : text.length);
    }
    if (code != null) {
      if (js == null) return const [];
      value = await js(code, null, _ctx(source.baseUrl));
    }
    if (value is String) {
      final s = value.trim();
      if (s.startsWith('[')) {
        try {
          value = jsonDecode(s);
        } catch (_) {}
      }
    }
    final out = <ExploreKind>[];
    if (value is List) {
      for (final e in value) {
        if (e is Map) {
          if (e.containsKey('title')) {
            out.add(ExploreKind(e['title']?.toString() ?? '', e['url']?.toString() ?? ''));
          } else {
            for (final kv in e.entries) {
              out.add(ExploreKind(kv.key.toString(), kv.value?.toString() ?? ''));
            }
          }
        } else if (e is String) {
          out.addAll(_kindsFromText(e));
        }
      }
    } else if (value != null) {
      out.addAll(_kindsFromText(value.toString()));
    }
    return [
      for (final k in out)
        if (k.title.trim().isNotEmpty) ExploreKind(k.title.trim(), k.url.trim()),
    ];
  }

  static List<ExploreKind> _kindsFromText(String text) => [
        for (final line in text.split(RegExp(r'(&&|\n)+')))
          if (line.trim().isNotEmpty)
            line.contains('::')
                ? ExploreKind(line.substring(0, line.indexOf('::')), line.substring(line.indexOf('::') + 2))
                : ExploreKind(line, ''),
      ];

  /// 一個分類的第 [page] 頁書單。
  Future<List<SearchBook>> explore(String url, {int page = 1}) async {
    if (url.isEmpty) return const [];
    final ctx = _ctx(source.baseUrl, {'page': page});
    final content = await _load(url, ctx, page: page);
    final rule = AnalyzeRule(ctx);
    final ex = source.ruleExplore;
    final r = (ex['bookList'] ?? '').isNotEmpty ? ex : source.ruleSearch;
    final list = await rule.getElements(r['bookList'], content);
    return _bookList(list, r, rule, ctx);
  }

  Future<List<SearchBook>> _bookList(
    List<Object?> list,
    Map<String, String> r,
    AnalyzeRule rule,
    RuleContext ctx,
  ) async {
    final out = <SearchBook>[];
    for (var i = 0; i < list.length; i++) {
      final item = list[i];
      if (i % 10 == 9) await _yield();
      try {
        final name = _cleanName(await rule.getString(r['name'], item));
        // 書名太長或是整頁 HTML：規則沒對到，不是一本書
        if (name.isEmpty || _looksLikePage(name) || name.length > 150) continue;
        var bookUrl = await rule.getString(r['bookUrl'], item, isUrl: true);
        if (bookUrl.isEmpty) bookUrl = ctx.baseUrl;
        out.add(SearchBook(
          source: source,
          name: name,
          bookUrl: bookUrl,
          author: _cleanAuthor(await rule.getString(r['author'], item)),
          kind: await rule.getString(r['kind'], item),
          intro: await rule.getString(r['intro'], item),
          coverUrl: await rule.getString(r['coverUrl'], item, isUrl: true),
          lastChapter: await rule.getString(r['lastChapter'], item),
          wordCount: await rule.getString(r['wordCount'], item),
        ));
      } catch (_) {
        // 單一筆壞掉不影響其他筆
      }
    }
    return out;
  }

  SearchBook _fromInfo(OnlineBook b) => SearchBook(
        source: source,
        name: b.name,
        bookUrl: b.bookUrl,
        author: b.author,
        kind: b.kind,
        intro: b.intro,
        coverUrl: b.coverUrl,
        lastChapter: b.lastChapter,
      );

  // ---------- 書籍資訊 ----------

  Future<OnlineBook> info(SearchBook sb) async {
    final ctx = _ctx(sb.bookUrl, {'book': sb.toJs()});
    final content = await _load(sb.bookUrl, ctx);
    return _parseInfo(content, ctx.baseUrl, ctx, sb);
  }

  Future<OnlineBook> _parseInfo(Object content, String url, RuleContext ctx, SearchBook? sb) async {
    final r = source.ruleBookInfo;
    final rule = AnalyzeRule(ctx);
    Object? c = content;
    if ((r['init'] ?? '').isNotEmpty) {
      c = await rule.getElement(r['init'], content) ?? content;
    }
    Future<String> get(String key, {bool isUrl = false}) async {
      try {
        final v = await rule.getString(r[key], c, isUrl: isUrl);
        // 規則壞掉時常常拿到整頁 HTML：當作沒有，改用搜尋結果的
        if (_looksLikePage(v) || (isUrl && (v.contains('<') || v.contains('\n')))) return '';
        return v;
      } catch (_) {
        return '';
      }
    }

    final name = _cleanName(await get('name'));
    final author = _cleanAuthor(await get('author'));
    var tocUrl = await get('tocUrl', isUrl: true);
    if (tocUrl.isEmpty) tocUrl = url;
    final cover = await get('coverUrl', isUrl: true);
    final intro = await get('intro');
    return OnlineBook(
      source: source,
      name: name.isNotEmpty ? name : (sb?.name ?? ''),
      author: author.isNotEmpty ? author : (sb?.author ?? ''),
      kind: (await get('kind')).isNotEmpty ? await get('kind') : (sb?.kind ?? ''),
      intro: intro.isNotEmpty ? htmlToText(intro) : (sb?.intro ?? ''),
      coverUrl: cover.isNotEmpty ? cover : (sb?.coverUrl ?? ''),
      bookUrl: sb?.bookUrl ?? url,
      tocUrl: tocUrl,
      lastChapter: (await get('lastChapter')).isNotEmpty
          ? await get('lastChapter')
          : (sb?.lastChapter ?? ''),
      tocContent: tocUrl == url ? content : null,
      tocRaw: tocUrl == url && ctx.content is String ? ctx.content as String : null,
    );
  }

  // ---------- 目錄 ----------

  Future<List<OnlineChapter>> toc(OnlineBook book) async {
    final ctx = _ctx(book.tocUrl, {'book': book.toJs()});
    final r = source.ruleToc;
    final rule = AnalyzeRule(ctx);
    Object content;
    if (book.tocContent != null) {
      content = book.tocContent!;
      ctx.parsed = content;
      ctx.content = book.tocRaw;
    } else {
      content = await _load(book.tocUrl, ctx);
    }
    final visited = <String>{book.tocUrl, ctx.baseUrl};
    final out = <OnlineChapter>[];
    for (var p = 0; p < _maxPages; p++) {
      final list = await rule.getElements(r['chapterList'], content);
      for (var i = 0; i < list.length; i++) {
        final item = list[i];
        if (i % 40 == 39) await _yield();
        try {
          final title = (await rule.getString(r['chapterName'], item)).trim();
          if (title.isEmpty) continue;
          var url = await rule.getString(r['chapterUrl'], item, isUrl: true);
          final vol = (await rule.getString(r['isVolume'], item)).trim().toLowerCase();
          final isVolume = vol == 'true' || vol == '1' || vol == 'yes';
          if (url.isEmpty && !isVolume) url = ctx.baseUrl;
          out.add(OnlineChapter(title, url, isVolume: isVolume));
        } catch (_) {}
      }
      final next = (await rule.getStringList(r['nextTocUrl'], content, isUrl: true))
          .where((u) => !visited.contains(u))
          .toList();
      if (next.isEmpty) break;
      visited.add(next.first);
      content = await _load(next.first, ctx);
      visited.add(ctx.baseUrl);
    }
    return dedupeChapters(out);
  }

  /// 很多網站的目錄頁上面有一塊「最新章節」（倒過來排的最後幾章），下面才是完整目錄，
  /// 規則常常兩塊一起抓，變成開頭是「後記、25、24…」再接 1、2、3…。
  /// 同一個網址出現好幾次時只留最後一次（完整目錄裡的那個）。
  static List<OnlineChapter> dedupeChapters(List<OnlineChapter> list) {
    final last = <String, int>{};
    for (var i = 0; i < list.length; i++) {
      final c = list[i];
      if (c.isVolume || c.url.isEmpty) continue;
      last[c.url] = i;
    }
    if (last.length == list.where((c) => !c.isVolume && c.url.isNotEmpty).length) return list;
    return [
      for (var i = 0; i < list.length; i++)
        if (list[i].isVolume || list[i].url.isEmpty || last[list[i].url] == i) list[i],
    ];
  }

  // ---------- 正文 ----------

  Future<String> content(OnlineBook book, OnlineChapter ch, {String? nextChapterUrl}) async {
    if (ch.url.isEmpty) return '';
    final ctx = _ctx(ch.url, {
      'book': book.toJs(),
      'chapter': {'title': ch.title, 'url': ch.url},
      'title': ch.title,
    });
    final r = source.ruleContent;
    final rule = AnalyzeRule(ctx);
    var content = await _load(ch.url, ctx);
    final visited = <String>{ch.url, ctx.baseUrl};
    final parts = <String>[];
    // 規則最後是 @text 的話插圖會被丟掉（例如「#cont-body@p@text」，圖片在 <p><img></p> 裡）。
    // 同一塊再用 @html 拿一次，裡面有圖片就用 HTML 版（後面會把 <img> 變成插圖）。
    final textRule = r['content'] ?? '';
    final htmlRule = RegExp(r'@text\s*$').hasMatch(textRule) &&
            !textRule.contains('<js>') &&
            !textRule.toLowerCase().contains('@js:') &&
            !textRule.contains('##') &&
            !textRule.contains('||') &&
            !textRule.contains('&&')
        ? textRule.replaceFirst(RegExp(r'@text\s*$'), '@html')
        : null;
    for (var p = 0; p < _maxPages; p++) {
      var part = await rule.getString(textRule, content);
      if (htmlRule != null) {
        try {
          final html = await rule.getString(htmlRule, content);
          if (RegExp(r'<img\b', caseSensitive: false).hasMatch(html)) part = html;
        } catch (_) {}
      }
      parts.add(part);
      final next = (await rule.getStringList(r['nextContentUrl'], content, isUrl: true))
          .where((u) => !visited.contains(u) && u != nextChapterUrl)
          .toList();
      if (next.isEmpty) break;
      visited.add(next.first);
      content = await _load(next.first, ctx);
      visited.add(ctx.baseUrl);
    }
    var text = parts.join('\n');
    final replace = r['replaceRegex'];
    if (replace != null && replace.trim().isNotEmpty) {
      text = _applyReplace(text, replace.trim());
    }
    // 插圖：<img> 換成一行記號，轉成純文字後再變回「<img src="完整網址">」一行
    // （和閱讀一樣的寫法；閱讀器看到這一行就顯示圖片）
    text = text.replaceAllMapped(RegExp(r'<img\b[^>]*>', caseSensitive: false), (m) {
      final url = imageUrlOf(m[0]!, ctx.baseUrl);
      return url == null ? '' : '\n⟦IMG:$url⟧\n';
    });
    text = htmlToText(text).replaceAllMapped(RegExp(r'^⟦IMG:(.+?)⟧$', multiLine: true), (m) => '<img src="${m[1]}">');
    // 第一行就是章名：拿掉（閱讀器會另外顯示章名）
    final lines = text.split('\n');
    if (lines.isNotEmpty && _same(lines.first, ch.title)) {
      text = lines.skip(1).join('\n');
    }
    return text;
  }

  /// `<img>` 標籤的圖片網址（完整網址）。延遲載入的網站真正的圖在 data-src 之類的屬性，
  /// src 只是一張「載入中」的小圖。
  static String? imageUrlOf(String tag, String baseUrl) {
    String? attr(String name) {
      final m = RegExp('\\b$name\\s*=\\s*(["\'])(.*?)\\1', caseSensitive: false).firstMatch(tag) ??
          RegExp('\\b$name\\s*=\\s*([^\\s>"\']+)', caseSensitive: false).firstMatch(tag);
      if (m == null) return null;
      final v = (m.groupCount >= 2 ? m[2] : m[1])!.trim();
      return v.isEmpty ? null : v;
    }

    final src = attr('data-src') ?? attr('data-original') ?? attr('data-lazy-src') ?? attr('_src') ?? attr('src');
    if (src == null || src.startsWith('data:')) return null;
    final clean = src.replaceAll('&amp;', '&');
    try {
      return Uri.parse(baseUrl).resolve(clean).toString();
    } catch (_) {
      return clean.startsWith('http') ? clean : null;
    }
  }

  static String _applyReplace(String text, String rule) {
    var r = rule;
    for (final part in r.split('\n')) {
      var p = part.trim();
      if (p.isEmpty) continue;
      if (p.startsWith('##')) p = p.substring(2);
      final seg = p.split('##');
      text = AnalyzeRule.replaceRegex(
        text,
        seg[0],
        seg.length > 1 ? seg[1] : '',
        firstOnly: seg.length > 2,
      );
    }
    return text;
  }

  /// 讓出主執行緒一下：規則計算是一連串的 microtask，不讓出的話畫面和觸控都會卡住。
  static Future<void> _yield() => Future<void>.delayed(Duration.zero);

  static bool _same(String a, String b) {
    String n(String s) => s.replaceAll(RegExp(r'[\s　]'), '');
    return n(a).isNotEmpty && n(a) == n(b);
  }

  static bool _matches(String pattern, String url) {
    try {
      return RegExp(pattern).hasMatch(url);
    } catch (_) {
      return false;
    }
  }

  static String _cleanName(String s) => s.replaceAll(RegExp(r'\s+'), ' ').trim();

  /// 是一整頁 HTML（規則沒對到東西時的結果），不是書名、簡介。
  static bool _looksLikePage(String s) {
    final t = s.trimLeft().toLowerCase();
    return t.startsWith('<!doctype') || t.startsWith('<html') || t.contains('<head>') || t.contains('</head>');
  }

  static String _cleanAuthor(String s) => s
      .replaceAll(RegExp(r'^\s*(作\s*者|author)\s*[:：]\s*', caseSensitive: false), '')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
}
