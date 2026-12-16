/// 書源 JS 用到的 Java 功能（閱讀是用 Java 的 Rhino 跑 JS，書源會直接呼叫 Java 類別）：
/// 對稱加解密（AES、DES、3DES）、雜湊、HMAC、Jsoup 解析 HTML。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hash;
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'package:pointycastle/export.dart';

import 'rule_engine.dart';

class SourceJava {
  SourceJava._();

  static Uint8List bytesOf(Object? v) {
    if (v == null) return Uint8List(0);
    if (v is Uint8List) return v;
    if (v is List) return Uint8List.fromList([for (final e in v) (e as num).toInt() & 0xff]);
    return Uint8List.fromList(utf8.encode(v.toString()));
  }

  /// 對稱加解密。[transformation] 像 Java 的 `AES/CBC/PKCS5Padding`。
  static Uint8List symmetric(String transformation, bool encrypt, Uint8List key, Uint8List? iv, Uint8List data) {
    final parts = transformation.toUpperCase().split('/');
    final alg = parts[0].trim();
    final mode = parts.length > 1 ? parts[1].trim() : 'ECB';
    final padding = parts.length > 2 ? parts[2].trim() : 'PKCS5PADDING';
    if (alg == 'DES') {
      // 單 DES = 三把一樣的鑰匙的 3DES
      final k = key.length >= 8 ? key.sublist(0, 8) : (Uint8List(8)..setAll(0, key));
      key = Uint8List(24)
        ..setAll(0, k)
        ..setAll(8, k)
        ..setAll(16, k);
    } else if (alg != 'AES' && key.length == 16) {
      // 3DES 兩把鑰匙：K3 = K1
      key = Uint8List(24)
        ..setAll(0, key)
        ..setAll(16, key.sublist(0, 8));
    }
    BlockCipher engine() => switch (alg) {
          'AES' => AESEngine(),
          'DES' || 'DESEDE' || 'TRIPLEDES' || '3DES' => DESedeEngine(),
          _ => throw ArgumentError('不支援的加密演算法 $alg'),
        };
    if (mode == 'GCM') {
      final c = GCMBlockCipher(engine())
        ..init(encrypt, AEADParameters(KeyParameter(key), 128, iv ?? Uint8List(12), Uint8List(0)));
      return c.process(data);
    }
    final e = engine();
    final ivBytes = iv ?? Uint8List(e.blockSize);
    if (mode == 'CTR') {
      final c = CTRStreamCipher(e)..init(encrypt, ParametersWithIV(KeyParameter(key), ivBytes));
      return c.process(data);
    }
    final BlockCipher m = switch (mode) {
      'CBC' => CBCBlockCipher(e),
      'CFB' => CFBBlockCipher(e, e.blockSize),
      'OFB' => OFBBlockCipher(e, e.blockSize),
      _ => ECBBlockCipher(e),
    };
    CipherParameters params = KeyParameter(key);
    if (mode != 'ECB') params = ParametersWithIV(params, ivBytes);
    if (padding.startsWith('PKCS')) {
      final c = PaddedBlockCipherImpl(PKCS7Padding(), m)
        ..init(encrypt, PaddedBlockCipherParameters<CipherParameters, CipherParameters?>(params, null));
      return c.process(data);
    }
    // NoPadding / ZeroPadding：不足一塊補 0
    m.init(encrypt, params);
    final bs = m.blockSize;
    var input = data;
    if (input.length % bs != 0) {
      input = Uint8List(input.length + bs - input.length % bs)..setAll(0, data);
    }
    final out = Uint8List(input.length);
    for (var i = 0; i < input.length; i += bs) {
      m.processBlock(input, i, out, i);
    }
    if (!encrypt && padding == 'ZEROPADDING') {
      var end = out.length;
      while (end > 0 && out[end - 1] == 0) {
        end--;
      }
      return out.sublist(0, end);
    }
    return out;
  }

  static Uint8List digest(String algorithm, Uint8List data) {
    final h = _hash(algorithm);
    return Uint8List.fromList(h.convert(data).bytes);
  }

  static Uint8List hmac(String algorithm, Uint8List key, Uint8List data) {
    final h = _hash(algorithm.toUpperCase().replaceFirst('HMAC', ''));
    return Uint8List.fromList(hash.Hmac(h, key).convert(data).bytes);
  }

  static hash.Hash _hash(String algorithm) => switch (algorithm.toUpperCase().replaceAll('-', '')) {
        'MD5' => hash.md5,
        'SHA1' || 'SHA' => hash.sha1,
        'SHA224' => hash.sha224,
        'SHA256' => hash.sha256,
        'SHA384' => hash.sha384,
        'SHA512' => hash.sha512,
        _ => throw ArgumentError('不支援的雜湊演算法 $algorithm'),
      };

  static String hex(List<int> bytes) => bytes.map((b) => (b & 0xff).toRadixString(16).padLeft(2, '0')).join();

  static Uint8List unhex(String s) {
    final h = s.replaceAll(RegExp(r'\s'), '');
    return Uint8List.fromList([
      for (var i = 0; i + 1 < h.length; i += 2) int.parse(h.substring(i, i + 2), radix: 16),
    ]);
  }

  /// hutool 的 decryptStr：資料是十六進位字串就當 hex，否則當 Base64。
  static Uint8List decodeCipherText(Object? v) {
    if (v is List) return bytesOf(v);
    final s = (v ?? '').toString().trim();
    if (s.isNotEmpty && s.length.isEven && RegExp(r'^[0-9a-fA-F]+$').hasMatch(s)) return unhex(s);
    return base64.decode(base64.normalize(s.replaceAll(RegExp(r'\s'), '').replaceAll('-', '+').replaceAll('_', '/')));
  }
}

/// 一次 JS 執行用的 Jsoup 物件表：JS 那邊只拿到編號。
class JsoupStore {
  final _nodes = <dom.Node>[];
  final _ids = <dom.Node, int>{};

  int add(dom.Node n) => _add(n);

  dom.Node? node(Object? id) => _get(id);

  int _add(dom.Node n) {
    final old = _ids[n];
    if (old != null) return old;
    _nodes.add(n);
    return _ids[n] = _nodes.length - 1;
  }

  dom.Node? _get(Object? id) {
    final i = (id as num?)?.toInt();
    return i != null && i >= 0 && i < _nodes.length ? _nodes[i] : null;
  }

  Object? call(String op, List args) {
    String a(int i) => i < args.length && args[i] != null ? args[i].toString() : '';
    switch (op) {
      case 'parse':
        return _add(html_parser.parse(a(0)));
      case 'select':
        final n = _get(args[0]);
        if (n == null) return <int>[];
        return [for (final e in AnalyzeRule.cssSelect(n, a(1))) _add(e)];
      case 'children':
        final n = _get(args[0]);
        return n is dom.Element || n is dom.Document
            ? [for (final e in n!.children) _add(e)]
            : <int>[];
      case 'parent':
        final p = _get(args[0])?.parent;
        return p == null ? null : _add(p);
      case 'body':
        final n = _get(args[0]);
        final b = n is dom.Document ? n.body : null;
        return b == null ? null : _add(b);
      case 'prop':
        return _prop(_get(args[0]), a(1), a(2));
    }
    return null;
  }

  static String _prop(dom.Node? n, String prop, String arg) {
    if (n == null) return '';
    final el = n is dom.Document ? n.documentElement : n;
    switch (prop) {
      case 'text':
        return (n.text ?? '').replaceAll(RegExp(r'\s+'), ' ').trim();
      case 'ownText':
        return [
          for (final t in n.nodes.whereType<dom.Text>()) t.text.trim(),
        ].where((e) => e.isNotEmpty).join(' ');
      case 'html':
        return el is dom.Element ? el.innerHtml.trim() : '';
      case 'outerHtml':
        return n is dom.Document ? n.outerHtml : (el is dom.Element ? el.outerHtml : n.text ?? '');
      case 'attr':
        return el is dom.Element ? (el.attributes[arg] ?? '') : '';
      case 'hasAttr':
        return el is dom.Element && el.attributes.containsKey(arg) ? 'true' : '';
      case 'tagName':
        return el is dom.Element ? (el.localName ?? '') : '';
      case 'id':
        return el is dom.Element ? el.id : '';
      case 'className':
        return el is dom.Element ? el.className : '';
      case 'title':
        return n is dom.Document ? (n.querySelector('title')?.text.trim() ?? '') : '';
      case 'data':
        return el is dom.Element ? el.nodes.whereType<dom.Text>().map((t) => t.text).join() : '';
    }
    return '';
  }
}
