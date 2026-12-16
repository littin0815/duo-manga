/// 「閱讀」（Legado）書源規則的解析器。
///
/// 一條規則可以是：
/// - 閱讀的 JSoup 寫法：`class.item.0@tag.a@href`（`@` 分段，最後一段是要取的內容）
/// - `@css:選擇器@內容`
/// - JSONPath：`$.data.list[*]`、`@json:…`，字串裡的 `{$.id}`
/// - XPath：`//div[@class='x']/a/@href`、`@XPath:…`
/// - 組合：`a||b`（第一個有結果的）、`a&&b`（全部接起來）、`a%%b`（交錯）
/// - 正則淨化：`規則##正則##取代`、`###` 結尾只換第一個
/// - `@put:{…}`、`@get:{…}`、`{{…}}` 範本
/// - `<js>…</js>`、`@js:…`：交給 [RuleContext.js]
///
/// 這個檔案不依賴 Flutter，可以單獨用 dart 測試。
library;

import 'dart:convert';

import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as hp;

import 'json_path.dart';
import 'xpath.dart';

/// 執行一段書源 JS：[result] 是目前的結果，回傳 JS 最後一個運算式的值。
typedef SourceJsRunner = Future<Object?> Function(
  String code,
  Object? result,
  RuleContext ctx,
);

class RuleContext {
  RuleContext({
    required this.baseUrl,
    this.js,
    Map<String, String>? vars,
    Map<String, Object?>? jsVars,
  })  : vars = vars ?? {},
        jsVars = jsVars ?? {};

  /// 相對網址的基準（這一頁的網址）。
  String baseUrl;

  final SourceJsRunner? js;

  /// `@put` / `@get` / `java.put` / `java.get` 共用的變數。
  final Map<String, String> vars;

  /// 給 JS 的其他變數（book、chapter、key、page、title…）。
  final Map<String, Object?> jsVars;

  /// 目前在解析的整頁內容（給 JS 的 `src`、`java.getString` 用）。
  Object? content;

  /// [content] 解析後的結果（JSON 物件或 HTML 文件）。JS 拿到的 `result` 是整頁時，
  /// 和閱讀一樣給原本的文字（書源常常自己 `JSON.parse(result)`）。
  Object? parsed;
}

class RuleError implements Exception {
  RuleError(this.message);
  final String message;
  @override
  String toString() => message;
}

enum _Want { string, elements }

class AnalyzeRule {
  AnalyzeRule(this.ctx);

  final RuleContext ctx;

  // ---------- 對外 ----------

  /// 取一個字串（多個結果用換行接起來）。[isUrl] 時只取第一個並轉成絕對網址。
  Future<String> getString(String? rule, Object? content, {bool isUrl = false}) async {
    if (rule == null || rule.trim().isEmpty) return '';
    final list = (await _run(rule, content, _Want.string)).map(_str).toList();
    if (isUrl) {
      final first = list.firstWhere((s) => s.trim().isNotEmpty, orElse: () => '');
      return absoluteUrl(ctx.baseUrl, first.trim());
    }
    return list.join('\n');
  }

  Future<List<String>> getStringList(String? rule, Object? content, {bool isUrl = false}) async {
    if (rule == null || rule.trim().isEmpty) return const [];
    final list = [
      for (final v in await _run(rule, content, _Want.string))
        for (final s in _str(v).split('\n'))
          if (s.trim().isNotEmpty) s.trim(),
    ];
    return isUrl ? [for (final s in list) absoluteUrl(ctx.baseUrl, s)] : list;
  }

  /// 取一串元素（HTML 元素或 JSON 節點），給列表規則用。
  Future<List<Object>> getElements(String? rule, Object? content) async {
    if (rule == null || rule.trim().isEmpty) return const [];
    var r = rule.trim();
    var reverse = false;
    if (r.startsWith('-')) {
      reverse = true;
      r = r.substring(1);
    } else if (r.startsWith('+')) {
      r = r.substring(1);
    }
    final list = [
      for (final v in await _run(r, content, _Want.elements))
        if (v != null) v,
    ];
    return reverse ? list.reversed.toList() : list;
  }

  /// 取單一元素（書籍資訊的 init 規則用）。
  Future<Object?> getElement(String? rule, Object? content) async {
    final list = await getElements(rule, content);
    return list.isEmpty ? null : list.first;
  }

  // ---------- 主流程 ----------

  static final _put = RegExp(r'@put:(\{[^}]+?\})', caseSensitive: false);
  static final _get = RegExp(r'@get:\{([^}]+?)\}', caseSensitive: false);
  static final _jsPart = RegExp(r'<js>([\s\S]*?)</js>|@js:([\s\S]*)', caseSensitive: false);

  /// `@put:{…}` 的內容：閱讀接受 key 沒有引號、中間有換行的寫法（`{n:"規則", a:"規則"}`），
  /// 標準 JSON 解析不了，先補上引號再解析。
  static Map<String, String> _lenientMap(String text) {
    Map<String, String> conv(Object? m) =>
        m is Map ? {for (final e in m.entries) e.key.toString(): e.value?.toString() ?? ''} : {};
    try {
      return conv(jsonDecode(text));
    } catch (_) {}
    try {
      final fixed = text.replaceAllMapped(
        RegExp(r'''([{,]\s*)([A-Za-z_$][\w$]*)\s*:'''),
        (m) => '${m[1]}"${m[2]}":',
      );
      return conv(jsonDecode(fixed.replaceAll("'", '"')));
    } catch (_) {}
    // 最後手段：一個一個抓 key:"value"
    final out = <String, String>{};
    for (final m in RegExp(r'''["']?([\w$]+)["']?\s*:\s*"((?:[^"\\]|\\.)*)"''').allMatches(text)) {
      out[m[1]!] = m[2]!.replaceAll(r'\"', '"');
    }
    return out;
  }

  Future<List<Object?>> _run(String rule, Object? content, _Want want) async {
    var r = rule;
    // @put:{"k":"規則"}
    for (final m in _put.allMatches(r).toList()) {
      final map = _lenientMap(m.group(1)!);
      for (final e in map.entries) {
        try {
          ctx.vars[e.key] = await getString(e.value, content);
        } catch (_) {
          ctx.vars[e.key] = '';
        }
      }
    }
    r = r.replaceAll(_put, '');
    // 整條規則只有 @get:{…}：直接是存起來的值（不要再當規則跑）
    if (r.trim().isNotEmpty && r.replaceAll(_get, '').trim().isEmpty) {
      final v = r.replaceAllMapped(_get, (m) => ctx.vars[m.group(1)!.trim()] ?? '').trim();
      if (v.isEmpty) return const [];
      return [v];
    }
    final hadRule = r.trim().isNotEmpty;
    r = r.replaceAllMapped(_get, (m) => ctx.vars[m.group(1)!.trim()] ?? '');
    // 規則換完變數之後變成空的：沒有結果（不是整頁）
    if (hadRule && r.trim().isEmpty) return const [];

    // 拆成「規則 / JS」一段一段，依序執行
    final steps = <(bool, String)>[];
    var last = 0;
    for (final m in _jsPart.allMatches(r)) {
      if (m.start > last) steps.add((false, r.substring(last, m.start)));
      steps.add((true, m.group(1) ?? m.group(2) ?? ''));
      last = m.end;
    }
    if (last < r.length) steps.add((false, r.substring(last)));

    List<Object?> cur = [content];
    var first = true;
    for (final (isJs, text) in steps) {
      if (isJs) {
        final js = ctx.js;
        if (js == null) throw RuleError('這個書源需要 JS');
        final input = first
            ? content
            : want == _Want.string
                ? cur.map(_str).join('\n')
                : (cur.length == 1 ? cur.first : cur);
        final res = await js(text, input, ctx);
        cur = _fromJs(res, want);
      } else {
        if (text.trim().isEmpty) continue;
        final input = first ? content : (cur.length == 1 ? cur.first : cur.map(_str).join('\n'));
        cur = await _plain(text.trim(), input, want);
      }
      first = false;
    }
    return cur;
  }

  List<Object?> _fromJs(Object? res, _Want want) {
    if (res == null) return const [];
    if (res is List) {
      return want == _Want.string ? [for (final v in res) _str(v)] : [for (final v in res) v];
    }
    return [want == _Want.string ? _str(res) : res];
  }

  static final _template = RegExp(r'\{\{([\s\S]*?)\}\}');
  static final _jsonTemplate = RegExp(r'\{(\$\.[^{}]+?)\}');

  Future<List<Object?>> _plain(String rule, Object? content, _Want want) async {
    // {{…}} 範本：裡面是規則（@、$.、//開頭）或 JS
    if (want == _Want.string && rule.contains('{{')) {
      final buf = StringBuffer();
      var last = 0;
      for (final m in _template.allMatches(rule)) {
        buf.write(rule.substring(last, m.start));
        final inner = m.group(1)!.trim();
        if (_isRule(inner)) {
          buf.write(await getString(inner, content));
        } else {
          final js = ctx.js;
          if (js == null) throw RuleError('這個書源需要 JS');
          buf.write(_str(await js(inner, content, ctx)));
        }
        last = m.end;
      }
      buf.write(rule.substring(last));
      return [buf.toString()];
    }
    // JSON 字串範本：https://x/{$.id}.html
    if (want == _Want.string && _jsonTemplate.hasMatch(rule) && !rule.trimLeft().startsWith(r'$')) {
      final json = _asJson(content);
      return [
        rule.replaceAllMapped(_jsonTemplate, (m) {
          final v = JsonPath.read(json, m.group(1)!);
          return v.isEmpty ? '' : _str(v.first);
        }),
      ];
    }

    final (op, parts) = _splitOps(rule);
    if (parts.length == 1) return _single(parts.first, content, want);
    final results = <List<Object?>>[];
    for (final p in parts) {
      final r = await _single(p, content, want);
      if (op == '||') {
        if (r.any((v) => v != null && _str(v).trim().isNotEmpty)) return r;
        continue;
      }
      results.add(r);
    }
    if (op == '||') return const [];
    if (op == '&&') return [for (final r in results) ...r];
    // %%：交錯
    final out = <Object?>[];
    final maxLen = results.fold<int>(0, (m, r) => r.length > m ? r.length : m);
    for (var i = 0; i < maxLen; i++) {
      for (final r in results) {
        if (i < r.length) out.add(r[i]);
      }
    }
    return out;
  }

  static bool _isRule(String s) =>
      s.startsWith('@') || s.startsWith(r'$.') || s.startsWith(r'$[') || s.startsWith('//');

  /// 依最外層的 && / || / %% 拆開（括號、引號裡的不算）。
  static (String, List<String>) _splitOps(String rule) {
    String? op;
    final parts = <String>[];
    var depth = 0;
    var start = 0;
    String? quote;
    for (var i = 0; i < rule.length - 1; i++) {
      final c = rule[i];
      if (quote != null) {
        if (c == quote) quote = null;
        continue;
      }
      if (c == "'" || c == '"') {
        // 只在 [] 裡把引號當成字串（CSS 屬性、JSONPath 過濾）
        if (depth > 0) quote = c;
        continue;
      }
      if (c == '[' || c == '(') {
        depth++;
        continue;
      }
      if (c == ']' || c == ')') {
        depth--;
        continue;
      }
      if (depth != 0) continue;
      final two = rule.substring(i, i + 2);
      if (two == '&&' || two == '||' || two == '%%') {
        if (op != null && op != two) continue;
        op = two;
        parts.add(rule.substring(start, i));
        start = i + 2;
        i++;
      }
    }
    parts.add(rule.substring(start));
    return (op ?? '', [for (final p in parts) if (p.trim().isNotEmpty) p.trim()]);
  }

  Future<List<Object?>> _single(String rule, Object? content, _Want want) async {
    // ##正則##取代###
    var base = rule;
    String? regex;
    var replacement = '';
    var firstOnly = false;
    final idx = rule.indexOf('##');
    if (idx >= 0) {
      base = rule.substring(0, idx);
      final rest = rule.substring(idx + 2);
      final parts = rest.split('##');
      regex = parts[0];
      if (parts.length > 1) replacement = parts[1];
      if (parts.length > 2) firstOnly = true;
    }
    base = base.trim();

    List<Object?> values;
    if (base.isEmpty) {
      values = [content];
    } else if (base.startsWith('@css:') || base.startsWith('@CSS:')) {
      values = _css(base.substring(5).trim(), content, want);
    } else if (base.startsWith('@json:') || base.startsWith(r'$.') || base.startsWith(r'$[')) {
      values = _json(base, content, want);
    } else if (base.startsWith('@XPath:') || base.startsWith('@xpath:') || base.startsWith('/')) {
      values = XPath.evaluate(_dom(content), base);
      if (want == _Want.string) values = [for (final v in values) _str(v)];
    } else if (base.startsWith(':')) {
      values = _allInOne(base.substring(1), content, want);
    } else {
      if (base.startsWith('@@')) base = base.substring(2);
      values = _jsoup(base, content, want);
    }

    if (want == _Want.string && regex != null && regex.isNotEmpty) {
      values = [
        for (final v in values) replaceRegex(_str(v), regex, replacement, firstOnly: firstOnly),
      ];
    }
    return values;
  }

  // ---------- 各種寫法 ----------

  List<Object?> _json(String rule, Object? content, _Want want) {
    final json = _asJson(content);
    final res = JsonPath.read(json, rule);
    if (want == _Want.elements) {
      // 讀到的是陣列：展開成一個一個項目
      if (res.length == 1 && res.first is List) return List<Object?>.from(res.first as List);
      return res;
    }
    return [
      for (final v in res)
        if (v is List) ...v.map(_str) else if (v != null) _str(v),
    ];
  }

  /// `:正則`：整頁比對，第一個群組當結果（簡化版）。
  List<Object?> _allInOne(String regex, Object? content, _Want want) {
    final text = _str(content);
    final re = RegExp(regex);
    if (want == _Want.elements) {
      return [
        for (final m in re.allMatches(text))
          {for (var g = 0; g <= m.groupCount; g++) '\$$g': m.group(g) ?? ''},
      ];
    }
    return [for (final m in re.allMatches(text)) m.groupCount >= 1 ? m.group(1) : m.group(0)];
  }

  List<Object?> _css(String rule, Object? content, _Want want) {
    final node = _dom(content);
    if (want == _Want.elements) return _cssSelect(node, rule);
    final at = rule.lastIndexOf('@');
    final sel = at < 0 ? rule : rule.substring(0, at).trim();
    final what = at < 0 ? 'text' : rule.substring(at + 1).trim();
    final els = sel.isEmpty ? [node] : _cssSelect(node, sel);
    return [for (final e in els) ..._contentOf(e, what)];
  }

  /// 閱讀的 JSoup 寫法：`class.a.0@tag.b@text`。
  List<Object?> _jsoup(String rule, Object? content, _Want want) {
    // 字串內容是 JSON、規則看起來像欄位名稱：當成 JSON 讀
    final json = _maybeJson(content);
    if (json != null && !rule.contains('.') && !rule.contains('@') && json is Map) {
      final v = json[rule];
      if (want == _Want.elements) return v is List ? List<Object?>.from(v) : [v];
      return v == null ? const [] : [_str(v)];
    }
    final segs = _splitAt(rule);
    final elementSegs = want == _Want.string ? segs.sublist(0, segs.length - 1) : segs;
    List<dom.Node> els = [_dom(content)];
    for (final s in elementSegs) {
      els = [for (final e in els) ..._select(e, s)];
    }
    if (want == _Want.elements) return els;
    return [for (final e in els) ..._contentOf(e, segs.last)];
  }

  static List<String> _splitAt(String rule) {
    final out = <String>[];
    var depth = 0;
    var start = 0;
    String? quote;
    for (var i = 0; i < rule.length; i++) {
      final c = rule[i];
      if (quote != null) {
        if (c == quote) quote = null;
        continue;
      }
      if ((c == "'" || c == '"') && depth > 0) {
        quote = c;
      } else if (c == '[' || c == '(') {
        depth++;
      } else if (c == ']' || c == ')') {
        depth--;
      } else if (c == '@' && depth == 0) {
        out.add(rule.substring(start, i));
        start = i + 1;
      }
    }
    out.add(rule.substring(start));
    return [for (final s in out) if (s.trim().isNotEmpty) s.trim()];
  }

  static final _bracketIndex = RegExp(r'^(.*?)\[(!?[-\d:,\s]+)\]$');
  static final _types = {'class', 'id', 'tag', 'text', 'children'};

  /// 一段選擇：type.name.index、type.name!排除、或直接是 CSS 選擇器。
  List<dom.Node> _select(dom.Node node, String seg) {
    var s = seg;
    String? index;
    final bm = _bracketIndex.firstMatch(s);
    if (bm != null) {
      s = bm.group(1)!;
      index = bm.group(2)!;
    }
    final dot = s.indexOf('.');
    final type = dot < 0 ? s : s.substring(0, dot);
    List<dom.Node> found;
    if (_types.contains(type)) {
      var rest = dot < 0 ? '' : s.substring(dot + 1);
      String name;
      if (type == 'children') {
        name = '';
        if (index == null && rest.isNotEmpty) index = rest;
      } else {
        // name.0、name.-1、name!0、name.0:3
        final ex = rest.indexOf('!');
        if (ex >= 0) {
          name = rest.substring(0, ex);
          index ??= '!${rest.substring(ex + 1)}';
        } else {
          final m = RegExp(r'^(.*?)\.(-?\d+(?::-?\d+)*)$').firstMatch(rest);
          if (m != null) {
            name = m.group(1)!;
            index ??= m.group(2)!;
          } else {
            name = rest;
          }
        }
        // 和閱讀一樣只看第二段（class.odd.tag.a.0 等於 class.odd.0）
        if (type != 'text') name = name.split('.').first;
      }
      // jsoup 的 getElementsByXxx 會包含自己
      found = switch (type) {
        'class' => _byClass(node, name),
        'id' => _self(node).where((e) => e.id == name).toList(),
        'tag' => _self(node).where((e) => e.localName == name.toLowerCase()).toList(),
        'text' => _self(node)
            .where((e) => e.nodes.whereType<dom.Text>().any((t) => t.text.contains(name)))
            .toList(),
        _ => node is dom.Element
            ? List<dom.Node>.from(node.children)
            : node is dom.Document
                ? List<dom.Node>.from(node.children)
                : <dom.Node>[],
      };
    } else {
      // 閱讀也接受 CSS 後面直接接索引：a.0、li.-1、p!0、div.1:3
      if (index == null) {
        final m = RegExp(r'^(.+?)(?:\.(-?\d+(?::-?\d+)*)|!(-?\d+(?::-?\d+)*))$').firstMatch(s);
        if (m != null) {
          s = m.group(1)!;
          index = m.group(2) ?? '!${m.group(3)}';
        }
      }
      found = _cssSelect(node, s);
    }
    return index == null ? found : _pick(found, index);
  }

  static List<dom.Element> _byClass(dom.Node node, String name) {
    final classes = name.trim().split(RegExp(r'\s+')).where((c) => c.isNotEmpty).toList();
    return _self(node)
        .where((e) => classes.every((c) => e.classes.contains(c)))
        .toList();
  }

  /// 自己（如果是元素）加上所有子孫元素。
  static List<dom.Element> _self(dom.Node n) => [if (n is dom.Element) n, ..._desc(n)];

  /// 套用索引：`0`、`-1`、`0:3`、`1,3`、`!0`（排除）。
  static List<T> _pick<T>(List<T> list, String spec) {
    var s = spec.trim();
    final exclude = s.startsWith('!');
    if (exclude) s = s.substring(1);
    final picked = <int>[];
    for (final part in s.split(RegExp(r'[,，]'))) {
      final p = part.trim();
      if (p.isEmpty) continue;
      if (p.contains(':')) {
        final ab = p.split(':');
        var a = int.tryParse(ab[0].trim()) ?? 0;
        var b = int.tryParse(ab.length > 1 ? ab[1].trim() : '') ?? list.length - 1;
        if (a < 0) a += list.length;
        if (b < 0) b += list.length;
        if (a <= b) {
          for (var i = a; i <= b; i++) {
            picked.add(i);
          }
        } else {
          for (var i = a; i >= b; i--) {
            picked.add(i);
          }
        }
      } else {
        var k = int.tryParse(p);
        if (k == null) continue;
        if (k < 0) k += list.length;
        picked.add(k);
      }
    }
    if (exclude) {
      final ex = picked.toSet();
      return [for (var i = 0; i < list.length; i++) if (!ex.contains(i)) list[i]];
    }
    return [for (final i in picked) if (i >= 0 && i < list.length) list[i]];
  }

  static List<dom.Element> _desc(dom.Node n) {
    final out = <dom.Element>[];
    void walk(dom.Node x) {
      for (final c in x.nodes) {
        if (c is dom.Element) {
          out.add(c);
          walk(c);
        }
      }
    }

    walk(n);
    return out;
  }

  /// CSS 選擇，另外處理 jsoup 才有的 `:eq(n)`、`:contains(x)`、`:lt(n)`、`:gt(n)`。
  /// CSS 選擇（給書源 JS 的 Jsoup 模擬用）。
  static List<dom.Node> cssSelect(dom.Node node, String sel) {
    try {
      return _cssSelect(node, sel);
    } catch (_) {
      return const [];
    }
  }

  static List<dom.Node> _cssSelect(dom.Node node, String sel) {
    // jsoup 接受 [property$=og:title] 這種沒加引號、裡面有冒號的屬性值；這裡的解析器不行，補上引號
    sel = sel.replaceAllMapped(
      RegExp(r'''\[\s*([\w:-]+)\s*([~|^$*]?=)\s*([^\]"'\s][^\]"']*?)\s*\]'''),
      (m) => '[${m[1]}${m[2]}"${m[3]}"]',
    );
    final m =RegExp(r'^(.*?):(eq|lt|gt|contains|containsOwn)\(([^)]*)\)(.*)$').firstMatch(sel);
    if (m != null) {
      final before = m.group(1)!.trim();
      final arg = m.group(3)!.trim().replaceAll(RegExp(r'''^['"]|['"]$'''), '');
      var list = before.isEmpty ? <dom.Node>[node] : _cssSelect(node, before);
      final els = list.whereType<dom.Element>().toList();
      List<dom.Node> filtered;
      switch (m.group(2)) {
        case 'eq':
          final k = int.tryParse(arg) ?? 0;
          final i = k < 0 ? els.length + k : k;
          filtered = i >= 0 && i < els.length ? [els[i]] : [];
        case 'lt':
          final k = int.tryParse(arg) ?? 0;
          filtered = els.take(k.clamp(0, els.length)).toList();
        case 'gt':
          final k = int.tryParse(arg) ?? 0;
          filtered = els.skip((k + 1).clamp(0, els.length)).toList();
        case 'contains':
          filtered = els.where((e) => e.text.contains(arg)).toList();
        default:
          filtered = els
              .where((e) => e.nodes.whereType<dom.Text>().any((t) => t.text.contains(arg)))
              .toList();
      }
      final rest = m.group(4)!.trim();
      if (rest.isEmpty) return filtered;
      return [for (final e in filtered) ..._cssSelect(e, rest.startsWith('>') ? ':scope $rest' : rest)];
    }
    try {
      if (node is dom.Element) {
        if (sel.startsWith(':scope')) {
          final rest = sel.substring(6).trim();
          if (rest.startsWith('>')) {
            final child = rest.substring(1).trim();
            return [
              for (final c in node.children)
                if (_matches(c, child)) c,
            ];
          }
        }
        // jsoup 的 select 會包含自己
        final found = node.querySelectorAll(sel);
        if (node.parent != null && _matches(node, sel)) return [node, ...found];
        return found;
      }
      if (node is dom.Document) return node.querySelectorAll(sel);
      if (node is dom.DocumentFragment) return node.querySelectorAll(sel);
    } catch (_) {}
    return const [];
  }

  static bool _matches(dom.Element e, String sel) {
    try {
      final p = e.parent;
      if (p == null) return false;
      return p.querySelectorAll(sel).contains(e);
    } catch (_) {
      return false;
    }
  }

  /// 最後一段：要取元素的什麼。
  static List<String> _contentOf(dom.Node n, String what) {
    if (n is! dom.Element) {
      if (n is dom.Document) {
        final b = n.documentElement;
        return b == null ? const [] : _contentOf(b, what);
      }
      return [n.text ?? ''];
    }
    switch (what) {
      case 'text':
        return [_collapse(n.text)];
      case 'textNodes':
        return [
          n.nodes
              .whereType<dom.Text>()
              .map((t) => t.text.trim())
              .where((t) => t.isNotEmpty)
              .join('\n'),
        ];
      case 'ownText':
        return [n.nodes.whereType<dom.Text>().map((t) => t.text).join().trim()];
      case 'html':
        final c = n.clone(true);
        for (final s in c.querySelectorAll('script, style')) {
          s.remove();
        }
        return [c.innerHtml];
      case 'all':
        return [n.outerHtml];
      default:
        final v = n.attributes[what];
        return v == null ? const [] : [v];
    }
  }

  // ---------- 工具 ----------

  /// 把內容變成 DOM 節點。
  static dom.Node _dom(Object? content) {
    if (content is dom.Node) return content;
    final s = content is String ? content : _str(content);
    return hp.parse(s);
  }

  static Object? _maybeJson(Object? content) {
    if (content is Map || content is List) return content;
    if (content is String) {
      final t = content.trimLeft();
      if (t.startsWith('{') || t.startsWith('[')) {
        try {
          return jsonDecode(content);
        } catch (_) {}
      }
    }
    return null;
  }

  static Object? _asJson(Object? content) {
    final j = _maybeJson(content);
    if (j != null) return j;
    if (content is dom.Element) return _maybeJson(content.text);
    return null;
  }

  static String _collapse(String s) => s.replaceAll(RegExp(r'[ \t\r\n\f]+'), ' ').trim();

  static String _str(Object? v) {
    if (v == null) return '';
    if (v is String) return v;
    if (v is dom.Element) return _collapse(v.text);
    if (v is dom.Document) return v.outerHtml;
    if (v is dom.Node) return v.text ?? '';
    if (v is double && v == v.roundToDouble() && v.abs() < 1e15) return v.toInt().toString();
    if (v is Map || v is List) return jsonEncode(v);
    return v.toString();
  }

  /// 給外部用：把任何結果變成字串。
  static String stringify(Object? v) => _str(v);

  /// 給外部用：預先把 HTML 解析好，同一頁不用重複解析。
  static Object parseContent(String body) {
    final j = _maybeJson(body);
    if (j != null) return j;
    return hp.parse(body);
  }

  /// `##` 正則淨化。
  static String replaceRegex(String s, String regex, String replacement, {bool firstOnly = false}) {
    try {
      final re = RegExp(regex, multiLine: true);
      final rep = replacement.replaceAllMapped(RegExp(r'\$(\d)'), (m) => '\u0000${m.group(1)}');
      String sub(Match m) => rep.replaceAllMapped(RegExp('\u0000(\\d)'), (g) {
            final k = int.parse(g.group(1)!);
            return k <= m.groupCount ? (m.group(k) ?? '') : '';
          });
      if (firstOnly) {
        final m = re.firstMatch(s);
        return m == null ? '' : sub(m);
      }
      return s.replaceAllMapped(re, sub);
    } catch (_) {
      return s;
    }
  }

  /// 相對網址轉成絕對網址（保留後面的 `,{選項}`）。
  static String absoluteUrl(String base, String url) {
    if (url.isEmpty) return url;
    final opt = url.indexOf(RegExp(r',\s*\{'));
    final main = opt < 0 ? url : url.substring(0, opt);
    final tail = opt < 0 ? '' : url.substring(opt);
    if (main.startsWith('http://') || main.startsWith('https://') || main.startsWith('data:')) {
      return url;
    }
    try {
      final b = Uri.parse(base.split(RegExp(r',\s*\{')).first.split('#').first);
      return b.resolve(main.trim()).toString() + tail;
    } catch (_) {
      return url;
    }
  }
}

/// 把章節正文的 HTML 轉成一行一段的純文字。
String htmlToText(String html) {
  var s = html;
  if (!s.contains('<') && !s.contains('&')) return _cleanLines(s);
  s = s.replaceAll(RegExp(r'<(script|style)[\s\S]*?</\1>', caseSensitive: false), '');
  s = s.replaceAll(RegExp(r'<br\s*/?>|</p>|<p[^>]*>|</div>|<div[^>]*>|</h\d>|</li>', caseSensitive: false), '\n');
  final frag = hp.parseFragment(s);
  return _cleanLines(frag.text ?? '');
}

String _cleanLines(String s) {
  return s
      .split(RegExp(r'\r?\n'))
      .map((l) => l.replaceAll(RegExp(r'^[\s　 ]+|[\s　 ]+$'), ''))
      .where((l) => l.isNotEmpty)
      .join('\n');
}
