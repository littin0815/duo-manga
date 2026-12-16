/// 小說的資料結構：書、套書、章節內容的區塊。
///
/// 一本書的內容分成「段」（section）：TXT 的一章是一段；EPUB 的 spine 裡每個
/// XHTML 檔是一段。目錄（toc）是給人看的章節清單，每一項指向某一段。
library;

enum NovelFormat {
  txt,
  epub,

  /// 從書源線上讀的書：每段是一章，ref 是章節網址，內容抓下來後快取在書的資料夾。
  online;

  static NovelFormat fromName(String name) =>
      NovelFormat.values.firstWhere((f) => f.name == name, orElse: () => txt);
}

/// 一段內容的位置：TXT 是 content.txt 裡的字元範圍；EPUB 是 zip 裡的檔名。
class NovelSection {
  const NovelSection({required this.ref, this.start = 0, this.end = 0});

  /// EPUB：XHTML 在 zip 裡的完整路徑；TXT：空字串。
  final String ref;
  final int start;
  final int end;

  Map<String, Object> toJson() => {'r': ref, 's': start, 'e': end};

  static NovelSection fromJson(Map json) => NovelSection(
        ref: json['r']?.toString() ?? '',
        start: (json['s'] as num?)?.toInt() ?? 0,
        end: (json['e'] as num?)?.toInt() ?? 0,
      );
}

/// 目錄的一項：標題和它在第幾段。
class NovelTocEntry {
  const NovelTocEntry(this.title, this.section, {this.depth = 0});

  final String title;
  final int section;
  final int depth;

  Map<String, Object> toJson() => {'t': title, 'i': section, 'd': depth};

  static NovelTocEntry fromJson(Map json) => NovelTocEntry(
        json['t']?.toString() ?? '',
        (json['i'] as num?)?.toInt() ?? 0,
        depth: (json['d'] as num?)?.toInt() ?? 0,
      );
}

/// 解析一本書得到的資訊（匯入時用）。
class NovelMeta {
  NovelMeta({
    required this.title,
    this.author = '',
    this.seriesName = '',
    this.seriesIndex,
    this.year,
    this.coverPath,
    this.sections = const [],
    this.toc = const [],
    this.language = '',
  });

  final String title;
  final String author;

  /// EPUB 的 calibre:series / belongs-to-collection；沒有是空字串。
  final String seriesName;

  /// 套書裡的序號（calibre:series_index / group-position）。
  final double? seriesIndex;

  /// 出版年（dc:date 或版權宣告裡的年份），排序用。
  final int? year;

  /// EPUB 封面圖在 zip 裡的路徑。
  final String? coverPath;

  final List<NovelSection> sections;
  final List<NovelTocEntry> toc;
  final String language;
}

/// 一本書（資料庫裡的一列）。
class Novel {
  Novel({
    required this.id,
    required this.title,
    required this.author,
    required this.format,
    required this.file,
    required this.seriesId,
    required this.sortKey,
    required this.sections,
    required this.toc,
    required this.createdAt,
    this.cover,
    this.subSeries = '',
    this.seriesIndex,
    this.year,
    this.language = '',
    this.section = 0,
    this.offset = 0,
    this.percent = 0,
    this.readAt,
  });

  final String id;
  final String title;
  final String author;
  final NovelFormat format;

  /// 相對於這本書資料夾的檔名（book.epub 或 content.txt）。
  final String file;

  /// 封面圖檔名（相對於這本書資料夾）；null 是沒有封面。
  final String? cover;

  /// 所屬套書。
  final String seriesId;

  /// 套書內的子系列（例如外傳、短篇集），排序用。
  final String subSeries;
  final double? seriesIndex;
  final int? year;

  /// 套書內排序用的鍵（數字越小越前面）。
  final double sortKey;

  final List<NovelSection> sections;
  final List<NovelTocEntry> toc;
  final String language;
  final DateTime createdAt;

  // 進度
  int section;

  /// 段內字元位置（上螢幕那一頁的第一個字）。
  int offset;
  double percent;
  DateTime? readAt;

  bool get hasProgress => readAt != null;
}

/// 套書：一套很多本；只有一本時書架不展開第二層。
class NovelSeries {
  NovelSeries({
    required this.id,
    required this.title,
    required this.books,
    this.coverMode = SeriesCoverMode.first,
    this.customCover,
    required this.createdAt,
  });

  final String id;
  String title;
  final List<Novel> books;
  SeriesCoverMode coverMode;

  /// 自訂封面的檔案路徑（coverMode 為 custom 時用）。
  String? customCover;
  final DateTime createdAt;

  bool get isSingle => books.length == 1;

  /// 套書裡最後讀的那本；都沒讀過是 null。
  Novel? get lastRead {
    Novel? best;
    for (final b in books) {
      if (b.readAt == null) continue;
      if (best == null || b.readAt!.isAfter(best.readAt!)) best = b;
    }
    return best;
  }

  DateTime? get readAt => lastRead?.readAt;

  /// 第一層要顯示的封面那本書（自訂封面時是 null）。
  Novel? get coverBook {
    if (books.isEmpty) return null;
    switch (coverMode) {
      case SeriesCoverMode.custom:
        return null;
      case SeriesCoverMode.lastRead:
        return lastRead ?? books.first;
      case SeriesCoverMode.first:
        return books.first;
    }
  }
}

enum SeriesCoverMode {
  /// 第一本書的封面。
  first,

  /// 最後閱讀那本的封面。
  lastRead,

  /// 使用者選的圖。
  custom;

  static SeriesCoverMode fromName(String? name) => SeriesCoverMode.values
      .firstWhere((m) => m.name == name, orElse: () => first);

  String get label => switch (this) {
        first => '第一本的封面',
        lastRead => '最後閱讀那本的封面',
        custom => '自訂圖片',
      };
}

/// 一段內容解析後的區塊。
sealed class NovelBlock {
  const NovelBlock();
}

class HeadingBlock extends NovelBlock {
  const HeadingBlock(this.text, this.level);

  final String text;
  final int level;
}

class ParagraphBlock extends NovelBlock {
  const ParagraphBlock(this.text);

  final String text;
}

/// 插圖：單獨占一頁。[path] 是 zip 裡的完整路徑。
class ImageBlock extends NovelBlock {
  const ImageBlock(this.path);

  final String path;
}
