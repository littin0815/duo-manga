/// 「閱讀」書源用到的 XPath 子集，直接跑在 package:html 的 DOM 上。
///
/// 支援：`/`、`//`、`*`、`.`、`..`、`@屬性`、`text()`、`string()`、`|`，
/// 條件 `[n]`、`[last()]`、`[last()-n]`、`[position()<n]`、`[@a]`、`[@a='v']`、
/// `[@a!='v']`、`[contains(@a,'v')]`、`[starts-with(@a,'v')]`、`[text()='v']`、
/// `[contains(text(),'v')]`、`[not(...)]`，以及用 and / or 連起來的條件。
/// 和 JsoupXpath 一樣，開頭的 `/`、`//` 都從目前的節點算起。
library;

import 'package:html/dom.dart' as dom;

class XPath {
  XPath._();

  /// 結果是 [dom.Element] 或 [String]（屬性、文字）。
  static List<Object> evaluate(dom.Node context, String expr) {
    var e = expr.trim();
    if (e.startsWith('@XPath:') || e.startsWith('@xpath:')) e = e.substring(7).trim();
    final out = <Object>[];
    for (final path in _splitTop(e, '|')) {
      out.addAll(_path(context, path.trim()));
    }
    return out;
  }

  static List<Object> _path(dom.Node context, String path) {
    final steps = _steps(path);
    List<Object> cur = [context];
    for (final (axis, step) in steps) {
      final next = <Object>[];
      final seen = <Object>{};
      for (final node in cur) {
        if (node is! dom.Node) continue;
        for (final r in _step(node, axis, step)) {
          if (r is String || seen.add(r)) next.add(r);
        }
      }
      cur = next;
    }
    return [for (final n in cur) if (n is! dom.Document) n];
  }

  /// 拆成 (軸, 步驟)；軸是 '/'（子）或 '//'（子孫）。
  static List<(String, String)> _steps(String path) {
    final out = <(String, String)>[];
    var i = 0;
    var axis = '/';
    if (!path.startsWith('/')) axis = '/';
    while (i < path.length) {
      if (path.startsWith('//', i)) {
        axis = '//';
        i += 2;
        continue;
      }
      if (path[i] == '/') {
        axis = '/';
        i++;
        continue;
      }
      // 讀一步，直到最外層的 /
      final start = i;
      var depth = 0;
      String? quote;
      while (i < path.length) {
        final c = path[i];
        if (quote != null) {
          if (c == quote) quote = null;
        } else if (c == "'" || c == '"') {
          quote = c;
        } else if (c == '[' || c == '(') {
          depth++;
        } else if (c == ']' || c == ')') {
          depth--;
        } else if (c == '/' && depth == 0) {
          break;
        }
        i++;
      }
      out.add((axis, path.substring(start, i).trim()));
      axis = '/';
    }
    return out;
  }

  static List<Object> _step(dom.Node node, String axis, String step) {
    if (step == '.' ) return [node];
    if (step == '..') return node.parent == null ? const [] : [node.parent!];
    if (step.startsWith('@')) {
      final name = step.substring(1);
      final els = axis == '//' ? [if (node is dom.Element) node, ..._descEls(node)] : [node];
      return [
        for (final e in els)
          if (e is dom.Element)
            if (name == '*')
              ...e.attributes.values
            else if (e.attributes[name] != null)
              e.attributes[name]!,
      ];
    }
    if (step == 'text()') {
      final nodes = axis == '//' ? _descAll(node) : node.nodes;
      return [
        for (final n in nodes)
          if (n is dom.Text && n.text.trim().isNotEmpty) n.text.trim(),
      ];
    }
    if (step == 'string()' || step == 'html()' || step == 'outerHtml()') {
      if (node is! dom.Element) return [node.text ?? ''];
      return switch (step) {
        'html()' => [node.innerHtml],
        'outerHtml()' => [node.outerHtml],
        _ => [_collapse(node.text)],
      };
    }
    // 名稱加條件
    final b = step.indexOf('[');
    final name = (b < 0 ? step : step.substring(0, b)).trim().toLowerCase();
    final preds = b < 0 ? const <String>[] : _preds(step.substring(b));
    final base = axis == '//' ? _descEls(node) : node.children;
    var list = [
      for (final e in base)
        if (name == '*' || name == 'node()' || e.localName == name) e,
    ];
    for (final p in preds) {
      list = _applyPred(list, p);
    }
    return list;
  }

  static List<String> _preds(String s) {
    final out = <String>[];
    var depth = 0;
    var start = -1;
    String? quote;
    for (var i = 0; i < s.length; i++) {
      final c = s[i];
      if (quote != null) {
        if (c == quote) quote = null;
        continue;
      }
      if (c == "'" || c == '"') {
        quote = c;
      } else if (c == '[') {
        if (depth == 0) start = i + 1;
        depth++;
      } else if (c == ']') {
        depth--;
        if (depth == 0 && start >= 0) out.add(s.substring(start, i).trim());
      }
    }
    return out;
  }

  static List<dom.Element> _applyPred(List<dom.Element> list, String p) {
    final n = int.tryParse(p);
    if (n != null) return n >= 1 && n <= list.length ? [list[n - 1]] : const [];
    final last = RegExp(r'^last\(\)\s*(?:-\s*(\d+))?$').firstMatch(p);
    if (last != null) {
      final k = list.length - 1 - int.parse(last.group(1) ?? '0');
      return k >= 0 && k < list.length ? [list[k]] : const [];
    }
    final pos = RegExp(r'^position\(\)\s*(<=|>=|<|>|=|!=)\s*(\d+)$').firstMatch(p);
    if (pos != null) {
      final v = int.parse(pos.group(2)!);
      return [
        for (var i = 0; i < list.length; i++)
          if (_cmpNum(i + 1, pos.group(1)!, v)) list[i],
      ];
    }
    return [for (final e in list) if (_test(e, p)) e];
  }

  static bool _cmpNum(int a, String op, int b) => switch (op) {
        '<' => a < b,
        '<=' => a <= b,
        '>' => a > b,
        '>=' => a >= b,
        '=' => a == b,
        '!=' => a != b,
        _ => false,
      };

  static bool _test(dom.Element e, String p) {
    p = p.trim();
    final ors = _splitWord(p, ' or ');
    if (ors.length > 1) return ors.any((s) => _test(e, s));
    final ands = _splitWord(p, ' and ');
    if (ands.length > 1) return ands.every((s) => _test(e, s));
    if (p.startsWith('(') && p.endsWith(')')) return _test(e, p.substring(1, p.length - 1));
    final not = RegExp(r'^not\((.*)\)$').firstMatch(p);
    if (not != null) return !_test(e, not.group(1)!);
    final fn = RegExp(r'''^(contains|starts-with|ends-with)\(\s*([^,]+?)\s*,\s*(['"])(.*)\3\s*\)$''')
        .firstMatch(p);
    if (fn != null) {
      final v = _value(e, fn.group(2)!);
      final s = fn.group(4)!;
      if (v == null) return false;
      return switch (fn.group(1)) {
        'contains' => v.contains(s),
        'starts-with' => v.startsWith(s),
        _ => v.endsWith(s),
      };
    }
    final cmp = RegExp(r'''^(.+?)\s*(!=|=)\s*(['"])(.*)\3$''').firstMatch(p);
    if (cmp != null) {
      final v = _value(e, cmp.group(1)!);
      final eq = v != null && v.trim() == cmp.group(4)!;
      return cmp.group(2) == '=' ? eq : !eq;
    }
    // [@a]、[tag]、[text()]
    if (p.startsWith('@')) return e.attributes[p.substring(1)] != null;
    if (p == 'text()') return e.nodes.any((n) => n is dom.Text && n.text.trim().isNotEmpty);
    return _path(e, p).isNotEmpty;
  }

  static String? _value(dom.Element e, String ref) {
    ref = ref.trim();
    if (ref.startsWith('@')) return e.attributes[ref.substring(1)];
    if (ref == 'text()') {
      return e.nodes.whereType<dom.Text>().map((t) => t.text).join().trim();
    }
    if (ref == '.' || ref == 'string()' || ref == 'string(.)') return _collapse(e.text);
    final r = _path(e, ref);
    if (r.isEmpty) return null;
    final f = r.first;
    return f is String ? f : _collapse((f as dom.Element).text);
  }

  static List<String> _splitWord(String s, String word) {
    final out = <String>[];
    var depth = 0;
    var start = 0;
    String? quote;
    for (var i = 0; i < s.length; i++) {
      final c = s[i];
      if (quote != null) {
        if (c == quote) quote = null;
        continue;
      }
      if (c == "'" || c == '"') {
        quote = c;
      } else if (c == '(' || c == '[') {
        depth++;
      } else if (c == ')' || c == ']') {
        depth--;
      } else if (depth == 0 && s.startsWith(word, i)) {
        out.add(s.substring(start, i));
        start = i + word.length;
        i = start - 1;
      }
    }
    out.add(s.substring(start));
    return out;
  }

  static List<String> _splitTop(String s, String sep) => _splitWord(s, sep);

  static List<dom.Element> _descEls(dom.Node n) {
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

  static List<dom.Node> _descAll(dom.Node n) {
    final out = <dom.Node>[];
    void walk(dom.Node x) {
      for (final c in x.nodes) {
        out.add(c);
        walk(c);
      }
    }

    walk(n);
    return out;
  }

  static String _collapse(String s) => s.replaceAll(RegExp(r'\s+'), ' ').trim();
}
