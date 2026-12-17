import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:uuid/uuid.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/log.dart';
import 'package:venera/foundation/sqlite_connection.dart';
import 'package:venera/novel/epub_parser.dart';
import 'package:venera/novel/novel_models.dart';
import 'package:venera/novel/novel_sort.dart';
import 'package:venera/novel/source/novel_source_manager.dart';
import 'package:venera/novel/source/source_fetch.dart';
import 'package:venera/novel/source/web_book.dart';
import 'package:venera/novel/txt_parser.dart';
import 'package:venera/utils/io.dart';

/// 匯入進度：(第幾本, 總共幾本, 目前的檔名)。
typedef NovelImportProgress = void Function(int done, int total, String name);

class NovelImportResult {
  int imported = 0;
  int skipped = 0;
  final failed = <String>[];
}

/// 小說書庫：`novels.db` 加上 `資料夾/novels/<書>/` 裡的檔案。
///
/// 和漫畫的資料完全分開（見 docs/novel-reader-plan.md）。
class NovelManager with ChangeNotifier {
  NovelManager._();

  static final NovelManager _instance = NovelManager._();

  factory NovelManager() => _instance;

  late Database _db;
  late String root;
  bool _ready = false;
  Future<void>? _init;

  String get _dbPath => '${App.dataPath}/novels.db';

  Future<void> ensureInit() => _init ??= _doInit().then((_) {
        // 修好以前書源規則壞掉時存成整頁 HTML 的書名、簡介、封面（背景跑，不擋開啟）
        Future.delayed(const Duration(seconds: 3), repairOnlineBooks);
        // 進度改成照整本書的字數算：以前存的重算一次
        Future.delayed(const Duration(seconds: 4), recomputePercents);
      });

  Future<void> _doInit() async {
    root = FilePath.join(App.dataPath, 'novels');
    await Directory(root).create(recursive: true);
    _db = DatabaseGateway.instance.openManaged(_dbPath);
    _db.execute('''
      create table if not exists series (
        id text primary key,
        key text not null,
        title text not null,
        cover_mode text not null default 'first',
        custom_cover text,
        created_at int not null
      );
    ''');
    _db.execute('''
      create table if not exists books (
        id text primary key,
        series_id text not null,
        title text not null,
        author text not null default '',
        format text not null,
        file text not null,
        cover text,
        sub_series text not null default '',
        series_index real,
        year int,
        sort_key real not null default 0,
        sections text not null,
        toc text not null,
        language text not null default '',
        source_size int not null default 0,
        created_at int not null,
        section int not null default 0,
        offset int not null default 0,
        percent real not null default 0,
        read_at int
      );
    ''');
    // 書櫃上拖曳排過的順序（series id → 位置）
    _db.execute('''
      create table if not exists shelf_order (
        id text primary key,
        pos int not null
      );
    ''');
    // 稍後閱讀（book id → 加入的時間）
    _db.execute('''
      create table if not exists read_later (
        id text primary key,
        time int not null
      );
    ''');
    // 收藏的資料夾（和漫畫收藏一樣分類用；放的是第一層的套書或單本）
    _db.execute('''
      create table if not exists folders (
        name text primary key,
        pos int not null
      );
    ''');
    _db.execute('''
      create table if not exists folder_items (
        folder text not null,
        series_id text not null,
        time int not null,
        primary key (folder, series_id)
      );
    ''');
    _ready = true;
    // 上次「閱讀（不加入書架）」沒清掉的暫存書
    for (final r in _db.select("select id from series where key like 'preview:%'")) {
      await _deleteSeriesById(r['id'] as String);
    }
  }

  /// 不是「閱讀（不加入書架）」暫存的書。
  static const _notPreview =
      "series_id not in (select id from series where key like 'preview:%')";

  Future<void> _deleteSeriesById(String id) async {
    for (final r in _db.select('select id from books where series_id = ?', [id])) {
      final bid = r['id'] as String;
      _db.execute('delete from books where id = ?', [bid]);
      _cache.remove(bid);
      await Directory(FilePath.join(root, bid)).delete(recursive: true).catchError((_) => Directory(''));
    }
    _db.execute('delete from series where id = ?', [id]);
    _db.execute('delete from folder_items where series_id = ?', [id]);
  }

  bool get isReady => _ready;

  /// 書庫裡總共幾本書（主畫面「本機」的數字用）。
  int get bookCount => _ready
      ? (_db.select('select count(*) as c from books where $_notPreview').first['c'] as int)
      : 0;

  /// 讀過的書，最近讀的在前（主畫面「歷史」用）。
  List<Novel> recentlyRead({int limit = 20}) => _ready
      ? [
          for (final r in _db.select(
              'select * from books where read_at is not null and $_notPreview order by read_at desc limit ?',
              [limit]))
            _bookFromRow(r),
        ]
      : const [];

  /// 讀過幾本書（主畫面「歷史」的數字用）。
  int get readCount => _ready
      ? (_db.select('select count(*) as c from books where read_at is not null and $_notPreview')
          .first['c'] as int)
      : 0;

  String bookDir(Novel n) => FilePath.join(root, n.id);

  /// 匯入時沒有複製、直接讀原本位置的書（file 存的是完整路徑）。
  /// Android 選資料夾拿到的是 android://primary:Download/... 這種路徑（flutter_saf）。
  static bool isLinked(Novel n) =>
      n.file.startsWith('/') ||
      n.file.startsWith('android://') ||
      RegExp(r'^[A-Za-z]:[\\/]').hasMatch(n.file);

  /// 書的檔案（EPUB／TXT）的完整路徑。
  String filePathOf(Novel n) => isLinked(n) ? n.file : FilePath.join(bookDir(n), n.file);

  String? coverPathOf(Novel n) =>
      n.cover == null ? null : FilePath.join(bookDir(n), n.cover!);

  /// 第一層封面的檔案路徑（自訂封面或那本書的封面）。
  String? seriesCoverPath(NovelSeries s) {
    if (s.coverMode == SeriesCoverMode.custom && s.customCover != null) {
      final path = FilePath.join(root, '_series', s.customCover!);
      if (File(path).existsSync()) return path;
    }
    final book = s.coverBook ?? (s.books.isEmpty ? null : s.books.first);
    return book == null ? null : coverPathOf(book);
  }

  Novel _bookFromRow(Row r) {
    List<T> list<T>(String col, T Function(Map) f) {
      final v = jsonDecode(r[col] as String);
      return [for (final e in v as List) f(e as Map)];
    }

    return Novel(
      id: r['id'] as String,
      title: r['title'] as String,
      author: r['author'] as String,
      format: NovelFormat.fromName(r['format'] as String),
      file: r['file'] as String,
      cover: r['cover'] as String?,
      seriesId: r['series_id'] as String,
      subSeries: r['sub_series'] as String,
      seriesIndex: (r['series_index'] as num?)?.toDouble(),
      year: r['year'] as int?,
      sortKey: (r['sort_key'] as num).toDouble(),
      sections: list('sections', NovelSection.fromJson),
      toc: list('toc', NovelTocEntry.fromJson),
      language: r['language'] as String,
      createdAt: DateTime.fromMillisecondsSinceEpoch(r['created_at'] as int),
      section: r['section'] as int,
      offset: r['offset'] as int,
      percent: (r['percent'] as num).toDouble(),
      readAt: r['read_at'] == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(r['read_at'] as int),
    );
  }

  /// 全部套書，最近讀的在前，沒讀過的照匯入時間（新的在前）。
  List<NovelSeries> allSeries() {
    if (!_ready) return const [];
    final books = <String, List<Novel>>{};
    for (final r in _db.select('select * from books order by sort_key')) {
      final b = _bookFromRow(r);
      books.putIfAbsent(b.seriesId, () => []).add(b);
    }
    final out = <NovelSeries>[];
    for (final r in _db.select("select * from series where key not like 'preview:%'")) {
      final id = r['id'] as String;
      final list = books[id];
      if (list == null || list.isEmpty) continue;
      out.add(NovelSeries(
        id: id,
        title: r['title'] as String,
        books: list,
        coverMode: SeriesCoverMode.fromName(r['cover_mode'] as String?),
        customCover: r['custom_cover'] as String?,
        createdAt: DateTime.fromMillisecondsSinceEpoch(r['created_at'] as int),
      ));
    }
    out.sort((a, b) {
      final ra = a.readAt, rb = b.readAt;
      if (ra != null && rb != null) return rb.compareTo(ra);
      if (ra != null) return -1;
      if (rb != null) return 1;
      return b.createdAt.compareTo(a.createdAt);
    });
    // 拖曳排過：照排好的順序；之後才加入的（沒排過）放最前面
    final pos = {
      for (final r in _db.select('select id, pos from shelf_order')) r['id'] as String: r['pos'] as int,
    };
    if (pos.isEmpty) return out;
    final ordered = out.where((s) => pos.containsKey(s.id)).toList()
      ..sort((a, b) => pos[a.id]!.compareTo(pos[b.id]!));
    return [...out.where((s) => !pos.containsKey(s.id)), ...ordered];
  }

  /// 書櫃上把第 [from] 個（套書或單本）拖到第 [to] 個位置。
  void moveSeries(int from, int to) {
    final ids = [for (final s in allSeries()) s.id];
    if (from < 0 || from >= ids.length) return;
    to = to.clamp(0, ids.length - 1);
    if (from == to) return;
    ids.insert(to, ids.removeAt(from));
    _db.execute('delete from shelf_order');
    for (var i = 0; i < ids.length; i++) {
      _db.execute('insert into shelf_order (id, pos) values (?, ?)', [ids[i], i]);
    }
    notifyListeners();
  }

  NovelSeries? findSeries(String id) {
    for (final s in allSeries()) {
      if (s.id == id) return s;
    }
    return null;
  }

  Novel? findBook(String id) {
    if (!_ready) return null;
    final rows = _db.select('select * from books where id = ?', [id]);
    return rows.isEmpty ? null : _bookFromRow(rows.first);
  }

  // ---------- 匯入 ----------

  static bool isNovelFile(String name) {
    final lower = name.toLowerCase();
    return lower.endsWith('.epub') || lower.endsWith('.txt');
  }

  /// 匯入資料夾：裡面的每個子資料夾是一套；直接放在選的資料夾裡的檔案，
  /// 沒有子資料夾時整個資料夾算一套，有子資料夾時每本各自一套。
  /// [copy] 為 false 時 EPUB 不複製進 App，直接讀原本的檔案（原檔不能移走）；
  /// TXT 匯入時會轉成 UTF-8，一律存一份。
  Future<NovelImportResult> importDirectory(
    Directory dir, {
    NovelImportProgress? onProgress,
    bool copy = true,
    Set<String> skip = const {},
  }) async {
    await ensureInit();
    final groups = <String, List<File>>{};
    final rootFiles = <File>[];
    Future<void> walk(Directory d, String? group) async {
      final entries = await d.list().toList();
      for (final e in entries) {
        // [skip]：已經當成漫畫匯入的 EPUB
        if (e is File && isNovelFile(e.name) && !skip.contains(e.path)) {
          if (group == null) {
            rootFiles.add(e);
          } else {
            groups.putIfAbsent(group, () => []).add(e);
          }
        } else if (e is Directory) {
          // 子資料夾裡的子資料夾併到同一套
          await walk(e, group ?? e.name);
        }
      }
    }

    await walk(dir, null);
    final jobs = <(File, String?)>[];
    if (groups.isEmpty) {
      for (final f in rootFiles) {
        jobs.add((f, rootFiles.length > 1 ? 'dir:${dir.name}' : null));
      }
    } else {
      for (final f in rootFiles) {
        jobs.add((f, null));
      }
      for (final g in groups.entries) {
        for (final f in g.value) {
          jobs.add((f, 'dir:${g.key}'));
        }
      }
    }
    return _importJobs(jobs, onProgress, copy: copy);
  }

  Future<NovelImportResult> importFiles(
    List<File> files, {
    NovelImportProgress? onProgress,
  }) async {
    await ensureInit();
    return _importJobs([for (final f in files) (f, null)], onProgress);
  }

  Future<NovelImportResult> _importJobs(
    List<(File, String?)> jobs,
    NovelImportProgress? onProgress, {
    bool copy = true,
  }) async {
    final result = NovelImportResult();
    final touched = <String>{};
    for (var i = 0; i < jobs.length; i++) {
      final (file, groupKey) = jobs[i];
      onProgress?.call(i, jobs.length, file.name);
      try {
        final seriesId = await _importOne(file, groupKey, copy: copy);
        if (seriesId == null) {
          result.skipped++;
        } else {
          result.imported++;
          touched.add(seriesId);
        }
      } catch (e, s) {
        Log.error('Novel', 'Import ${file.name} failed: $e', s);
        result.failed.add('${file.name}：$e');
      }
    }
    onProgress?.call(jobs.length, jobs.length, '');
    for (final id in touched) {
      _reorder(id);
    }
    notifyListeners();
    return result;
  }

  /// 匯入一本；回傳所屬套書的 id，已經有同一本就回傳 null。
  Future<String?> _importOne(File file, String? groupKey, {bool copy = true}) async {
    final bytes = await file.readAsBytes();
    final name = file.name;
    final isEpub = name.toLowerCase().endsWith('.epub');
    final id = const Uuid().v4();
    final dir = Directory(FilePath.join(root, id));
    await dir.create(recursive: true);
    try {
      final _Parsed parsed = await Isolate.run(
        () => isEpub ? _parseEpub(bytes, name) : _parseTxt(bytes, name),
      );
      final meta = parsed.meta;
      // 同一套裡已經有同名、同大小的書：略過
      String? seriesId = groupKey != null
          ? _seriesByKey(groupKey)
          : meta.seriesName.isNotEmpty
              ? _seriesByKey('meta:${meta.seriesName}')
              : null;
      if (seriesId != null) {
        final dup = _db.select(
          'select id from books where series_id = ? and title = ? and source_size = ?',
          [seriesId, meta.title, bytes.length],
        );
        if (dup.isNotEmpty) {
          await dir.delete(recursive: true);
          return null;
        }
      }
      final String fileName;
      if (isEpub && !copy) {
        // 不複製：記住原本的完整路徑
        fileName = file.path.startsWith('android://') ? file.path : file.absolute.path;
        Log.info('Novel', 'Linked import (no copy): $fileName');
      } else {
        fileName = isEpub ? 'book.epub' : 'content.txt';
        await File(FilePath.join(dir.path, fileName))
            .writeAsBytes(isEpub ? bytes : parsed.text!);
      }
      String? cover;
      if (parsed.cover != null) {
        final ext = (meta.coverPath ?? 'cover.jpg').split('.').last.toLowerCase();
        cover = 'cover.${ext.length <= 4 ? ext : 'jpg'}';
        await File(FilePath.join(dir.path, cover)).writeAsBytes(parsed.cover!);
      }
      final now = DateTime.now().millisecondsSinceEpoch;
      if (seriesId == null) {
        seriesId = const Uuid().v4();
        final key = groupKey ??
            (meta.seriesName.isNotEmpty ? 'meta:${meta.seriesName}' : 'book:$id');
        final title = groupKey != null && groupKey.startsWith('dir:')
            ? groupKey.substring(4)
            : meta.title;
        _db.execute(
          'insert into series (id, key, title, created_at) values (?, ?, ?, ?)',
          [seriesId, key, title, now],
        );
      }
      _db.execute(
        '''insert into books (id, series_id, title, author, format, file, cover,
           sub_series, series_index, year, sections, toc, language, source_size,
           created_at) values (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)''',
        [
          id,
          seriesId,
          meta.title,
          meta.author,
          isEpub ? 'epub' : 'txt',
          fileName,
          cover,
          meta.seriesName,
          meta.seriesIndex,
          meta.year,
          jsonEncode([for (final s in meta.sections) s.toJson()]),
          jsonEncode([for (final t in meta.toc) t.toJson()]),
          meta.language,
          bytes.length,
          now,
        ],
      );
      return seriesId;
    } catch (e) {
      await dir.delete(recursive: true).catchError((_) => dir);
      rethrow;
    }
  }

  String? _seriesByKey(String key) {
    final rows = _db.select('select id from series where key = ?', [key]);
    return rows.isEmpty ? null : rows.first['id'] as String;
  }

  /// 重新排一套書的順序。
  void _reorder(String seriesId) {
    final rows = _db.select(
      'select id, title, sub_series, series_index, year from books where series_id = ?',
      [seriesId],
    );
    final books = [
      for (final r in rows)
        SortableBook(
          title: r['title'] as String,
          subSeries: r['sub_series'] as String,
          seriesIndex: (r['series_index'] as num?)?.toDouble(),
          year: r['year'] as int?,
        ),
    ];
    final order = NovelSort.order(books);
    for (var i = 0; i < order.length; i++) {
      _db.execute('update books set sort_key = ? where id = ?',
          [i.toDouble(), rows[order[i]]['id']]);
    }
  }

  // ---------- 管理 ----------

  Future<void> deleteBook(Novel book) async {
    _db.execute('delete from books where id = ?', [book.id]);
    _cache.remove(book.id);
    await Directory(bookDir(book)).delete(recursive: true).catchError((_) => Directory(''));
    final left = _db.select('select count(*) c from books where series_id = ?',
        [book.seriesId]).first['c'] as int;
    if (left == 0) _db.execute('delete from series where id = ?', [book.seriesId]);
    notifyListeners();
  }

  Future<void> deleteSeries(NovelSeries series) async {
    for (final b in series.books) {
      _db.execute('delete from books where id = ?', [b.id]);
      _cache.remove(b.id);
      await Directory(bookDir(b)).delete(recursive: true).catchError((_) => Directory(''));
    }
    _db.execute('delete from series where id = ?', [series.id]);
    notifyListeners();
  }

  /// 把幾本書搬到另一套；原本的套書空了就刪掉。
  void moveBooks(List<Novel> books, String targetSeriesId) {
    final from = <String>{};
    for (final b in books) {
      if (b.seriesId == targetSeriesId) continue;
      from.add(b.seriesId);
      _db.execute('update books set series_id = ? where id = ?', [targetSeriesId, b.id]);
    }
    for (final id in from) {
      final left = _db.select('select count(*) c from books where series_id = ?', [id]).first['c'] as int;
      if (left == 0) _db.execute('delete from series where id = ?', [id]);
    }
    _reorder(targetSeriesId);
    notifyListeners();
  }

  /// 把一本書移出套書，自己變成單獨的一本。
  void moveBookOut(Novel book) {
    final id = const Uuid().v4();
    _db.execute(
      'insert into series (id, key, title, created_at) values (?, ?, ?, ?)',
      [id, 'manual:$id', book.title, DateTime.now().millisecondsSinceEpoch],
    );
    moveBooks([book], id);
  }

  void renameSeries(NovelSeries series, String title) {
    _db.execute('update series set title = ? where id = ?', [title, series.id]);
    notifyListeners();
  }

  /// 第一層封面：第一本／最後閱讀／自訂圖片（[image] 是圖片的位元組）。
  Future<void> setSeriesCover(
    NovelSeries series,
    SeriesCoverMode mode, {
    Uint8List? image,
    String ext = 'jpg',
  }) async {
    String? custom = series.customCover;
    if (mode == SeriesCoverMode.custom) {
      if (image == null) return;
      final dir = Directory(FilePath.join(root, '_series'));
      await dir.create(recursive: true);
      // 換檔名，讓顯示封面的地方不會用到舊的快取
      final name = '${series.id}_${DateTime.now().millisecondsSinceEpoch}.$ext';
      await File(FilePath.join(dir.path, name)).writeAsBytes(image);
      if (custom != null) {
        await File(FilePath.join(dir.path, custom)).delete().catchError((_) => File(''));
      }
      custom = name;
    }
    _db.execute(
      'update series set cover_mode = ?, custom_cover = ? where id = ?',
      [mode.name, custom, series.id],
    );
    notifyListeners();
  }

  static const _customCoverPrefix = 'custom_cover_';

  /// 這本書的封面是不是使用者換過的。
  bool hasCustomCover(Novel book) =>
      book.cover?.startsWith(_customCoverPrefix) ?? false;

  /// 匯入時從書裡取出的原本封面（cover.jpg 之類）；沒有是 null。
  String? _originalCover(Novel book) {
    final dir = Directory(bookDir(book));
    if (!dir.existsSync()) return null;
    for (final f in dir.listSync()) {
      final name = f.path.split(RegExp(r'[/\\]')).last;
      if (f is File && name.startsWith('cover.')) return name;
    }
    return null;
  }

  /// 換這本書的封面（[image] 是圖片的位元組）；[image] 為 null 是改回原本的。
  Future<void> setBookCover(Novel book, Uint8List? image, {String ext = 'jpg'}) async {
    final old = book.cover;
    String? cover;
    if (image != null) {
      // 換檔名，讓顯示封面的地方不會用到舊的快取
      cover = '$_customCoverPrefix${DateTime.now().millisecondsSinceEpoch}.$ext';
      await File(FilePath.join(bookDir(book), cover)).writeAsBytes(image);
    } else {
      cover = _originalCover(book);
    }
    if (old != null && old.startsWith(_customCoverPrefix) && old != cover) {
      await File(FilePath.join(bookDir(book), old)).delete().catchError((_) => File(''));
    }
    _db.execute('update books set cover = ? where id = ?', [cover, book.id]);
    notifyListeners();
  }

  void saveProgress(Novel book, int section, int offset, double percent) {
    book
      ..section = section
      ..offset = offset
      ..percent = percent
      ..readAt = DateTime.now();
    _db.execute(
      'update books set section = ?, offset = ?, percent = ?, read_at = ? where id = ?',
      [section, offset, percent, book.readAt!.millisecondsSinceEpoch, book.id],
    );
    _progressChanged();
  }

  /// 刪除閱讀紀錄：從最近閱讀拿掉，進度歸零（書本身留在書架上）。
  void forgetRead(Novel book) {
    book
      ..section = 0
      ..offset = 0
      ..percent = 0
      ..readAt = null;
    _db.execute(
      'update books set section = 0, offset = 0, percent = 0, read_at = null where id = ?',
      [book.id],
    );
    notifyListeners();
  }

  Timer? _notifyTimer;

  /// 讀書時進度一直變，書架不用每一頁都重新整理。
  void _progressChanged() {
    _notifyTimer?.cancel();
    _notifyTimer = Timer(const Duration(seconds: 2), notifyListeners);
  }

  // ---------- 整本書的進度 ----------

  final _weights = <String, List<int>>{};

  /// 每一段的份量（大約的字數，插圖一張算 50 字），算整本書的進度用。
  /// 網路書還沒抓的章節不知道多長，回傳 null（每章當一樣長）。
  Future<List<int>?> sectionWeights(Novel book) async {
    final n = book.sections.length;
    final cached = _weights[book.id];
    if (cached != null && cached.length == n) return cached;
    List<int>? w;
    if (book.format == NovelFormat.txt) {
      w = [for (final s in book.sections) s.end - s.start < 1 ? 1 : s.end - s.start];
    } else if (book.format == NovelFormat.epub) {
      final file = File(FilePath.join(bookDir(book), 'weights2.json'));
      try {
        if (await file.exists()) {
          final list = [
            for (final e in jsonDecode(await file.readAsString()) as List) (e as num).toInt(),
          ];
          if (list.length == n) w = list;
        }
      } catch (_) {}
      if (w == null) {
        final refs = [for (final s in book.sections) s.ref];
        if (isLinked(book)) {
          final src = await _source(book);
          if (src is EpubBook) w = [for (final r in refs) _textWeight(src.read(r))];
        } else {
          final path = filePathOf(book);
          w = await Isolate.run(() {
            final eb = EpubBook.open(File(path).readAsBytesSync());
            return [for (final r in refs) _textWeight(eb.read(r))];
          });
        }
        if (w != null) {
          try {
            await file.writeAsString(jsonEncode(w));
          } catch (_) {}
        }
      }
    }
    if (w == null) return null;
    _weights[book.id] = w;
    return w;
  }

  static int _textWeight(Uint8List? bytes) {
    if (bytes == null) return 1;
    final s = utf8.decode(bytes, allowMalformed: true);
    final images = RegExp(r'<(img|image)\b', caseSensitive: false).allMatches(s).length;
    final text = s
        .replaceAll(RegExp(r'<head[\s\S]*?</head>', caseSensitive: false), '')
        .replaceAll(RegExp(r'<[^>]*>'), '')
        .replaceAll(RegExp(r'&[a-zA-Z#0-9]+;'), ' ')
        .replaceAll(RegExp(r'\s+'), '');
    final w = text.length + images * 50;
    return w < 1 ? 1 : w;
  }

  /// 整本書讀了多少：前面各段的字數，加上這一段讀到的比例 [within]（0～1）。
  /// 沒有 [weights] 時每段當一樣長。
  static double bookPercent(Novel book, int section, double within, List<int>? weights) {
    final n = book.sections.length;
    if (n == 0) return 0;
    final s = section.clamp(0, n - 1);
    final w = within.clamp(0.0, 1.0);
    if (weights == null || weights.length != n) return ((s + w) / n).clamp(0.0, 1.0);
    var total = 0, before = 0;
    for (var i = 0; i < n; i++) {
      total += weights[i];
      if (i < s) before += weights[i];
    }
    if (total <= 0) return ((s + w) / n).clamp(0.0, 1.0);
    return ((before + weights[s] * w) / total).clamp(0.0, 1.0);
  }

  bool _recomputing = false;

  /// 以前的進度是每段當一樣長算的（或插圖算的字數不同）：照字數重算一次（只做一次）。
  Future<void> recomputePercents() async {
    if (_recomputing) return;
    _recomputing = true;
    try {
      await ensureInit();
      final marker = File(FilePath.join(root, '.percent_by_text2'));
      if (await marker.exists()) return;
      var changed = false;
      for (final r in _db.select(
          "select id from books where read_at is not null and format != ? and $_notPreview",
          [NovelFormat.online.name])) {
        final book = findBook(r['id'] as String);
        if (book == null || book.sections.isEmpty) continue;
        try {
          final w = await sectionWeights(book);
          if (w == null) continue;
          final s = book.section.clamp(0, book.sections.length - 1);
          // 段內的位置：offset 是這一段的第幾個字
          final within = book.percent >= 1 ? 1.0 : book.offset / w[s];
          final p = book.percent >= 1 ? 1.0 : bookPercent(book, s, within, w);
          if ((p - book.percent).abs() < 0.001) continue;
          book.percent = p;
          _db.execute('update books set percent = ? where id = ?', [p, book.id]);
          changed = true;
        } catch (e) {
          Log.warning('Novel', 'Recompute percent ${book.title} failed: $e');
        }
      }
      await marker.writeAsString('1');
      if (changed) notifyListeners();
    } finally {
      _recomputing = false;
    }
  }

  // ---------- 內容 ----------

  final _cache = <String, Object>{}; // id -> EpubBook 或 String（TXT 全文）

  Future<Object> _source(Novel book) async {
    final cached = _cache[book.id];
    if (cached != null) return cached;
    // 只留最近開的兩本
    if (_cache.length >= 2) _cache.remove(_cache.keys.first);
    final path = filePathOf(book);
    if (!await File(path).exists()) {
      throw isLinked(book) ? '找不到原本的檔案（可能被移動或刪除了）：$path' : '找不到書的檔案';
    }
    final bytes = await File(path).readAsBytes();
    final Object src = book.format == NovelFormat.epub
        ? EpubBook.open(bytes)
        : utf8.decode(bytes, allowMalformed: true);
    _cache[book.id] = src;
    return src;
  }

  /// 第 [section] 段的內容。
  Future<List<NovelBlock>> loadSection(Novel book, int section) async {
    if (section < 0 || section >= book.sections.length) return const [];
    if (book.format == NovelFormat.online) return _loadOnline(book, section);
    final src = await _source(book);
    final s = book.sections[section];
    if (src is EpubBook) {
      return src.blocks(s.ref);
    }
    final text = src as String;
    final end = s.end.clamp(0, text.length);
    final start = s.start.clamp(0, end);
    return TxtParser.blocks(text.substring(start, end));
  }

  Future<Uint8List?> loadImage(Novel book, String path) async {
    if (book.format == NovelFormat.online) return _onlineImage(book, path);
    final src = await _source(book);
    return src is EpubBook ? src.read(path) : null;
  }

  /// 網路小說的插圖：第一次下載後存在書的資料夾，之後不用再抓。
  Future<Uint8List?> _onlineImage(Novel book, String path) async {
    if (!path.startsWith('web:')) return null;
    final url = path.substring(4);
    final file = File(FilePath.join(bookDir(book), 'images', md5.convert(utf8.encode(url)).toString()));
    if (await file.exists()) return file.readAsBytes();
    String referer = url;
    try {
      final meta = await onlineMeta(book);
      final b = meta['bookUrl']?.toString() ?? '';
      if (b.startsWith('http')) referer = b;
    } catch (_) {}
    final bytes = await fetchBytes(url, headers: {'Referer': referer});
    if (bytes == null) return null;
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes);
    return bytes;
  }

  // ---------- 線上書（書源） ----------

  /// 把線上的書加入書架；同一個書源的同一本已經在書架上就直接回傳那本。
  /// 加入一本網路小說。[setKey] 有給時是整套裡的一卷：同一個 [setKey] 的書放在同一套，
  /// 照 [setIndex] 排。
  Future<Novel> addOnlineBook(
    OnlineBook info,
    List<OnlineChapter> chapters, {
    String? setKey,
    String? setTitle,
    double? setIndex,
    bool preview = false,
  }) async {
    await ensureInit();
    final key = 'online:${info.source.url}|${info.bookUrl}';
    final previewId = _seriesByKey('preview:$key');
    if (previewId != null) {
      final rows = _db.select('select id from books where series_id = ?', [previewId]);
      if (rows.isNotEmpty) {
        final bookId = rows.first['id'] as String;
        if (preview) return findBook(bookId)!;
        // 先按「閱讀」讀過的這本：直接放上書架，留著閱讀進度
        _promotePreview(previewId, bookId, key, info, setKey, setTitle, setIndex);
        notifyListeners();
        return findBook(bookId)!;
      }
    }
    String? seriesId;
    if (setKey != null) {
      seriesId = _seriesByKey('onlineset:$setKey');
      if (seriesId != null) {
        // 這一卷已經在這套裡了
        final same = _db.select(
          'select id from books where series_id = ? and title = ?',
          [seriesId, info.name],
        );
        if (same.isNotEmpty) return findBook(same.first['id'] as String)!;
      }
    } else {
      final existing = _seriesByKey(key);
      if (existing != null) {
        final s = findSeries(existing);
        if (s != null && s.books.isNotEmpty) return s.books.first;
      }
    }
    // 暫存的書自己一套，不放進書架上的套書
    if (preview) seriesId = null;
    final id = const Uuid().v4();
    final dir = Directory(FilePath.join(root, id));
    await dir.create(recursive: true);
    await File(FilePath.join(dir.path, 'source.json')).writeAsString(jsonEncode(info.toJson()));
    String? cover;
    if (info.coverUrl.isNotEmpty) {
      final bytes = await fetchBytes(info.coverUrl, headers: {'Referer': info.bookUrl});
      if (bytes != null) {
        cover = 'cover.jpg';
        await File(FilePath.join(dir.path, cover)).writeAsBytes(bytes);
      }
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    if (seriesId == null) {
      seriesId = const Uuid().v4();
      _db.execute(
        'insert into series (id, key, title, created_at) values (?, ?, ?, ?)',
        [
          seriesId,
          preview ? 'preview:$key' : (setKey != null ? 'onlineset:$setKey' : key),
          preview ? info.name : (setTitle ?? info.name),
          now,
        ],
      );
    }
    _db.execute(
      '''insert into books (id, series_id, title, author, format, file, cover,
         sections, toc, language, created_at, series_index) values (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)''',
      [
        id,
        seriesId,
        info.name,
        info.author,
        NovelFormat.online.name,
        'source.json',
        cover,
        jsonEncode([
          for (final c in chapters) NovelSection(ref: c.isVolume ? '' : c.url).toJson(),
        ]),
        jsonEncode([
          for (var i = 0; i < chapters.length; i++)
            NovelTocEntry(
              chapters[i].title,
              i,
              depth: chapters.any((c) => c.isVolume) && !chapters[i].isVolume ? 1 : 0,
            ).toJson(),
        ]),
        'zh',
        now,
        setIndex,
      ],
    );
    if (setKey != null && !preview) _reorder(seriesId);
    notifyListeners();
    return findBook(id)!;
  }

  /// 暫存的書（「閱讀」但還沒加入書架）放上書架。
  void _promotePreview(String previewId, String bookId, String key, OnlineBook info,
      String? setKey, String? setTitle, double? setIndex) {
    final now = DateTime.now().millisecondsSinceEpoch;
    _db.execute('update books set series_index = ?, created_at = ? where id = ?', [setIndex, now, bookId]);
    final setId = setKey == null ? null : _seriesByKey('onlineset:$setKey');
    if (setId != null) {
      _db.execute('update books set series_id = ? where id = ?', [setId, bookId]);
      _db.execute('delete from series where id = ?', [previewId]);
      _reorder(setId);
    } else {
      _db.execute(
        'update series set key = ?, title = ?, created_at = ? where id = ?',
        [setKey != null ? 'onlineset:$setKey' : key, setKey != null ? (setTitle ?? info.name) : info.name, now, previewId],
      );
      if (setKey != null) _reorder(previewId);
    }
  }

  /// 「閱讀」暫存的書沒有加入書架：刪掉。已經加入書架的不動。
  Future<void> discardPreview(Novel book) async {
    await ensureInit();
    final rows = _db.select('select key from series where id = ?', [book.seriesId]);
    if (rows.isEmpty || !(rows.first['key'] as String).startsWith('preview:')) return;
    await _deleteSeriesById(book.seriesId);
  }

  static bool _isPage(String s) {
    final t = s.trimLeft().toLowerCase();
    return t.startsWith('<!doctype') || t.startsWith('<html') || t.contains('<head>');
  }

  bool _repairing = false;

  /// 以前加入的網路書，目錄可能把網站上面「最新章節」那一塊也抓進來，
  /// 開頭變成「後記、25、24…」、後面又重複一次。同一個網址只留最後一次，
  /// 閱讀進度留在同一章。回傳有沒有改。
  Future<bool> _dedupeOnlineToc(Novel book) async {
    final refs = [for (final s in book.sections) s.ref];
    final last = <String, int>{};
    for (var i = 0; i < refs.length; i++) {
      if (refs[i].isNotEmpty) last[refs[i]] = i;
    }
    final keep = [
      for (var i = 0; i < refs.length; i++)
        if (refs[i].isEmpty || last[refs[i]] == i) i,
    ];
    if (keep.length == refs.length) return false;
    final newIndex = {for (var n = 0; n < keep.length; n++) keep[n]: n};
    final titles = {for (final t in book.toc) t.section: t};
    final oldRef = book.section < refs.length ? refs[book.section] : '';
    final section = oldRef.isNotEmpty ? newIndex[last[oldRef]]! : (newIndex[book.section] ?? 0);
    final sameChapter = oldRef.isNotEmpty;
    _db.execute(
      'update books set sections = ?, toc = ?, section = ?, offset = ? where id = ?',
      [
        jsonEncode([for (final i in keep) book.sections[i].toJson()]),
        jsonEncode([
          for (var n = 0; n < keep.length; n++)
            if (titles[keep[n]] case final t?) NovelTocEntry(t.title, n, depth: t.depth).toJson(),
        ]),
        section,
        sameChapter ? book.offset : 0,
        book.id,
      ],
    );
    // 章節快取是用第幾章存的，順序變了要清掉
    final cache = Directory(FilePath.join(bookDir(book), _chapterDir));
    if (await cache.exists()) await cache.delete(recursive: true);
    _cache.remove(book.id);
    Log.info('Novel', 'Dedupe toc ${book.title}: ${refs.length} -> ${keep.length}');
    return true;
  }

  /// 以前書源規則壞掉時，書名、作者、簡介存成整頁 HTML、封面也沒抓到。
  /// 找出這些書，用書源重新抓一次資料修好。
  Future<void> repairOnlineBooks() async {
    if (_repairing) return;
    _repairing = true;
    try {
      await ensureInit();
      var deduped = false;
      for (final r in _db.select('select id from books where format = ?', [NovelFormat.online.name])) {
        final book = findBook(r['id'] as String);
        if (book == null) continue;
        try {
          if (await _dedupeOnlineToc(book)) deduped = true;
        } catch (e) {
          Log.warning('Novel', 'Dedupe toc failed: $e');
        }
      }
      if (deduped) notifyListeners();
      final rows = _db.select(
        "select id from books where format = ? and (title like '%<html%' or title like '%<!doctype%' or author like '%<html%' or cover is null)",
        [NovelFormat.online.name],
      );
      if (rows.isEmpty) return;
      Log.info('Novel', 'Repair online books: ${rows.length} to check');
      final manager = NovelSourceManager();
      await manager.ensureLoaded();
      var changed = false;
      for (final r in rows) {
        final book = findBook(r['id'] as String);
        if (book == null) continue;
        try {
          final meta = await onlineMeta(book);
          final broken = _isPage(book.title) ||
              _isPage(book.author) ||
              _isPage(meta['intro']?.toString() ?? '') ||
              book.cover == null;
          if (!broken) continue;
          final source = manager.find(meta['sourceUrl']?.toString() ?? '');
          if (source == null) {
            Log.warning('Novel', 'Repair: source not found for ${book.id}');
            continue;
          }
          final old = OnlineBook.fromJson(source, meta);
          final sb = SearchBook(
            source: source,
            name: _isPage(old.name) ? '' : old.name,
            author: _isPage(old.author) ? '' : old.author,
            bookUrl: old.bookUrl,
            coverUrl: old.coverUrl,
          );
          final info = await manager.webBook(source).info(sb).timeout(const Duration(seconds: 30));
          Log.info('Novel', 'Repair ${source.name}: ${info.name.length > 40 ? info.name.substring(0, 40) : info.name} cover=${info.coverUrl}');
          if (info.name.isEmpty || _isPage(info.name)) continue;
          final fixed = Map<String, dynamic>.from(meta)
            ..['name'] = info.name
            ..['author'] = info.author
            ..['intro'] = info.intro
            ..['coverUrl'] = info.coverUrl
            ..['kind'] = info.kind;
          final dir = bookDir(book);
          await File(FilePath.join(dir, 'source.json')).writeAsString(jsonEncode(fixed));
          String? cover = book.cover;
          if (cover == null && info.coverUrl.isNotEmpty) {
            final bytes = await fetchBytes(info.coverUrl, headers: {'Referer': info.bookUrl});
            if (bytes != null) {
              cover = 'cover.jpg';
              await File(FilePath.join(dir, cover)).writeAsBytes(bytes);
            }
          }
          _db.execute('update books set title = ?, author = ?, cover = ? where id = ?',
              [info.name, info.author, cover, book.id]);
          // 只有一本的系列：系列名也一起改
          _db.execute(
            "update series set title = ? where id = ? and (title like '%<html%' or title like '%<!doctype%')",
            [info.name, book.seriesId],
          );
          changed = true;
        } catch (e) {
          Log.warning('Novel', 'Repair online book failed: $e');
        }
      }
      Log.info('Novel', 'Repair done, changed=$changed');
      if (changed) {
        notifyListeners();
      }
    } finally {
      _repairing = false;
    }
  }

  /// 書架上（不含暫存）有沒有這本網路書；有的話回傳那本。
  Future<Novel?> findOnline(String sourceUrl, String bookUrl) async {
    await ensureInit();
    final id = _seriesByKey('online:$sourceUrl|$bookUrl');
    if (id != null) {
      final s = findSeries(id);
      if (s != null && s.books.isNotEmpty) return s.books.first;
    }
    // 整套加入的書，套書的 key 不是這本：看每本的 source.json
    for (final r in _db.select(
        'select id from books where format = ? and $_notPreview', [NovelFormat.online.name])) {
      final b = findBook(r['id'] as String);
      if (b == null) continue;
      try {
        final m = await onlineMeta(b);
        if (m['sourceUrl'] == sourceUrl && m['bookUrl'] == bookUrl) return b;
      } catch (_) {}
    }
    return null;
  }

  /// 這本在不在稍後閱讀。
  bool isReadLater(String bookId) => _ready &&
      _db.select('select 1 from read_later where id = ?', [bookId]).isNotEmpty;

  /// 加入／移出稍後閱讀。
  void setReadLater(String bookId, bool on) {
    if (!_ready || isReadLater(bookId) == on) return;
    if (on) {
      _db.execute('insert or replace into read_later (id, time) values (?, ?)',
          [bookId, DateTime.now().millisecondsSinceEpoch]);
    } else {
      _db.execute('delete from read_later where id = ?', [bookId]);
    }
    notifyListeners();
  }

  /// 稍後閱讀的書和加入的時間，新加的在前（刪掉的書不算）。
  List<(Novel, DateTime)> readLaterBooks() => _ready
      ? [
          for (final r in _db.select(
              'select r.id, r.time from read_later r join books b on b.id = r.id order by r.time desc'))
            if (findBook(r['id'] as String) case final b?)
              (b, DateTime.fromMillisecondsSinceEpoch(r['time'] as int)),
        ]
      : const [];

  int get readLaterCount => _ready
      ? (_db.select('select count(*) as c from read_later r join books b on b.id = r.id')
          .first['c'] as int)
      : 0;

  // ---------- 收藏／本機 ----------

  /// 整套都是網路書：放在「收藏」；有匯入的檔案就算「本機」。
  static bool isOnlineSeries(NovelSeries s) =>
      s.books.isNotEmpty && s.books.every((b) => b.format == NovelFormat.online);

  /// 「本機」：匯入的小說（照書櫃的順序）。
  List<NovelSeries> localSeries() => [
        for (final s in allSeries())
          if (!isOnlineSeries(s)) s,
      ];

  /// 「本機」有幾本（主畫面「本機」的數字用）。
  int get localBookCount => _ready
      ? (_db.select(
              'select count(*) as c from books where $_notPreview and series_id in '
              '(select series_id from books where format != ?)',
              [NovelFormat.online.name]).first['c'] as int)
      : 0;

  /// 收藏的資料夾名稱（照排好的順序）。
  List<String> get folderNames => _ready
      ? [for (final r in _db.select('select name from folders order by pos, name')) r['name'] as String]
      : const [];

  /// 「收藏」：[folder] 為 null 時是全部（網路書，加上放進資料夾的書）；
  /// 否則是那個資料夾裡的。順序和書櫃一樣。
  List<NovelSeries> favoriteSeries([String? folder]) {
    if (!_ready) return const [];
    final ids = {
      for (final r in folder == null
          ? _db.select('select series_id from folder_items')
          : _db.select('select series_id from folder_items where folder = ?', [folder]))
        r['series_id'] as String,
    };
    return [
      for (final s in allSeries())
        if (ids.contains(s.id) || (folder == null && isOnlineSeries(s))) s,
    ];
  }

  /// 這套放在哪些資料夾。
  Set<String> foldersOf(String seriesId) => _ready
      ? {
          for (final r in _db.select('select folder from folder_items where series_id = ?', [seriesId]))
            r['folder'] as String,
        }
      : const {};

  /// 新增資料夾；名稱空白或已經有了回傳 false。
  bool createFolder(String name) {
    name = name.trim();
    if (!_ready || name.isEmpty || folderNames.contains(name)) return false;
    final pos = _db.select('select coalesce(max(pos), -1) + 1 as p from folders').first['p'] as int;
    _db.execute('insert into folders (name, pos) values (?, ?)', [name, pos]);
    notifyListeners();
    return true;
  }

  bool renameFolder(String from, String to) {
    to = to.trim();
    if (!_ready || to.isEmpty || from == to || folderNames.contains(to)) return false;
    _db.execute('update folders set name = ? where name = ?', [to, from]);
    _db.execute('update folder_items set folder = ? where folder = ?', [to, from]);
    notifyListeners();
    return true;
  }

  /// 刪除資料夾（裡面的書不會被刪）。
  void deleteFolder(String name) {
    if (!_ready) return;
    _db.execute('delete from folders where name = ?', [name]);
    _db.execute('delete from folder_items where folder = ?', [name]);
    notifyListeners();
  }

  /// 把這套放進／拿出資料夾。
  void setInFolder(String seriesId, String folder, bool on) {
    if (!_ready) return;
    if (on) {
      _db.execute('insert or ignore into folder_items (folder, series_id, time) values (?, ?, ?)',
          [folder, seriesId, DateTime.now().millisecondsSinceEpoch]);
    } else {
      _db.execute('delete from folder_items where folder = ? and series_id = ?', [folder, seriesId]);
    }
    notifyListeners();
  }

  /// 書架上（不含暫存）所有的網路書（追更用）。
  List<Novel> onlineBooks() => [
        for (final r in _db.select(
            'select id from books where format = ? and $_notPreview', [NovelFormat.online.name]))
          if (findBook(r['id'] as String) case final b?) b,
      ];

  /// 網路書重新抓目錄（網站出了新章節）。閱讀進度留在同一章。
  /// 回傳多了幾章（可能是 0 或負的）。
  Future<int> updateOnlineToc(Novel book) async {
    final manager = NovelSourceManager();
    await manager.ensureLoaded();
    final meta = await onlineMeta(book);
    final source = manager.find(meta['sourceUrl']?.toString() ?? '');
    if (source == null) throw '找不到這本書的書源（可能已經刪掉了）';
    final info = OnlineBook.fromJson(source, meta);
    final chapters =
        await manager.webBook(source).toc(info).timeout(const Duration(seconds: 90));
    if (chapters.where((c) => !c.isVolume).isEmpty) throw '目錄是空的';
    final oldRefs = [for (final s in book.sections) s.ref];
    final newRefs = [for (final c in chapters) c.isVolume ? '' : c.url];
    int count(List<String> refs) => refs.where((r) => r.isNotEmpty).length;
    // 目錄完全沒變（追更自動檢查大多是這樣）：什麼都不動，進度、快取原封不動
    final oldTitles = [for (final t in book.toc) t.title];
    if (newRefs.length == oldRefs.length &&
        oldTitles.length == chapters.length &&
        Iterable.generate(newRefs.length).every(
            (i) => newRefs[i] == oldRefs[i] && chapters[i].title == oldTitles[i])) {
      return 0;
    }
    final curRef = book.section < oldRefs.length ? oldRefs[book.section] : '';
    var section = curRef.isEmpty ? -1 : newRefs.indexOf(curRef);
    final sameChapter = section >= 0;
    if (!sameChapter) section = book.section.clamp(0, newRefs.length - 1);
    // 只是後面多了章節：章節快取（用第幾章存）還能用
    var prefix = newRefs.length >= oldRefs.length;
    for (var i = 0; prefix && i < oldRefs.length; i++) {
      if (oldRefs[i] != newRefs[i]) prefix = false;
    }
    final hasVolume = chapters.any((c) => c.isVolume);
    _db.execute(
      'update books set sections = ?, toc = ?, section = ?, offset = ? where id = ?',
      [
        jsonEncode([for (final r in newRefs) NovelSection(ref: r).toJson()]),
        jsonEncode([
          for (var i = 0; i < chapters.length; i++)
            NovelTocEntry(chapters[i].title, i,
                    depth: hasVolume && !chapters[i].isVolume ? 1 : 0)
                .toJson(),
        ]),
        section,
        sameChapter ? book.offset : 0,
        book.id,
      ],
    );
    if (!prefix) {
      final cache = Directory(FilePath.join(bookDir(book), _chapterDir));
      if (await cache.exists()) await cache.delete(recursive: true);
    }
    _cache.remove(book.id);
    notifyListeners();
    return count(newRefs) - count(oldRefs);
  }

  /// 線上書的來源資訊（source.json）。
  Future<Map<String, dynamic>> onlineMeta(Novel book) async {
    final text = await File(FilePath.join(bookDir(book), 'source.json')).readAsString();
    return Map<String, dynamic>.from(jsonDecode(text) as Map);
  }

  /// 章節快取的資料夾。抓正文的方式改了（以前插圖被丟掉）就換一個名字，舊的重新抓。
  /// chapters → chapters2：線上章節開始保留插圖；chapters3：規則最後是 @text 的也保留插圖。
  static const _chapterDir = 'chapters3';
  static const _oldChapterDirs = ['chapters', 'chapters2'];

  Future<void> _dropOldChapterCache(Novel book) async {
    for (final name in _oldChapterDirs) {
      final d = Directory(FilePath.join(bookDir(book), name));
      try {
        if (await d.exists()) await d.delete(recursive: true);
      } catch (_) {}
    }
  }

  final _inflight = <String, Future<String>>{};

  Future<List<NovelBlock>> _loadOnline(Novel book, int section) async {
    final title = _chapterTitle(book, section);
    final head = <NovelBlock>[if (title.isNotEmpty) HeadingBlock(title, 2)];
    if (book.sections[section].ref.isEmpty) return head; // 分卷標題
    try {
      final text = await onlineChapterText(book, section);
      // 順便先抓下一章，翻過去不用等
      final next = section + 1;
      if (next < book.sections.length && book.sections[next].ref.isNotEmpty) {
        unawaited(onlineChapterText(book, next).then((_) {}, onError: (_) {}));
      }
      final img = RegExp(r'''^<img\s+src=["']([^"']+)["'][^>]*>$''', caseSensitive: false);
      return [
        ...head,
        for (final line in text.split('\n'))
          if (line.trim().isNotEmpty)
            if (img.firstMatch(line.trim()) case final m?)
              ImageBlock('web:${m[1]}')
            else
              ParagraphBlock(line.trim()),
      ];
    } catch (e) {
      return [
        ...head,
        ParagraphBlock('這一章載入失敗：$e'),
        const ParagraphBlock('請確認網路連線，或到「小說書源」檢查這個書源。重新打開這本書會再試一次。'),
      ];
    }
  }

  String _chapterTitle(Novel book, int section) {
    for (final t in book.toc) {
      if (t.section == section) return t.title;
    }
    return '';
  }

  /// 一章的正文：有快取就讀快取，沒有就用書源抓下來存起來。
  Future<String> onlineChapterText(Novel book, int section) {
    final key = '${book.id}:$section';
    return _inflight[key] ??= () async {
      try {
        final file = File(FilePath.join(bookDir(book), _chapterDir, '$section.txt'));
        if (!await file.exists()) unawaited(_dropOldChapterCache(book));
        if (await file.exists()) return await file.readAsString();
        final meta = await onlineMeta(book);
        final manager = NovelSourceManager();
        await manager.ensureLoaded();
        final source = manager.find(meta['sourceUrl']?.toString() ?? '');
        if (source == null) {
          throw '找不到書源「${meta['sourceName']}」，可能已經刪除';
        }
        final info = OnlineBook.fromJson(source, meta);
        final ref = book.sections[section].ref;
        String? nextUrl;
        for (var i = section + 1; i < book.sections.length; i++) {
          if (book.sections[i].ref.isNotEmpty) {
            nextUrl = book.sections[i].ref;
            break;
          }
        }
        final text = await manager
            .webBook(source)
            .content(info, OnlineChapter(_chapterTitle(book, section), ref), nextChapterUrl: nextUrl)
            .timeout(const Duration(seconds: 60));
        if (text.trim().isEmpty) throw '這一章沒有抓到內容';
        await file.parent.create(recursive: true);
        await file.writeAsString(text);
        return text;
      } finally {
        _inflight.remove(key);
      }
    }();
  }
}

class _Parsed {
  _Parsed(this.meta, {this.text, this.cover});

  final NovelMeta meta;

  /// TXT：整理過、存成 UTF-8 的全文。
  final Uint8List? text;
  final Uint8List? cover;
}

_Parsed _parseEpub(Uint8List bytes, String name) {
  final book = EpubBook.open(bytes);
  final meta = book.parseMeta(
    fallbackTitle: name.replaceAll(RegExp(r'\.epub$', caseSensitive: false), ''),
  );
  final cover = meta.coverPath == null ? null : book.read(meta.coverPath!);
  return _Parsed(meta, cover: cover);
}

_Parsed _parseTxt(Uint8List bytes, String name) {
  final (text, sections, toc) = TxtParser.parse(bytes);
  final meta = NovelMeta(
    title: TxtParser.titleOf(name),
    sections: sections,
    toc: toc,
    language: 'zh',
  );
  return _Parsed(meta, text: Uint8List.fromList(utf8.encode(text)));
}
