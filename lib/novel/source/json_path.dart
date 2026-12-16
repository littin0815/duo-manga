/// 「閱讀」書源用到的 JSONPath 子集：
/// `$.a.b`、`$..b`、`.*`、`[*]`、`[0]`、`[-1]`、`[0,2]`、`[1:3]`、`['a']`、
/// `[?(@.x)]`、`[?(@.x == 'v')]`（==、!=、>、<、>=、<=）。
library;

class JsonPath {
  JsonPath._();

  /// 回傳所有符合的值（可能是 Map、List、字串、數字…）。
  static List<Object?> read(Object? root, String path) {
    var p = path.trim();
    if (p.startsWith('@json:')) p = p.substring(6).trim();
    if (!p.startsWith(r'$')) p = p.startsWith('[') ? '\$$p' : '\$.$p';
    var nodes = <Object?>[root];
    var i = 1;
    while (i < p.length) {
      final c = p[i];
      if (c == '.') {
        if (i + 1 < p.length && p[i + 1] == '.') {
          // ..name 或 ..[...]
          i += 2;
          final all = <Object?>[];
          for (final n in nodes) {
            _descendants(n, all);
          }
          if (i < p.length && p[i] == '[') {
            nodes = all;
            continue;
          }
          final (name, next) = _name(p, i);
          i = next;
          nodes = [
            for (final n in all)
              if (n is Map && n.containsKey(name)) n[name],
          ];
          if (name == '*') {
            nodes = [for (final n in all) ..._children(n)];
          }
          continue;
        }
        i++;
        final (name, next) = _name(p, i);
        i = next;
        nodes = name == '*'
            ? [for (final n in nodes) ..._children(n)]
            : [
                for (final n in nodes)
                  if (n is Map && n.containsKey(name)) n[name],
              ];
      } else if (c == '[') {
        final end = _closing(p, i);
        final inner = p.substring(i + 1, end).trim();
        i = end + 1;
        nodes = _bracket(nodes, inner);
      } else {
        // 不認得的字元：跳過
        i++;
      }
    }
    // 把展開的 List 攤平一層：$.list 讀到的是陣列本身，交給呼叫的人決定
    return nodes;
  }

  static (String, int) _name(String p, int i) {
    final start = i;
    while (i < p.length && p[i] != '.' && p[i] != '[') {
      i++;
    }
    return (p.substring(start, i), i);
  }

  static int _closing(String p, int open) {
    var depth = 0;
    String? quote;
    for (var i = open; i < p.length; i++) {
      final c = p[i];
      if (quote != null) {
        if (c == quote) quote = null;
        continue;
      }
      if (c == "'" || c == '"') {
        quote = c;
      } else if (c == '[') {
        depth++;
      } else if (c == ']') {
        depth--;
        if (depth == 0) return i;
      }
    }
    return p.length - 1;
  }

  static Iterable<Object?> _children(Object? n) {
    if (n is Map) return n.values;
    if (n is List) return n;
    return const [];
  }

  static void _descendants(Object? n, List<Object?> out) {
    out.add(n);
    for (final c in _children(n)) {
      _descendants(c, out);
    }
  }

  static List<Object?> _bracket(List<Object?> nodes, String inner) {
    if (inner == '*') return [for (final n in nodes) ..._children(n)];
    if (inner.startsWith('?')) {
      var f = inner.substring(1).trim();
      if (f.startsWith('(') && f.endsWith(')')) f = f.substring(1, f.length - 1);
      return [
        for (final n in nodes)
          for (final c in _children(n))
            if (_filter(c, f)) c,
      ];
    }
    if (inner.startsWith("'") || inner.startsWith('"')) {
      final names = [
        for (final s in inner.split(','))
          s.trim().replaceAll(RegExp(r'''^['"]|['"]$'''), ''),
      ];
      return [
        for (final n in nodes)
          for (final name in names)
            if (n is Map && n.containsKey(name)) n[name],
      ];
    }
    final out = <Object?>[];
    for (final n in nodes) {
      if (n is! List) {
        if (n is Map && n.containsKey(inner)) out.add(n[inner]);
        continue;
      }
      if (inner.contains(':')) {
        final parts = inner.split(':');
        var a = int.tryParse(parts[0].trim()) ?? 0;
        var b = parts.length > 1 ? int.tryParse(parts[1].trim()) ?? n.length : n.length;
        if (a < 0) a += n.length;
        if (b < 0) b += n.length;
        a = a.clamp(0, n.length);
        b = b.clamp(0, n.length);
        if (a < b) out.addAll(n.sublist(a, b));
        continue;
      }
      for (final s in inner.split(',')) {
        var k = int.tryParse(s.trim());
        if (k == null) continue;
        if (k < 0) k += n.length;
        if (k >= 0 && k < n.length) out.add(n[k]);
      }
    }
    return out;
  }

  static final _cmp = RegExp(r'^@\.?([\w.\-]+)\s*(==|!=|>=|<=|>|<|=~)\s*(.+)$');

  static bool _filter(Object? node, String f) {
    for (final part in f.split('&&')) {
      if (!_filterOne(node, part.trim())) return false;
    }
    return true;
  }

  static bool _filterOne(Object? node, String f) {
    final m = _cmp.firstMatch(f);
    if (m == null) {
      // [?(@.x)]：有這個欄位而且不是空的
      final key = f.replaceFirst(RegExp(r'^@\.?'), '');
      final v = _get(node, key);
      return v != null && v != false && v != '';
    }
    final v = _get(node, m.group(1)!);
    final op = m.group(2)!;
    var raw = m.group(3)!.trim();
    Object? rhs;
    if (raw.startsWith("'") || raw.startsWith('"')) {
      rhs = raw.substring(1, raw.length - 1);
    } else if (raw == 'true' || raw == 'false') {
      rhs = raw == 'true';
    } else if (raw == 'null') {
      rhs = null;
    } else {
      rhs = num.tryParse(raw) ?? raw;
    }
    switch (op) {
      case '==':
        return v?.toString() == rhs?.toString();
      case '!=':
        return v?.toString() != rhs?.toString();
      case '=~':
        final re = raw.replaceAll(RegExp(r'^/|/[a-z]*$'), '');
        return RegExp(re).hasMatch(v?.toString() ?? '');
    }
    final a = num.tryParse(v?.toString() ?? '');
    final b = num.tryParse(rhs?.toString() ?? '');
    if (a == null || b == null) return false;
    return switch (op) {
      '>' => a > b,
      '<' => a < b,
      '>=' => a >= b,
      '<=' => a <= b,
      _ => false,
    };
  }

  static Object? _get(Object? node, String key) {
    Object? cur = node;
    for (final k in key.split('.')) {
      if (cur is Map) {
        cur = cur[k];
      } else {
        return null;
      }
    }
    return cur;
  }
}
