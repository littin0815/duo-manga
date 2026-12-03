/// 一套書裡每本的排序。
///
/// 依序用：
/// 1. 套書序號（EPUB 的 calibre:series_index）：同一套裡可能有好幾個子系列
///    （本傳、外傳、短篇集…），本數最多的子系列排最前面，其他子系列照最早出版
///    的時間排，子系列裡照序號。
/// 2. 出版年（每本都有、而且不全相同時）。
/// 3. 書名裡的數字（第 1 章、第 10 卷、第三集…），沒有數字的（番外）排最後。
library;

class SortableBook {
  SortableBook({
    required this.title,
    this.subSeries = '',
    this.seriesIndex,
    this.year,
  });

  final String title;
  final String subSeries;
  final double? seriesIndex;
  final int? year;
}

abstract class NovelSort {
  /// 回傳排好的順序（[books] 的索引）。
  static List<int> order(List<SortableBook> books) {
    final idx = List<int>.generate(books.length, (i) => i);
    final hasIndex = books.any((b) => b.seriesIndex != null);
    if (hasIndex) {
      final groups = <String, List<int>>{};
      for (final i in idx) {
        groups.putIfAbsent(_norm(books[i].subSeries), () => []).add(i);
      }
      int minYear(List<int> g) => g
          .map((i) => books[i].year ?? 9999)
          .fold(9999, (a, b) => a < b ? a : b);
      final keys = groups.keys.toList();
      // 本數最多的子系列當本傳
      keys.sort((a, b) => groups[b]!.length.compareTo(groups[a]!.length));
      final main = keys.first;
      final rest = keys.skip(1).toList()
        ..sort((a, b) {
          final c = minYear(groups[a]!).compareTo(minYear(groups[b]!));
          return c != 0 ? c : compareNatural(a, b);
        });
      final out = <int>[];
      for (final k in [main, ...rest]) {
        final g = groups[k]!
          ..sort((a, b) {
            final ia = books[a].seriesIndex, ib = books[b].seriesIndex;
            if (ia != null && ib != null && ia != ib) return ia.compareTo(ib);
            if (ia != null && ib == null) return -1;
            if (ia == null && ib != null) return 1;
            return compareNatural(books[a].title, books[b].title);
          });
        out.addAll(g);
      }
      return out;
    }
    final years = books.map((b) => b.year).toList();
    if (years.every((y) => y != null) && years.toSet().length > 1) {
      idx.sort((a, b) {
        final c = books[a].year!.compareTo(books[b].year!);
        return c != 0 ? c : compareNatural(books[a].title, books[b].title);
      });
      return idx;
    }
    idx.sort((a, b) => compareNatural(books[a].title, books[b].title));
    return idx;
  }

  static String _norm(String s) => s.trim().replaceAll('爲', '為');

  /// 書名比較：先比書名裡第一個數字（有數字的在前），再比字串。
  static int compareNatural(String a, String b) {
    final na = firstNumber(a), nb = firstNumber(b);
    if (na != null && nb != null && na != nb) return na.compareTo(nb);
    if (na != null && nb == null) return -1;
    if (na == null && nb != null) return 1;
    return _norm(a).compareTo(_norm(b));
  }

  static const _digits = {
    '零': 0, '〇': 0, '○': 0, '一': 1, '二': 2, '兩': 2, '两': 2, '三': 3,
    '四': 4, '五': 5, '六': 6, '七': 7, '八': 8, '九': 9,
  };

  /// 書名裡第一個數字（阿拉伯數字、全形數字或中文數字）。
  static double? firstNumber(String s) {
    final m = RegExp(r'[0-9０-９]+(?:\.[0-9]+)?|[零〇○一二兩两三四五六七八九十百千]+')
        .firstMatch(s);
    if (m == null) return null;
    final t = m.group(0)!;
    final ascii = t.replaceAllMapped(
      RegExp(r'[０-９]'),
      (x) => String.fromCharCode(x.group(0)!.codeUnitAt(0) - 0xFF10 + 0x30),
    );
    final n = double.tryParse(ascii);
    if (n != null) return n;
    return _chinese(t)?.toDouble();
  }

  static int? _chinese(String s) {
    var total = 0, current = 0;
    for (final ch in s.split('')) {
      final d = _digits[ch];
      if (d != null) {
        current = current * 10 + d;
        continue;
      }
      final unit = switch (ch) { '十' => 10, '百' => 100, '千' => 1000, _ => 0 };
      if (unit == 0) return null;
      total += (current == 0 ? 1 : current) * unit;
      current = 0;
    }
    return total + current;
  }
}
