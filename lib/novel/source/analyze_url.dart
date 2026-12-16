/// 把書源裡的網址規則變成實際的請求。
///
/// 支援：`{{key}}`、`{{page}}`、`{{JS 運算式}}` 範本，`<1,2,3>` 依頁碼取值，
/// 開頭或整段的 `@js:` / `<js>`，以及網址後面的選項
/// `,{"method":"POST","body":"…","charset":"gbk","headers":{…},"webView":true}`。
/// 這個檔案不依賴 Flutter。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:enough_convert/enough_convert.dart';

import 'book_source.dart';
import 'rule_engine.dart';

class UrlRequest {
  UrlRequest(this.url);

  String url;
  String method = 'GET';
  String? body;
  Map<String, String> headers = {};
  String? charset;
  bool webView = false;

  /// 同一個請求的識別字串（JS 重跑時的快取鍵）。
  String get key => '$method $url ${body ?? ''} ${charset ?? ''}';
}

class FetchResult {
  FetchResult({required this.body, required this.url, required this.code, this.headers = const {}});

  final String body;

  /// 跟隨轉址後的最後網址。
  final String url;
  final int code;
  final Map<String, String> headers;
}

typedef Fetcher = Future<FetchResult> Function(UrlRequest req);

const defaultUserAgent =
    'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) '
    'Chrome/124.0.0.0 Mobile Safari/537.36';

class AnalyzeUrl {
  AnalyzeUrl._();

  static final _jsPart = RegExp(r'<js>([\s\S]*?)</js>|@js:([\s\S]*)', caseSensitive: false);
  static final _template = RegExp(r'\{\{([\s\S]*?)\}\}');
  static final _pageList = RegExp(r'<([^<>]*,[^<>]*)>');

  static Future<UrlRequest> build(
    String rule, {
    required BookSource source,
    required RuleContext ctx,
    String? key,
    int? page,
    String? baseUrl,
  }) async {
    if (key != null) ctx.jsVars['key'] = key;
    if (page != null) ctx.jsVars['page'] = page;
    var s = rule.trim();

    // @js: / <js>：先跑 JS 得到網址
    if (_jsPart.hasMatch(s)) {
      var result = '';
      var last = 0;
      for (final m in _jsPart.allMatches(s)) {
        if (m.start > last) {
          final text = s.substring(last, m.start).trim();
          if (text.isNotEmpty) result = text;
        }
        final js = ctx.js;
        if (js == null) throw RuleError('這個書源需要 JS');
        result = AnalyzeRule.stringify(await js(m.group(1) ?? m.group(2) ?? '', result, ctx));
        last = m.end;
      }
      if (last < s.length && s.substring(last).trim().isNotEmpty) {
        result = s.substring(last).trim();
      }
      s = result.trim();
    }

    // <a,b,c>：依頁碼取第幾個
    if (page != null) {
      s = s.replaceAllMapped(_pageList, (m) {
        final items = m.group(1)!.split(',');
        return items[(page - 1).clamp(0, items.length - 1)].trim();
      });
    }

    // 拆出選項
    String? optText;
    final optAt = _optionStart(s);
    if (optAt >= 0) {
      optText = s.substring(optAt + 1).trim();
      s = s.substring(0, optAt).trim();
    }

    // {{…}} 範本（網址和選項都要換）
    Future<String> fill(String text, {required bool encode, String? charset}) async {
      final buf = StringBuffer();
      var last = 0;
      for (final m in _template.allMatches(text)) {
        buf.write(text.substring(last, m.start));
        final inner = m.group(1)!.trim();
        String v;
        if (inner == 'key') {
          v = key ?? '';
        } else if (inner == 'page') {
          v = '${page ?? 1}';
        } else {
          final js = ctx.js;
          if (js == null) throw RuleError('這個書源需要 JS');
          v = AnalyzeRule.stringify(await js(inner, null, ctx));
        }
        buf.write(encode && inner == 'key' ? encodeComponent(v, charset) : v);
        last = m.end;
      }
      buf.write(text.substring(last));
      return buf.toString();
    }

    final req = UrlRequest('');
    Map? opt;
    if (optText != null) {
      opt = await _parseOptions(optText, ctx);
    }
    final charset = opt?['charset']?.toString();
    req.charset = charset;
    s = await fill(s, encode: true, charset: charset);
    s = _encodeQuery(s, charset);
    if (opt != null) {
      final m = opt['method']?.toString().toUpperCase();
      if (m != null && m.isNotEmpty) req.method = m;
      final body = opt['body'];
      if (body != null) {
        var b = body is String ? body : jsonEncode(body);
        final isJson = b.trimLeft().startsWith('{') || b.trimLeft().startsWith('[');
        b = await fill(b, encode: !isJson, charset: charset);
        req.body = isJson ? b : _encodeForm(b, charset);
      }
      final h = opt['headers'];
      if (h is Map) {
        for (final e in h.entries) {
          req.headers[e.key.toString()] = e.value.toString();
        }
      } else if (h is String && h.trim().isNotEmpty) {
        try {
          final m = jsonDecode(h);
          if (m is Map) {
            for (final e in m.entries) {
              req.headers[e.key.toString()] = e.value.toString();
            }
          }
        } catch (_) {}
      }
      req.webView = opt['webView'] == true || opt['webView'] == 'true';
    }
    req.url = AnalyzeRule.absoluteUrl(baseUrl ?? ctx.baseUrl, s);
    if (!req.url.startsWith('http')) {
      req.url = AnalyzeRule.absoluteUrl(source.baseUrl, s);
    }

    // 書源的共用標頭
    final sourceHeaders = await headersOf(source, ctx);
    for (final e in sourceHeaders.entries) {
      req.headers.putIfAbsent(e.key, () => e.value);
    }
    if (!req.headers.keys.any((k) => k.toLowerCase() == 'user-agent')) {
      req.headers['User-Agent'] = defaultUserAgent;
    }
    if (req.method == 'POST' && req.body != null &&
        !req.headers.keys.any((k) => k.toLowerCase() == 'content-type')) {
      final t = req.body!.trimLeft();
      req.headers['Content-Type'] = t.startsWith('{') || t.startsWith('[')
          ? 'application/json; charset=UTF-8'
          : 'application/x-www-form-urlencoded';
    }
    return req;
  }

  static Future<Map<String, String>> headersOf(BookSource source, RuleContext ctx) async {
    final h = source.header;
    if (h == null) return const {};
    Object? v = h;
    final t = h.trim();
    if (t.startsWith('@js:') || t.startsWith('<js>')) {
      final js = ctx.js;
      if (js == null) return const {};
      final code = t.startsWith('@js:') ? t.substring(4) : t.replaceAll(RegExp(r'</?js>'), '');
      try {
        v = await js(code, null, ctx);
      } catch (_) {
        return const {};
      }
    }
    if (v is String) {
      try {
        v = jsonDecode(v);
      } catch (_) {
        v = _looseMap(v as String);
      }
    }
    if (v is! Map) return const {};
    return {for (final e in v.entries) e.key.toString(): e.value.toString()};
  }

  /// 網址後面 `,{` 開始的選項位置；找不到回傳 -1。
  static int _optionStart(String s) {
    final re = RegExp(r',\s*\{');
    for (final m in re.allMatches(s)) {
      final tail = s.substring(m.end - 1).trim();
      if (tail.endsWith('}')) return m.start;
    }
    return -1;
  }

  static Future<Map?> _parseOptions(String text, RuleContext ctx) async {
    try {
      final v = jsonDecode(text);
      if (v is Map) return v;
    } catch (_) {}
    // 書源常用單引號或沒加引號的鍵：交給 JS 解析
    final js = ctx.js;
    if (js != null) {
      try {
        final v = await js('($text)', null, ctx);
        if (v is Map) return v;
      } catch (_) {}
    }
    return _looseMap(text);
  }

  /// 很寬鬆的物件解析：把單引號換成雙引號、替沒加引號的鍵補上引號。
  static Map? _looseMap(String text) {
    try {
      var t = text.replaceAll("'", '"');
      t = t.replaceAllMapped(RegExp(r'([{,]\s*)([A-Za-z_]\w*)\s*:'), (m) => '${m[1]}"${m[2]}":');
      final v = jsonDecode(t);
      return v is Map ? v : null;
    } catch (_) {
      return null;
    }
  }

  static final _safe = RegExp(r"^[A-Za-z0-9\-_.~!*'()%]*$");

  /// 查詢字串裡還沒編碼的值（中文、空白）用指定的編碼轉成 %XX。
  static String _encodeQuery(String url, String? charset) {
    final q = url.indexOf('?');
    if (q < 0) return url;
    final hash = url.indexOf('#', q);
    final query = url.substring(q + 1, hash < 0 ? url.length : hash);
    final rest = hash < 0 ? '' : url.substring(hash);
    return '${url.substring(0, q + 1)}${_encodeForm(query, charset)}$rest';
  }

  static String _encodeForm(String query, String? charset) {
    return query.split('&').map((pair) {
      final eq = pair.indexOf('=');
      if (eq < 0) return pair;
      final k = pair.substring(0, eq);
      final v = pair.substring(eq + 1);
      if (_safe.hasMatch(v) && !RegExp(r'%(?![0-9A-Fa-f]{2})').hasMatch(v)) return pair;
      return '$k=${encodeComponent(v, charset)}';
    }).join('&');
  }

  /// 依書源指定的編碼（gbk、utf-8…）做網址編碼。
  /// 字串轉成 GBK 位元組（給書源 JS 的 getBytes("GBK")）。
  static List<int> encodeBytes(String v, String charset) => const GbkCodec(allowInvalid: true).encode(v);

  static String encodeComponent(String v, String? charset) {
    final cs = (charset ?? 'utf-8').toLowerCase().replaceAll('-', '');
    if (cs == 'gbk' || cs == 'gb2312' || cs == 'gb18030') {
      final bytes = const GbkCodec(allowInvalid: true).encode(v);
      final sb = StringBuffer();
      for (final b in bytes) {
        final c = String.fromCharCode(b);
        if (RegExp(r'[A-Za-z0-9\-_.~]').hasMatch(c)) {
          sb.write(c);
        } else {
          sb.write('%${b.toRadixString(16).toUpperCase().padLeft(2, '0')}');
        }
      }
      return sb.toString();
    }
    return Uri.encodeComponent(v);
  }
}

/// 依標頭、`<meta charset>` 或指定的編碼把回應轉成文字。
String decodeBody(Uint8List bytes, {String? charset, String? contentType}) {
  // 網站自己說的編碼優先（書源寫的 charset 常常是舊的，網站改成 UTF-8 後就會亂碼）
  String? cs;
  if (contentType != null) {
    final m = RegExp(r'charset=([\w\-]+)', caseSensitive: false).firstMatch(contentType);
    cs = m?.group(1);
  }
  if (cs == null) {
    final head = latin1.decode(bytes.length > 2048 ? bytes.sublist(0, 2048) : bytes, allowInvalid: true);
    final m = RegExp(r'''<meta[^>]+charset=["']?([\w\-]+)''', caseSensitive: false).firstMatch(head);
    cs = m?.group(1);
  }
  if (cs == null && charset != null && charset.isNotEmpty) {
    // 書源說是 GBK，但內容其實是正確的 UTF-8，就用 UTF-8
    try {
      return utf8.decode(bytes);
    } catch (_) {
      cs = charset;
    }
  }
  final norm = (cs ?? 'utf-8').toLowerCase().replaceAll('-', '').replaceAll('_', '');
  if (norm == 'gbk' || norm == 'gb2312' || norm == 'gb18030') {
    return const GbkCodec(allowInvalid: true).decode(bytes);
  }
  if (norm == 'big5') {
    return const Big5Codec(allowInvalid: true).decode(bytes);
  }
  return utf8.decode(bytes, allowMalformed: true);
}
