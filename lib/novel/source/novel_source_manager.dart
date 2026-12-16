/// 小說書源（閱讀格式）的管理：匯入、開關、刪除，存在 `novel_sources.json`。
library;

import 'dart:convert';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/log.dart';
import 'package:venera/utils/io.dart';

import 'analyze_url.dart';
import 'book_source.dart';
import 'source_fetch.dart';
import 'source_js.dart';
import 'web_book.dart';

class SourceImportResult {
  int added = 0;
  int updated = 0;

  /// 非文字類（漫畫、聽書…）的書源：一樣存起來，但不拿來搜尋小說。
  int nonText = 0;
}

class NovelSourceManager with ChangeNotifier {
  NovelSourceManager._();

  static final NovelSourceManager _instance = NovelSourceManager._();

  factory NovelSourceManager() => _instance;

  List<BookSource> _sources = [];
  Future<void>? _loading;

  /// 每個書源的變數（@put、java.put），只放在記憶體。
  final _vars = <String, Map<String, String>>{};

  String get _path => FilePath.join(App.dataPath, 'novel_sources.json');

  List<BookSource> get sources => List.unmodifiable(_sources);

  /// 可以拿來搜尋小說的書源（啟用、文字類、有搜尋網址）。
  List<BookSource> get searchable => [
        for (final s in _sources)
          if (s.enabled && s.canSearch) s,
      ];

  Future<void> ensureLoaded() => _loading ??= _load();

  Future<void> _load() async {
    final f = File(_path);
    if (!await f.exists()) return;
    try {
      final text = await f.readAsString();
      final raw = await Isolate.run(() => jsonDecode(text));
      _sources = BookSource.parseList(raw);
    } catch (e) {
      Log.error('Novel sources', '讀取書源失敗：$e');
    }
    notifyListeners();
  }

  Future<void> _save() async {
    final raws = [for (final s in _sources) s.raw];
    final text = await Isolate.run(() => jsonEncode(raws));
    await File(_path).writeAsString(text);
  }

  BookSource? find(String url) {
    for (final s in _sources) {
      if (s.url == url) return s;
    }
    return null;
  }

  /// 匯入 JSON 文字（陣列或單一物件）。同一個網址的書源會被新的取代。
  Future<SourceImportResult> importText(String text) async {
    await ensureLoaded();
    final t = text.trim().replaceFirst('﻿', '');
    final Object? json;
    try {
      json = await Isolate.run(() => jsonDecode(t));
    } catch (_) {
      throw const FormatException('不是有效的書源 JSON');
    }
    final list = BookSource.parseList(json);
    if (list.isEmpty) throw const FormatException('裡面沒有書源');
    final result = SourceImportResult();
    final index = {for (var i = 0; i < _sources.length; i++) _sources[i].url: i};
    for (final s in list) {
      if (!s.isText) result.nonText++;
      final i = index[s.url];
      if (i != null) {
        _sources[i] = s;
        result.updated++;
      } else {
        index[s.url] = _sources.length;
        _sources.add(s);
        result.added++;
      }
    }
    await _save();
    notifyListeners();
    return result;
  }

  /// 從網址下載書源（訂閱網址或單一書源檔）。
  Future<SourceImportResult> importUrl(String url) async {
    final req = UrlRequest(url.trim())..headers['User-Agent'] = defaultUserAgent;
    final res = await appFetch(req);
    if (res.code >= 400) throw Exception('下載失敗（${res.code}）');
    return importText(res.body);
  }

  /// 檢查結果（存在每個書源的 duoCheck 欄位）寫回檔案。
  Future<void> saveChecks() async {
    notifyListeners();
    await _save();
  }

  Future<void> setEnabled(Iterable<BookSource> list, bool enabled) async {
    for (final s in list) {
      s.enabled = enabled;
    }
    notifyListeners();
    await _save();
  }

  Future<void> remove(Iterable<BookSource> list) async {
    final urls = {for (final s in list) s.url};
    _sources.removeWhere((s) => urls.contains(s.url));
    notifyListeners();
    await _save();
  }

  Map<String, String> varsOf(BookSource s) => _vars.putIfAbsent(s.url, () => {});

  WebBook webBook(BookSource s) => WebBook(
        s,
        fetch: appFetch,
        js: SourceJs.runner(s, appFetch),
        vars: varsOf(s),
      );
}
