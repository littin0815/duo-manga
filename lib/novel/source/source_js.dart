/// 執行書源裡的 JS（`@js:`、`<js>`、`{{…}}`），跑在 App 共用的 QuickJS 上。
///
/// 閱讀的 JS 是在 Java 的 Rhino 上同步執行的，`java.ajax()` 會直接回傳網頁內容；
/// QuickJS 這邊沒辦法同步等網路，所以用「缺什麼就重跑」：JS 要的網頁還沒抓過時，
/// 先記下來、丟出例外中斷，Dart 這邊非同步抓好放進快取，再從頭跑一次，
/// 直到不再缺東西。`java.getString()` 這類要跑規則的呼叫也用同樣的方式。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:html/dom.dart' as dom;
import 'package:flutter_qjs/flutter_qjs.dart';
import 'package:venera/foundation/log.dart';

import 'analyze_url.dart';
import 'book_source.dart';
import 'rule_engine.dart';
import 'source_java.dart';
import 'package:venera/utils/opencc.dart';

class SourceJs {
  SourceJs._();

  static FlutterQjs? _engine;
  static JSInvokable? _setVars;

  /// 正在跑的那一次（JS 同步執行，同一時間只會有一個）。
  static _Eval? _cur;

  static SourceJsRunner runner(BookSource source, Fetcher fetch) =>
      (code, result, ctx) => eval(code, result, ctx, source, fetch);

  static Future<Object?> eval(
    String code,
    Object? result,
    RuleContext ctx,
    BookSource source,
    Fetcher fetch,
  ) async {
    final engine = _prepare();
    final lib = source.jsLib;
    final hasLib = lib != null && !lib.trimLeft().startsWith('{');
    final ev = _Eval(ctx, source, fetch, result);
    final vars = <String, Object?>{
      'code': code,
      'libId': '',
      // 整頁的內容：給原本的文字（和閱讀一樣），不是解析後的物件
      'result': result != null && identical(result, ctx.parsed) && ctx.content is String
          ? ctx.content
          : _toJs(result, ev.jsoup),
      'baseUrl': ctx.baseUrl,
      'src': ctx.content is String ? ctx.content : '',
      'key': ctx.jsVars['key'],
      'page': ctx.jsVars['page'],
      'title': ctx.jsVars['title'],
      'chapter': ctx.jsVars['chapter'],
      'book': ctx.jsVars['book'],
      'source': {
        'bookSourceUrl': source.url,
        'bookSourceName': source.name,
        'bookSourceGroup': source.group,
        'header': source.header ?? '',
        'loginUrl': source.loginUrl ?? '',
      },
    };
    // jsLib 只在第一次用到時跑一次，之後共用（以前每次執行都要重新解析整個 jsLib，
    // 大的 jsLib 會讓主執行緒忙到畫面沒反應）
    if (hasLib) {
      if (_libs[source.url] == lib.hashCode) {
        vars['libId'] = source.url;
      } else {
        _cur = ev;
        try {
          _setVars!.invoke([vars]);
          final ok = _loadLib!.invoke([source.url, lib]);
          if (ok == true) {
            _libs[source.url] = lib.hashCode;
            vars['libId'] = source.url;
          }
        } catch (_) {
        } finally {
          _cur = null;
        }
        // 載不起來（例如 jsLib 一開始就要抓網頁）：照舊每次接在程式碼前面
        if (vars['libId'] == '') vars['code'] = '$lib\n;$code';
      }
    }
    for (var round = 0; round < 30; round++) {
      ev.missing.clear();
      Object? value;
      Object? error;
      // 讓畫面有機會處理觸控，不要一直佔著主執行緒
      await Future<void>.delayed(Duration.zero);
      _cur = ev;
      try {
        _setVars!.invoke([vars]);
        value = engine.evaluate('globalThis.__novelRun()', name: '<novel-source>');
      } catch (e) {
        error = e;
      } finally {
        _cur = null;
      }
      if (ev.missing.isNotEmpty) {
        await ev.resolveMissing();
        continue;
      }
      if (error != null) {
        final msg = error.toString();
        throw RuleError('JS 錯誤：${msg.length > 200 ? msg.substring(0, 200) : msg}');
      }
      return _fromJs(value, ev.jsoup);
    }
    throw RuleError('JS 需要的網路請求太多');
  }

  static JSInvokable? _loadLib;

  /// 已經載入的 jsLib：書源網址 → jsLib 的 hash。
  static final _libs = <String, int>{};

  /// 書源專用的 QuickJS（和漫畫源的分開）。有執行時間上限：書源的 JS 寫了很久的迴圈
  /// 也會被中斷，不會把 App 卡到系統跳「沒有回應」。
  static FlutterQjs _prepare() {
    final existing = _engine;
    if (existing != null) return existing;
    final engine = FlutterQjs(timeout: 2000);
    engine.dispatch();
    final setGlobal = engine.evaluate('(key, value) => { globalThis[key] = value; }') as JSInvokable;
    setGlobal.invoke([
      'sendMessage',
      (dynamic message) => message is Map && message['method'] == 'novel_source' ? handle(message) : null,
    ]);
    setGlobal.free();
    engine.evaluate(_prelude, name: '<novel-source-prelude>');
    _setVars = engine.evaluate('globalThis.__novelSet') as JSInvokable;
    _loadLib = engine.evaluate('globalThis.__novelLoadLib') as JSInvokable;
    _libs.clear();
    _engine = engine;
    return engine;
  }

  /// js_engine 收到 `method: 'novel_source'` 的訊息時呼叫。
  static Object? handle(Map message) {
    final ev = _cur;
    if (ev == null) return null;
    final fn = message['fn']?.toString() ?? '';
    final args = (message['args'] as List?) ?? const [];
    String a(int i) => i < args.length && args[i] != null ? args[i].toString() : '';
    try {
      return ev.call(fn, args, a);
    } catch (e) {
      Log.error('Novel source JS', '$fn: $e');
      return null;
    }
  }

  /// Dart → JS。有 [store] 時 HTML 元素變成 `{__jid: 編號}`，JS 那邊包成 Jsoup 的 Element
  /// （閱讀給書源的是 Jsoup 物件，書源會呼叫 `.select()`、`.toArray()`、`.attr()`）。
  static Object? _toJs(Object? v, [JsoupStore? store]) {
    if (v == null || v is String || v is num || v is bool) return v;
    if (store != null && (v is dom.Element || v is dom.Document)) return {'__jid': store.add(v as dom.Node)};
    if (v is dom.Element) return v.outerHtml;
    if (v is dom.Document) return v.outerHtml;
    if (v is dom.Node) return v.text ?? '';
    if (v is List) return [for (final e in v) _toJs(e, store)];
    if (v is Map) return {for (final e in v.entries) e.key.toString(): _toJs(e.value, store)};
    return v.toString();
  }

  static Object? _fromJs(Object? v, [JsoupStore? store]) {
    if (v is JSInvokable) {
      v.free();
      return null;
    }
    if (v is List) return [for (final e in v) _fromJs(e, store)];
    if (v is Map) {
      if (store != null && v.length == 1 && v['__jid'] != null) return store.node(v['__jid']);
      // java.connect() 之類回傳的回應物件：當成內容字串
      if (v['__resp'] == true) {
        for (final e in v.values) {
          if (e is JSInvokable) e.free();
        }
        return v['__body']?.toString() ?? '';
      }
      return {
        for (final e in v.entries)
          if (e.value is! JSInvokable) e.key.toString(): _fromJs(e.value, store) else e.key.toString(): _free(e.value),
      };
    }
    return v;
  }

  static Object? _free(Object? v) {
    if (v is JSInvokable) v.free();
    return null;
  }
}

class _Eval {
  _Eval(this.ctx, this.source, this.fetch, Object? result)
      : content = result is dom.Node || result is Map || result is List ? result : ctx.content;

  final RuleContext ctx;
  final BookSource source;
  final Fetcher fetch;

  /// java.getString() 預設解析的內容。
  Object? content;

  /// 這次缺的東西：快取鍵 → 怎麼拿。
  final missing = <String, Future<Object?> Function()>{};
  final cache = <String, Object?>{};

  Future<void> resolveMissing() async {
    for (final e in missing.entries.toList()) {
      try {
        cache[e.key] = await e.value();
      } catch (err) {
        cache[e.key] = {'__error': err.toString()};
      }
    }
  }

  Object? _need(String key, Future<Object?> Function() get) {
    if (cache.containsKey(key)) {
      final v = cache[key];
      if (v is Map && v['__error'] != null) throw Exception(v['__error']);
      return v;
    }
    missing[key] = get;
    return const {'__need': true};
  }

  Map<String, Object?> _resp(FetchResult r) => {
        'body': r.body,
        'url': r.url,
        'code': r.code,
        'headers': r.headers,
      };

  Future<FetchResult> _request(String url, {String? method, String? body, Map? headers}) async {
    final c = RuleContext(baseUrl: ctx.baseUrl, js: ctx.js, vars: ctx.vars, jsVars: ctx.jsVars);
    final req = await AnalyzeUrl.build(url, source: source, ctx: c);
    if (method != null) req.method = method;
    if (body != null) {
      req.body = body;
      final t = body.trimLeft();
      req.headers['Content-Type'] = t.startsWith('{') || t.startsWith('[')
          ? 'application/json; charset=UTF-8'
          : 'application/x-www-form-urlencoded';
    }
    if (headers != null) {
      for (final e in headers.entries) {
        req.headers[e.key.toString()] = e.value.toString();
      }
    }
    return fetch(req);
  }

  Object? call(String fn, List args, String Function(int) a) {
    switch (fn) {
      case 'ajax':
        final url = a(0);
        final headers = args.length > 1 && args[1] is Map ? args[1] as Map : null;
        return _need('ajax|$url|${jsonEncode(headers)}', () async => _resp(await _request(url, headers: headers)));
      case 'post':
        final url = a(0);
        final body = a(1);
        final headers = args.length > 2 && args[2] is Map ? args[2] as Map : null;
        return _need('post|$url|$body|${jsonEncode(headers)}',
            () async => _resp(await _request(url, method: 'POST', body: body, headers: headers)));
      case 'getString':
      case 'getStringList':
      case 'getElements':
        final rule = a(0);
        // JS 傳回來的 Jsoup 元素（{__jid}）換回 HTML 節點
        final given = SourceJs._fromJs(args.length > 1 ? args[1] : null, jsoup);
        final isUrl = args.length > 2 && args[2] == true;
        final target = given ?? content;
        final key = '$fn|$rule|${identityHashCode(target)}|${given is String ? given.hashCode : ''}|$isUrl';
        final r = _need(key, () async {
          final ar = AnalyzeRule(ctx);
          final c = given is String ? AnalyzeRule.parseContent(given) : target;
          return switch (fn) {
            'getString' => {'v': await ar.getString(rule, c, isUrl: isUrl)},
            'getStringList' => {'v': await ar.getStringList(rule, c, isUrl: isUrl)},
            _ => {'v': [for (final e in await ar.getElements(rule, c)) SourceJs._toJs(e, jsoup)]},
          };
        });
        return r;
      case 'setContent':
        content = AnalyzeRule.parseContent(a(0));
        if (args.length > 1 && args[1] != null) ctx.baseUrl = a(1);
        return null;
      case 'put':
        ctx.vars[a(0)] = a(1);
        return a(1);
      case 'get':
        return ctx.vars[a(0)] ?? '';
      case 'log':
        Log.info('Novel source', '${source.name}: ${a(0)}');
        return null;
      case 'md5':
        return md5.convert(utf8.encode(a(0))).toString();
      case 'b64e':
        return base64.encode(utf8.encode(a(0)));
      case 'b64d':
        final bytes = base64.decode(base64.normalize(a(0).trim()));
        final cs = a(1).toLowerCase();
        return cs.contains('gb') ? decodeBody(bytes, charset: 'gbk') : utf8.decode(bytes, allowMalformed: true);
      case 'b64bytes':
        return base64.decode(base64.normalize(a(0).trim())).toList();
      case 'encodeURI':
        return AnalyzeUrl.encodeComponent(a(0), a(1));
      case 'timeFormat':
        final t = num.tryParse(a(0))?.toInt() ?? 0;
        final d = DateTime.fromMillisecondsSinceEpoch(t, isUtc: args.length > 1 && args[1] == true);
        String two(int x) => x.toString().padLeft(2, '0');
        return '${d.year}/${two(d.month)}/${two(d.day)} ${two(d.hour)}:${two(d.minute)}';
      case 'hex':
        final h = a(0);
        final bytes = [
          for (var i = 0; i + 1 < h.length; i += 2) int.parse(h.substring(i, i + 2), radix: 16),
        ];
        return utf8.decode(bytes, allowMalformed: true);
      case 'htmlFormat':
        return htmlToText(a(0));
      case 'getCookie':
        return '';
      // ---- Java 模擬（source_java.dart） ----
      case 'jsoup':
        return jsoup.call(a(0), args.sublist(1));
      case 'sym':
        // (transformation, 'enc'|'dec', key, iv, data)
        final enc = a(1) == 'enc';
        final data = enc ? SourceJava.bytesOf(args[4]) : SourceJava.decodeCipherText(args[4]);
        return SourceJava.symmetric(
          a(0),
          enc,
          SourceJava.bytesOf(args[2]),
          args[3] == null || (args[3] is String && (args[3] as String).isEmpty) ? null : SourceJava.bytesOf(args[3]),
          data,
        ).toList();
      case 'digest':
        return SourceJava.digest(a(0), SourceJava.bytesOf(args[1])).toList();
      case 'hmac':
        return SourceJava.hmac(a(0), SourceJava.bytesOf(args[1]), SourceJava.bytesOf(args[2])).toList();
      case 'b64encBytes':
        return base64.encode(SourceJava.bytesOf(args[0]));
      case 'strBytes':
        final cs = a(1).toLowerCase();
        return cs.contains('gb') ? AnalyzeUrl.encodeBytes(a(0), cs) : utf8.encode(a(0));
      case 'bytesStr':
        final bytes = SourceJava.bytesOf(args[0]);
        final cs = a(1).toLowerCase();
        return cs.contains('gb') || cs.contains('big5')
            ? decodeBody(bytes, charset: cs)
            : utf8.decode(bytes, allowMalformed: true);
      case 't2s':
        return OpenCC.traditionalToSimplified(a(0));
      case 's2t':
        return OpenCC.simplifiedToTraditional(a(0));
      case 'hexEnc':
        return SourceJava.hex(SourceJava.bytesOf(args[0]));
      case 'hexDec':
        return SourceJava.unhex(a(0)).toList();
    }
    return null;
  }

  /// 這次執行用的 Jsoup 物件表。
  final jsoup = JsoupStore();
}

const _prelude = r'''
(() => {
  const __String = String;
  const call = (fn, ...args) => sendMessage({ method: 'novel_source', fn: fn, args: args });
  const need = (r) => {
    if (r && r.__need) throw new Error('__NOVEL_NEED__');
    return r;
  };
  const resp = (r) => ({
    __resp: true,
    __body: r.body,
    body: () => r.body,
    url: () => r.url,
    code: () => r.code,
    statusCode: () => r.code,
    headers: () => r.headers,
    header: (k) => (r.headers || {})[k] || (r.headers || {})[String(k).toLowerCase()],
    cookies: () => ({}),
    toString: () => r.body,
    raw: () => ({ request: () => ({ url: () => r.url }), headers: () => r.headers }),
  });
  const java = {
    ajax(url) { return need(call('ajax', String(url))).body; },
    ajaxAll(urls) { return Array.from(urls).map((u) => resp(need(call('ajax', String(u))))); },
    connect(url, header) { return resp(need(call('ajax', String(url), header ? (typeof header === 'string' ? JSON.parse(header) : header) : null))); },
    post(url, body, headers) { return resp(need(call('post', String(url), String(body), headers || {}))); },
    get(k, headers) {
      if (headers !== undefined && /^https?:/.test(String(k))) return resp(need(call('ajax', String(k), headers)));
      const v = call('get', String(k));
      return v == null ? '' : v;
    },
    put(k, v) { call('put', String(k), v == null ? '' : String(v)); return v; },
    getString(rule, content, isUrl) { return need(call('getString', String(rule), toMarker(content === undefined ? null : content), !!isUrl)).v; },
    getStringList(rule, content, isUrl) { return need(call('getStringList', String(rule), toMarker(content === undefined ? null : content), !!isUrl)).v; },
    getElements(rule, content) { return wrapEls(need(call('getElements', String(rule), toMarker(content === undefined ? null : content))).v.map((e) => e.__jid)); },
    getElement(rule, content) { const l = java.getElements(rule, content); return l.length ? l[0] : null; },
    setContent(c, url) { call('setContent', c == null ? '' : (typeof c === 'string' ? c : JSON.stringify(c)), url || null); },
    log(m) { call('log', String(m)); return m; },
    logType(m) { call('log', typeof m); },
    toast(m) { call('log', String(m)); },
    longToast(m) { call('log', String(m)); },
    md5Encode(s) { return call('md5', String(s)); },
    md5Encode16(s) { return call('md5', String(s)).substring(8, 24); },
    base64Encode(s) { return call('b64e', String(s)); },
    base64Decode(s, cs) { return call('b64d', String(s), typeof cs === 'string' ? cs : 'utf-8'); },
    base64DecodeToByteArray(s) { return call('b64bytes', String(s)); },
    encodeURI(s, enc) { return call('encodeURI', String(s), enc || 'utf-8'); },
    timeFormat(t) { return call('timeFormat', Number(t), false); },
    timeFormatUTC(t) { return call('timeFormat', Number(t), true); },
    hexDecodeToString(h) { return call('hex', String(h)); },
    htmlFormat(s) { return call('htmlFormat', String(s)); },
    t2s(s) { return call('t2s', String(s)); },
    s2t(s) { return call('s2t', String(s)); },
    toNumChapter(s) { return s; },
    androidId() { return 'a1b2c3d4e5f60718'; },
    getCookie(tag, key) { return call('getCookie', String(tag), key || null) || ''; },
    utf8ToGbk(s) { return s; },
    startBrowser() { throw new Error('需要開瀏覽器，還不支援'); },
    startBrowserAwait() { throw new Error('需要開瀏覽器，還不支援'); },
    startBrowserDp() { throw new Error('需要開瀏覽器，還不支援'); },
    webView() { throw new Error('需要 WebView，還不支援'); },
    webViewGetSource() { throw new Error('需要 WebView，還不支援'); },
    webViewGetOverrideUrl() { throw new Error('需要 WebView，還不支援'); },
    getVerificationCode() { throw new Error('需要輸入驗證碼，還不支援'); },
    // ---- 加解密、雜湊 ----
    createSymmetricCrypto(t, key, iv) { return symCrypto(String(t), key, iv); },
    aesDecodeToString(d, key, t, iv) { return symCrypto(t, key, iv).decryptStr(d); },
    aesBase64DecodeToString(d, key, t, iv) { return symCrypto(t, key, iv).decryptStr(d); },
    aesDecodeToByteArray(d, key, t, iv) { return symCrypto(t, key, iv).decrypt(d); },
    aesBase64DecodeToByteArray(d, key, t, iv) { return symCrypto(t, key, iv).decrypt(d); },
    aesEncodeToString(d, key, t, iv) { return call('bytesStr', symCrypto(t, key, iv).encrypt(d), 'utf-8'); },
    aesEncodeToBase64String(d, key, t, iv) { return symCrypto(t, key, iv).encryptBase64(d); },
    aesEncodeToByteArray(d, key, t, iv) { return symCrypto(t, key, iv).encrypt(d); },
    desDecodeToString(d, key, t, iv) { return symCrypto(t, key, iv).decryptStr(d); },
    desBase64DecodeToString(d, key, t, iv) { return symCrypto(t, key, iv).decryptStr(d); },
    desEncodeToString(d, key, t, iv) { return call('bytesStr', symCrypto(t, key, iv).encrypt(d), 'utf-8'); },
    desEncodeToBase64String(d, key, t, iv) { return symCrypto(t, key, iv).encryptBase64(d); },
    tripleDESDecodeStr(d, key, mode, padding, iv) { return symCrypto('DESede/' + mode + '/' + padding, key, iv).decryptStr(d); },
    tripleDESDecodeArgsBase64Str(d, key, mode, padding, iv) { return symCrypto('DESede/' + mode + '/' + padding, key, iv).decryptStr(d); },
    tripleDESEncodeBase64Str(d, key, mode, padding, iv) { return symCrypto('DESede/' + mode + '/' + padding, key, iv).encryptBase64(d); },
    tripleDESEncodeArgsBase64Str(d, key, mode, padding, iv) { return symCrypto('DESede/' + mode + '/' + padding, key, iv).encryptBase64(d); },
    digestHex(d, alg) { return call('hexEnc', call('digest', String(alg), toBytes(d))); },
    digestBase64Str(d, alg) { return call('b64encBytes', call('digest', String(alg), toBytes(d))); },
    HMacHex(d, alg, key) { return call('hexEnc', call('hmac', String(alg), toBytes(key), toBytes(d))); },
    HMacBase64(d, alg, key) { return call('b64encBytes', call('hmac', String(alg), toBytes(key), toBytes(d))); },
    // ---- 位元組、字串 ----
    strToBytes(s, cs) { return toBytes(s, cs); },
    bytesToStr(b, cs) { return call('bytesStr', toBytes(b), cs || 'utf-8'); },
    hexDecodeToByteArray(h) { return call('hexDec', String(h)); },
    hexEncodeToString(s) { return call('hexEnc', toBytes(s)); },
    base64EncodeToByteArray(s) { return toBytes(call('b64e', String(s))); },
    randomUUID() { return uuid(); },
    getWebViewUA() { return globalThis.__novelUA; },
    getUserAgent() { return globalThis.__novelUA; },
    toURL(u) { return toURL(String(u)); },
    getStrResponse(url, header) { return java.connect(url, header); },
    getResponse(url, header) { return java.connect(url, header); },
    head(url, header) { return java.connect(url, header); },
    importScript(url) {
      const s = String(url);
      return /^https?:/.test(s) ? java.ajax(s) : s;
    },
    // ---- 介面相關：這裡沒有，什麼都不做 ----
    open() {}, openUrl() {}, copyText() {}, showPhoto() {}, openVideoPlayer() {}, showBrowser() {},
    refreshExplore() {}, refreshTocUrl() {}, refreshBookToc() {}, refreshBookInfo() {},
    refreshContent() {}, refreshBookUrl() {}, upLoginData() {}, reLoginView() {}, reUiView() {},
    searchBook() {}, clearCookie() {}, setCookie() {}, getHeaderMap() { return {}; },
    getThemeConfigMap() { return {}; }, getReadBookConfigMap() { return {}; },
  };

  globalThis.__novelUA = 'Mozilla/5.0 (Linux; Android 13; Pocket Duo) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Mobile Safari/537.36';
  // ---- 位元組工具 ----
  const toBytes = (x, cs) => {
    if (x == null) return [];
    if (Array.isArray(x)) return x;
    if (x instanceof Uint8Array || x instanceof Int8Array) return Array.from(x);
    return call('strBytes', String(x), cs || 'utf-8');
  };
  const uuid = () => 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g, (c) => {
    const r = (Math.random() * 16) | 0;
    return (c === 'x' ? r : (r & 0x3) | 0x8).toString(16);
  });
  const toURL = (u) => {
    const m = /^(\w+):\/\/([^/:?#]+)(?::(\d+))?([^?#]*)(?:\?([^#]*))?/.exec(u) || [];
    return {
      protocol: m[1] || '', host: m[2] || '', port: m[3] ? Number(m[3]) : -1, path: m[4] || '/', query: m[5] || '',
      getHost() { return this.host; }, getPath() { return this.path; }, getQuery() { return this.query; },
      getProtocol() { return this.protocol; }, toString() { return u; },
    };
  };
  // hutool 的 SymmetricCrypto：key、iv 可以是字串或位元組；decrypt 的資料可以是 Base64、十六進位或位元組
  const symCrypto = (t, key, iv) => {
    const k = toBytes(key);
    let v = iv == null || iv === '' ? null : toBytes(iv);
    const dec = (d) => call('sym', String(t), 'dec', k, v, Array.isArray(d) ? d : String(d));
    const enc = (d) => call('sym', String(t), 'enc', k, v, toBytes(d));
    return {
      setIv(x) { v = toBytes(x); return this; },
      decrypt: dec,
      decryptStr: (d, cs) => call('bytesStr', dec(d), typeof cs === 'string' ? cs : 'utf-8'),
      encrypt: enc,
      encryptBase64: (d) => call('b64encBytes', enc(d)),
      encryptHex: (d) => call('hexEnc', enc(d)),
    };
  };
  String.prototype.getBytes = function (cs) { return call('strBytes', String(this), cs || 'utf-8'); };
  if (!String.prototype.equals) String.prototype.equals = function (o) { return String(this) === String(o); };
  if (!String.prototype.isEmpty) String.prototype.isEmpty = function () { return this.length === 0; };

  // ---- Jsoup（用 App 的 HTML 解析器） ----
  const J = (op, ...a) => call('jsoup', op, ...a);
  const prop = (id, p, arg) => J('prop', id, p, arg == null ? '' : String(arg));
  const wrapEl = (id) => id == null ? null : {
    __jid: id,
    select: (css) => wrapEls(J('select', id, String(css))),
    selectFirst(css) { const l = J('select', id, String(css)); return l.length ? wrapEl(l[0]) : null; },
    getElementsByTag: (t) => wrapEls(J('select', id, String(t))),
    getElementsByClass: (c) => wrapEls(J('select', id, '.' + String(c).trim().split(/\s+/).join('.'))),
    getElementById(i) { const l = J('select', id, '#' + i); return l.length ? wrapEl(l[0]) : null; },
    text: () => prop(id, 'text'),
    ownText: () => prop(id, 'ownText'),
    html: () => prop(id, 'html'),
    outerHtml: () => prop(id, 'outerHtml'),
    data: () => prop(id, 'data'),
    attr: (k) => prop(id, 'attr', k),
    absUrl: (k) => prop(id, 'attr', k),
    hasAttr: (k) => prop(id, 'hasAttr', k) === 'true',
    tagName: () => prop(id, 'tagName'),
    nodeName: () => prop(id, 'tagName'),
    id: () => prop(id, 'id'),
    className: () => prop(id, 'className'),
    hasClass: (c) => (' ' + prop(id, 'className') + ' ').indexOf(' ' + c + ' ') >= 0,
    title: () => prop(id, 'title'),
    body: () => wrapEl(J('body', id)),
    children: () => wrapEls(J('children', id)),
    child: (i) => wrapEl(J('children', id)[i]),
    parent: () => wrapEl(J('parent', id)),
    toString: () => prop(id, 'outerHtml'),
    // 以前給的是 HTML 文字，舊寫法直接當字串用也還能動
    match: (...a) => prop(id, 'outerHtml').match(...a),
    replace: (...a) => prop(id, 'outerHtml').replace(...a),
    indexOf: (...a) => prop(id, 'outerHtml').indexOf(...a),
    includes: (...a) => prop(id, 'outerHtml').includes(...a),
    split: (...a) => prop(id, 'outerHtml').split(...a),
    trim: () => prop(id, 'outerHtml').trim(),
  };
  const isMarker = (x) => x != null && typeof x === 'object' && !Array.isArray(x) && x.__jid !== undefined && Object.keys(x).length === 1;
  // 從 Dart 來的 {__jid} 包成 Jsoup 物件
  const fromMarker = (x) => {
    if (isMarker(x)) return wrapEl(x.__jid);
    if (Array.isArray(x) && x.length && x.every(isMarker)) return wrapEls(x.map((e) => e.__jid));
    return x;
  };
  // 要交回 Dart 的 Jsoup 物件換回 {__jid}
  const toMarker = (x) => {
    if (x != null && typeof x === 'object' && x.__jid !== undefined && typeof x.select === 'function') return { __jid: x.__jid };
    if (Array.isArray(x) && x.some((e) => e != null && typeof e === 'object' && e.__jid !== undefined)) return x.map(toMarker);
    return x;
  };
  const wrapEls = (ids) => {
    const arr = (ids || []).map(wrapEl);
    const def = (k, f) => Object.defineProperty(arr, k, { value: f, enumerable: false });
    def('size', () => arr.length);
    def('get', (i) => arr[i]);
    def('first', () => arr[0] || null);
    def('last', () => arr[arr.length - 1] || null);
    def('eq', (i) => wrapEls(arr[i] ? [arr[i].__jid] : []));
    def('isEmpty', () => arr.length === 0);
    def('text', () => arr.map((e) => e.text()).join(' '));
    def('html', () => arr.map((e) => e.html()).join('\n'));
    def('outerHtml', () => arr.map((e) => e.outerHtml()).join('\n'));
    def('attr', (k) => { for (const e of arr) { if (e.hasAttr(k)) return e.attr(k); } return ''; });
    def('eachText', () => arr.map((e) => e.text()));
    def('eachAttr', (k) => arr.map((e) => e.attr(k)));
    def('select', (css) => wrapEls(arr.flatMap((e) => J('select', e.__jid, String(css)))));
    def('toArray', () => arr.slice());
    def('toString', () => arr.map((e) => e.outerHtml()).join('\n'));
    return arr;
  };
  const Jsoup = {
    parse: (h) => wrapEl(J('parse', h == null ? '' : String(h))),
    parseBodyFragment: (h) => wrapEl(J('parse', h == null ? '' : String(h))),
    clean: (h) => String(h),
  };

  // ---- Java 類別（javax.crypto、java.util.Base64…） ----
  function SecretKeySpec(k) { this.__key = toBytes(k); this.getEncoded = () => this.__key; }
  function IvParameterSpec(v) { this.__iv = toBytes(v); }
  const Cipher = {
    ENCRYPT_MODE: 1, DECRYPT_MODE: 2,
    getInstance(t) {
      const c = { t: String(t), mode: 1, key: [], iv: null };
      c.init = (mode, key, iv) => {
        c.mode = mode;
        c.key = key && key.__key !== undefined ? key.__key : toBytes(key);
        c.iv = iv && iv.__iv !== undefined ? iv.__iv : (iv == null ? null : toBytes(iv));
      };
      c.doFinal = (d) => call('sym', c.t, c.mode === 1 ? 'enc' : 'dec', c.key, c.iv, toBytes(d));
      return c;
    },
  };
  const MessageDigest = {
    getInstance(alg) {
      let buf = [];
      return {
        update(b) { buf = buf.concat(toBytes(b)); },
        digest(b) {
          if (b !== undefined) buf = buf.concat(toBytes(b));
          const r = call('digest', String(alg), buf);
          buf = [];
          return r;
        },
        reset() { buf = []; },
      };
    },
  };
  const b64dec = (s) => call('b64bytes', Array.isArray(s) ? call('bytesStr', s, 'utf-8') : String(s));
  const Base64 = {
    getDecoder: () => ({ decode: b64dec }),
    getMimeDecoder: () => ({ decode: b64dec }),
    getUrlDecoder: () => ({ decode: (s) => b64dec(String(s).replace(/-/g, '+').replace(/_/g, '/')) }),
    getEncoder: () => ({
      encodeToString: (b) => call('b64encBytes', toBytes(b)),
      encode: (b) => toBytes(call('b64encBytes', toBytes(b))),
    }),
  };
  function JString(x, cs) {
    const s = Array.isArray(x) || x instanceof Uint8Array
      ? call('bytesStr', Array.from(x), typeof cs === 'string' ? cs : 'utf-8')
      : __String(x == null ? '' : x);
    return new.target ? new __String(s) : s;
  }
  const Mac = {
    getInstance(alg) {
      let k = [];
      let buf = [];
      return {
        init(key) { k = key && key.__key !== undefined ? key.__key : toBytes(key); },
        update(b) { buf = buf.concat(toBytes(b)); },
        doFinal(b) {
          if (b !== undefined) buf = buf.concat(toBytes(b));
          const r = call('hmac', __String(alg), k, buf);
          buf = [];
          return r;
        },
      };
    },
  };
  JString.valueOf = (x) => String(x);
  JString.format = (f, ...a) => { let i = 0; return String(f).replace(/%[sd]/g, () => String(a[i++])); };
  const Thread = { sleep() {} };
  const Arrays = {
    copyOfRange: (a, f, t) => Array.from(a).slice(f, t),
    copyOf: (a, n) => { const r = Array.from(a).slice(0, n); while (r.length < n) r.push(0); return r; },
    toString: (a) => '[' + Array.from(a).join(', ') + ']',
  };
  function HashMap() {
    const m = {};
    Object.defineProperty(m, 'put', { value: (k, v) => { m[k] = v; return v; } });
    Object.defineProperty(m, 'get', { value: (k) => m[k] ?? null });
    Object.defineProperty(m, 'containsKey', { value: (k) => k in m });
    return m;
  }
  const lang = { String: JString, Thread, System: { currentTimeMillis: () => Date.now() }, Math, Integer: { parseInt: (s, r) => parseInt(s, r || 10) } };
  const util = { Base64, Arrays, HashMap, UUID: { randomUUID: () => ({ toString: uuid }) } };
  const Packages = {
    java: {
      lang, util,
      security: { MessageDigest },
      net: { URLEncoder: { encode: (s, cs) => java.encodeURI(s, cs) }, URLDecoder: { decode: (s) => decodeURIComponent(String(s).replace(/\+/g, ' ')) } },
      nio: { charset: { StandardCharsets: { UTF_8: 'UTF-8', ISO_8859_1: 'ISO-8859-1' } } },
      io: {},
    },
    javax: { crypto: { Cipher, Mac, spec: { SecretKeySpec, IvParameterSpec } } },
    org: { jsoup: { Jsoup, nodes: {} } },
  };
  Object.assign(java, Packages.java);
  globalThis.Packages = Packages;
  globalThis.javax = Packages.javax;
  globalThis.org = Packages.org;
  const className = (c) => (c === JString ? 'String' : (c && c.name) || null);
  globalThis.JavaImporter = function (...pkgs) {
    const o = {};
    const def = (k, f) => Object.defineProperty(o, k, { value: f, enumerable: false });
    def('importPackage', (...ps) => { for (const p of ps) if (p) Object.assign(o, p); });
    def('importClass', (...cs) => { for (const c of cs) { const n = className(c); if (n) o[n] = c; } });
    for (const p of pkgs) if (p) Object.assign(o, p);
    return o;
  };
  // 匯入到全域時不要蓋掉 JS 本身的 String、Math…（下次執行前也會還原）
  const keep = new Set(['String', 'Math', 'Object', 'Array', 'JSON', 'Date', 'Number', 'Boolean']);
  globalThis.importPackage = (...pkgs) => {
    for (const p of pkgs) {
      if (!p) continue;
      for (const k of Object.keys(p)) if (!keep.has(k)) globalThis[k] = p[k];
    }
  };
  globalThis.importClass = (...cs) => { for (const c of cs) { const n = className(c); if (n && !keep.has(n)) globalThis[n] = c; } };
  const __mem = {};
  globalThis.cache = {
    get: (k) => __mem[k] ?? null, put: (k, v) => { __mem[k] = v; }, delete: (k) => { delete __mem[k]; },
    getFromMemory: (k) => __mem[k] ?? null, putMemory: (k, v) => { __mem[k] = v; }, deleteMemory: (k) => { delete __mem[k]; },
    getFile: (k) => __mem[k] ?? null, putFile: (k, v) => { __mem[k] = v; },
  };
  const withVars = (o) => o && Object.assign({}, o, {
    getVariable: () => java.get('__variable'),
    setVariable: (v) => java.put('__variable', v),
    get: (k) => java.get(k),
    put: (k, v) => java.put(k, v),
  });
  globalThis.java = java;
  globalThis.cookie = {
    getCookie: (t, k) => java.getCookie(t, k),
    getKey: (t, k) => java.getCookie(t, k),
    setCookie() {},
    replaceCookie() {},
    removeCookie() {},
  };
  // 每個書源的 jsLib 跑一次，留下一個能看到 jsLib 裡所有宣告的 eval
  globalThis.__novelLibs = {};
  globalThis.__novelLoadLib = (id, lib) => {
    globalThis.__novelLibs[id] = (0, eval)('(function(){' + lib + '\n;return function(__c){ return eval(__c); };})()');
    return true;
  };
  globalThis.__novelRun = () => {
    const f = globalThis.__novelLibId ? globalThis.__novelLibs[globalThis.__novelLibId] : null;
    return toMarker(f ? f(globalThis.__novelCode) : (function (__c) { return eval(__c); })(globalThis.__novelCode));
  };
  // 書源常常不加 var 就給全域變數賦值（例如 cookie = ...），會把內建的物件蓋掉：
  // 每次執行前還原
  const builtins = {
    java, cookie: globalThis.cookie, cache: globalThis.cache, Packages, javax: Packages.javax, org: Packages.org,
    JavaImporter: globalThis.JavaImporter, importPackage: globalThis.importPackage, importClass: globalThis.importClass,
    String: __String, Math, JSON, Object, Array, Date, Number, Boolean, parseInt, parseFloat,
  };
  globalThis.__novelSet = (m) => {
    Object.assign(globalThis, builtins);
    globalThis.__novelCode = m.code;
    globalThis.__novelLibId = m.libId;
    globalThis.result = fromMarker(m.result);
    globalThis.baseUrl = m.baseUrl;
    globalThis.src = m.src;
    globalThis.key = m.key;
    globalThis.page = m.page;
    globalThis.title = m.title;
    globalThis.chapter = m.chapter;
    globalThis.book = withVars(m.book);
    const s = withVars(m.source);
    s.getKey = () => m.source.bookSourceUrl;
    s.getLoginInfoMap = () => ({});
    s.getLoginInfo = () => '{}';
    s.getHeaderMap = () => ({});
    s.getLoginHeader = () => java.get('__loginHeader') || null;
    s.getLoginHeaderMap = () => { try { return JSON.parse(java.get('__loginHeader') || 'null'); } catch (e) { return null; } };
    s.putLoginHeader = (h) => java.put('__loginHeader', typeof h === 'string' ? h : JSON.stringify(h));
    s.removeLoginHeader = () => java.put('__loginHeader', '');
    s.putLoginInfo = () => true;
    globalThis.source = s;
  };
})();
''';
