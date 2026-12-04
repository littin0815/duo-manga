import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:uuid/uuid.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/log.dart';
import 'package:venera/foundation/sqlite_connection.dart';
import 'package:venera/novel/epub_parser.dart';
import 'package:venera/novel/novel_models.dart';
import 'package:venera/novel/novel_sort.dart';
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

  Future<void> ensureInit() => _init ??= _doInit();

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
    _ready = true;
  }

  bool get isReady => _ready;

  /// 書庫裡總共幾本書（主畫面「本機」的數字用）。
  int get bookCount => _ready
      ? (_db.select('select count(*) as c from books').first['c'] as int)
      : 0;

  /// 讀過的書，最近讀的在前（主畫面「歷史」用）。
  List<Novel> recentlyRead({int limit = 20}) => _ready
      ? [
          for (final r in _db.select(
              'select * from books where read_at is not null order by read_at desc limit ?',
              [limit]))
            _bookFromRow(r),
        ]
      : const [];

  /// 讀過幾本書（主畫面「歷史」的數字用）。
  int get readCount => _ready
      ? (_db.select('select count(*) as c from books where read_at is not null')
          .first['c'] as int)
      : 0;

  String bookDir(Novel n) => FilePath.join(root, n.id);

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
    for (final r in _db.select('select * from series')) {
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
    return out;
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
  Future<NovelImportResult> importDirectory(
    Directory dir, {
    NovelImportProgress? onProgress,
  }) async {
    await ensureInit();
    final groups = <String, List<File>>{};
    final rootFiles = <File>[];
    Future<void> walk(Directory d, String? group) async {
      final entries = await d.list().toList();
      for (final e in entries) {
        if (e is File && isNovelFile(e.name)) {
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
    return _importJobs(jobs, onProgress);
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
    NovelImportProgress? onProgress,
  ) async {
    final result = NovelImportResult();
    final touched = <String>{};
    for (var i = 0; i < jobs.length; i++) {
      final (file, groupKey) = jobs[i];
      onProgress?.call(i, jobs.length, file.name);
      try {
        final seriesId = await _importOne(file, groupKey);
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
  Future<String?> _importOne(File file, String? groupKey) async {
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
      final fileName = isEpub ? 'book.epub' : 'content.txt';
      await File(FilePath.join(dir.path, fileName))
          .writeAsBytes(isEpub ? bytes : parsed.text!);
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

  Timer? _notifyTimer;

  /// 讀書時進度一直變，書架不用每一頁都重新整理。
  void _progressChanged() {
    _notifyTimer?.cancel();
    _notifyTimer = Timer(const Duration(seconds: 2), notifyListeners);
  }

  // ---------- 內容 ----------

  final _cache = <String, Object>{}; // id -> EpubBook 或 String（TXT 全文）

  Future<Object> _source(Novel book) async {
    final cached = _cache[book.id];
    if (cached != null) return cached;
    // 只留最近開的兩本
    if (_cache.length >= 2) _cache.remove(_cache.keys.first);
    final path = FilePath.join(bookDir(book), book.file);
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
    final src = await _source(book);
    return src is EpubBook ? src.read(path) : null;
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
