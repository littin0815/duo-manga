import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/follow_update_scope.dart';
import 'package:venera/foundation/log.dart';
import 'package:venera/novel/novel_manager.dart';
import 'package:venera/novel/novel_models.dart';

/// 一本網路小說的追更狀態。
class NovelUpdateInfo {
  NovelUpdateInfo({this.newChapters = 0, this.checkedAt, this.latest = '', this.error});

  /// 上次讀完之後新出的章節數（0 = 沒有更新）。
  int newChapters;

  /// 上次檢查的時間。
  DateTime? checkedAt;

  /// 目前最新一章的標題。
  String latest;

  /// 上次檢查失敗的原因（成功就是 null）。
  String? error;

  Map<String, dynamic> toJson() => {
        'n': newChapters,
        if (checkedAt != null) 'at': checkedAt!.millisecondsSinceEpoch,
        'latest': latest,
        if (error != null) 'err': error,
      };

  factory NovelUpdateInfo.fromJson(Map m) => NovelUpdateInfo(
        newChapters: (m['n'] as num?)?.toInt() ?? 0,
        checkedAt: m['at'] is num ? DateTime.fromMillisecondsSinceEpoch((m['at'] as num).toInt()) : null,
        latest: m['latest']?.toString() ?? '',
        error: m['err']?.toString(),
      );
}

/// 網路小說追更：書架上的網路小說定時重抓目錄，記下新出了幾章。
/// 檢查的間隔、開 App 時檢查、固定時間，都和漫畫的追更共用同一組設定。
/// 打開那本書來讀就算看過了，新章節數歸零（和漫畫一樣）。
class NovelUpdates with ChangeNotifier {
  NovelUpdates._();

  static final NovelUpdates _instance = NovelUpdates._();

  factory NovelUpdates() => _instance;

  final _info = <String, NovelUpdateInfo>{};
  bool _loaded = false;

  /// 正在檢查時：已檢查幾本、總共幾本。
  bool running = false;
  int checked = 0;
  int total = 0;

  String get _path => '${App.dataPath}/novel_updates.json';

  void _load() {
    if (_loaded) return;
    _loaded = true;
    try {
      final f = File(_path);
      if (f.existsSync()) {
        final m = jsonDecode(f.readAsStringSync()) as Map;
        m.forEach((k, v) {
          if (v is Map) _info[k.toString()] = NovelUpdateInfo.fromJson(v);
        });
      }
    } catch (e) {
      Log.warning('NovelUpdates', 'load failed: $e');
    }
  }

  Future<void> _save() async {
    try {
      await File(_path).writeAsString(jsonEncode({
        for (final e in _info.entries) e.key: e.value.toJson(),
      }));
    } catch (e) {
      Log.warning('NovelUpdates', 'save failed: $e');
    }
  }

  NovelUpdateInfo? infoOf(String bookId) {
    _load();
    return _info[bookId];
  }

  /// 書架上的網路小說（追更的範圍）。
  List<Novel> books() => NovelManager().isReady ? NovelManager().onlineBooks() : const [];

  /// 有新章節的書，新的在前。
  List<Novel> updatedBooks() {
    _load();
    final list = [
      for (final b in books())
        if ((_info[b.id]?.newChapters ?? 0) > 0) b,
    ];
    list.sort((a, b) => (_info[b.id]!.checkedAt ?? DateTime(0))
        .compareTo(_info[a.id]!.checkedAt ?? DateTime(0)));
    return list;
  }

  /// 有新章節的書有幾本（首頁「追更」的數字用）。
  int get count => updatedBooks().length;

  /// 開始讀了：新章節數歸零。
  void markRead(String bookId) {
    _load();
    final i = _info[bookId];
    if (i == null || i.newChapters == 0) return;
    i.newChapters = 0;
    _save();
    notifyListeners();
  }

  /// 全部標成看過。
  void markAllRead() {
    _load();
    var changed = false;
    for (final i in _info.values) {
      if (i.newChapters > 0) {
        i.newChapters = 0;
        changed = true;
      }
    }
    if (!changed) return;
    _save();
    notifyListeners();
  }

  /// 檢查更新。[force]：不管間隔，每本都重新抓（「立即檢查」）；
  /// 否則只檢查超過追更間隔沒檢查過的書。
  Future<void> check({bool force = false}) async {
    if (running) return;
    await NovelManager().ensureInit();
    _load();
    final interval = Duration(hours: FollowUpdateScope.intervalHours);
    final now = DateTime.now();
    final todo = [
      for (final b in books())
        if (force ||
            _info[b.id]?.checkedAt == null ||
            now.difference(_info[b.id]!.checkedAt!) >= interval)
          b,
    ];
    if (todo.isEmpty) return;
    running = true;
    checked = 0;
    total = todo.length;
    notifyListeners();
    try {
      // 同時抓 3 本，別對網站一次發太多
      var next = 0;
      Future<void> worker() async {
        while (next < todo.length) {
          final b = todo[next++];
          await _checkOne(b);
          checked++;
          notifyListeners();
        }
      }

      await Future.wait([for (var i = 0; i < 3; i++) worker()]);
      await _save();
    } finally {
      running = false;
      notifyListeners();
    }
  }

  Future<void> _checkOne(Novel book) async {
    final info = _info[book.id] ??= NovelUpdateInfo();
    try {
      final added = await NovelManager().updateOnlineToc(book);
      if (added > 0) info.newChapters += added;
      final fresh = NovelManager().findBook(book.id);
      final toc = fresh?.toc ?? book.toc;
      info.latest = toc.isEmpty ? '' : toc.last.title;
      info.error = null;
    } catch (e) {
      info.error = e.toString().length > 120 ? '${e.toString().substring(0, 120)}…' : e.toString();
      Log.warning('NovelUpdates', 'check ${book.title} failed: $e');
    }
    info.checkedAt = DateTime.now();
  }
}
