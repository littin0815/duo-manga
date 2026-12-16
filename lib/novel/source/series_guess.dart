/// 從網路小說的書名猜「系列名」和「第幾卷」：有些網站一卷放成一本書
/// （例如「刀剑神域01：艾恩葛朗特(上)」「刀剑神域02：…」），搜尋時要合併成一套。
class SeriesGuess {
  const SeriesGuess(this.series, this.index);

  /// 系列名（原本的寫法，例如「刀剑神域」）。
  final String series;

  /// 第幾卷。
  final double index;

  /// 比對用的系列名：去掉空白、標點，大小寫一樣。
  String get key => norm(series);

  static String norm(String s) =>
      s.replaceAll(RegExp(r'[\s　·•・:：\-—_~～,，.。!！?？《》「」『』【】\[\]()（）]'), '').toLowerCase();

  static final _patterns = [
    // 刀劍神域 第3卷、XX 第十二集
    RegExp(r'^(.+?)\s*第\s*([0-9０-９一二三四五六七八九十百零〇两]+)\s*[卷冊册集部]'),
    // XX Vol.3、XX vol 03
    RegExp(r'^(.+?)\s*[（(\[【]?\s*vol\.?\s*(\d{1,3})', caseSensitive: false),
    // 刀剑神域01：副標、刀剑神域 3 (上)、XX(3)
    RegExp(r'^(.*?[^\d\s#＃])\s*[（(]?(\d{1,3})[）)]?(?=\s*[：:\-—_·．. 、]|\s*[（(【\[「『]|\s+\S|$)'),
  ];

  /// 猜不出來（書名沒有卷號）時回傳 null。
  static SeriesGuess? parse(String name) {
    final n = name
        .trim()
        .replaceAll(RegExp(r'^[《「『【]+|[》」』】]+$'), '')
        .trim()
        .replaceAllMapped(RegExp('[０-９]'), (m) => String.fromCharCode(m[0]!.codeUnitAt(0) - 0xFF10 + 0x30));
    for (final re in _patterns) {
      final m = re.firstMatch(n);
      if (m == null) continue;
      final series = m[1]!.replaceAll(RegExp(r'[\s:：\-—_·]+$'), '').trim();
      final index = _number(m[2]!);
      // 系列名太短（只有一兩個字）很容易誤判，例如「1984」「第1章」
      if (index == null || norm(series).length < 2 || index <= 0 || index > 300) continue;
      // 年份、期數不是卷號
      if (RegExp(r'(年|期|月)$').hasMatch(series)) continue;
      // 日期、時間（2017-07-18）也不是
      if (RegExp(r'\d$').hasMatch(series)) continue;
      return SeriesGuess(series, index);
    }
    return null;
  }

  static double? _number(String s) {
    final d = int.tryParse(s);
    if (d != null) return d.toDouble();
    const digits = {'零': 0, '〇': 0, '一': 1, '二': 2, '两': 2, '三': 3, '四': 4, '五': 5, '六': 6, '七': 7, '八': 8, '九': 9};
    var total = 0;
    var cur = 0;
    for (final ch in s.split('')) {
      if (digits.containsKey(ch)) {
        cur = digits[ch]!;
      } else if (ch == '十') {
        total += (cur == 0 ? 1 : cur) * 10;
        cur = 0;
      } else if (ch == '百') {
        total += (cur == 0 ? 1 : cur) * 100;
        cur = 0;
      } else {
        return null;
      }
    }
    return (total + cur).toDouble();
  }
}
