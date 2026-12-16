/// 「閱讀」（Legado）書源：原樣保存匯入的 JSON，需要時才讀欄位。
library;

import 'dart:convert';

class BookSource {
  BookSource(this.raw);

  /// 匯入時的原始 JSON（保留所有欄位，存檔時原樣寫回）。
  final Map<String, dynamic> raw;

  String get url => (raw['bookSourceUrl'] ?? '').toString().trim();
  String get name => (raw['bookSourceName'] ?? '').toString().trim();
  String get group => (raw['bookSourceGroup'] ?? '').toString().trim();
  String get comment => (raw['bookSourceComment'] ?? '').toString();

  /// 0 文字、1 音訊、2 圖片、3 檔案、4 影片。只有文字書源拿來搜尋小說。
  int get type => (raw['bookSourceType'] as num?)?.toInt() ?? 0;
  bool get isText => type == 0;

  bool get enabled => raw['enabled'] != false;
  set enabled(bool v) => raw['enabled'] = v;

  String? get searchUrl => _s('searchUrl');
  String? get header => _s('header');
  String? get bookUrlPattern => _s('bookUrlPattern');
  String? get loginUrl => _s('loginUrl');
  String? get jsLib => _s('jsLib');

  Map<String, String> get ruleSearch => _rules('ruleSearch');
  Map<String, String> get ruleBookInfo => _rules('ruleBookInfo');
  Map<String, String> get ruleToc => _rules('ruleToc');
  Map<String, String> get ruleContent => _rules('ruleContent');
  Map<String, String> get ruleExplore => _rules('ruleExplore');

  /// 發現（類型瀏覽）的分類設定：`名稱::網址` 一行一個、JSON 陣列，或 JS。
  String? get exploreUrl => _s('exploreUrl');

  /// 有沒有發現（類型瀏覽）可以用。
  bool get canExplore => isText && raw['enabledExplore'] != false && (exploreUrl ?? '').isNotEmpty;

  /// 網站的根網址（去掉 `#註記`），相對網址的基準。
  String get baseUrl => url.split('#').first.split(RegExp(r',\s*\{')).first;

  bool get canSearch => isText && (searchUrl ?? '').isNotEmpty;

  String? _s(String key) {
    final v = raw[key];
    if (v == null) return null;
    final s = v.toString();
    return s.trim().isEmpty ? null : s;
  }

  final _ruleCache = <String, Map<String, String>>{};

  Map<String, String> _rules(String key) {
    return _ruleCache[key] ??= () {
      var v = raw[key];
      if (v is String && v.trim().isNotEmpty) {
        try {
          v = jsonDecode(v);
        } catch (_) {
          v = null;
        }
      }
      if (v is! Map) return const <String, String>{};
      return {
        for (final e in v.entries)
          if (e.value != null && e.value.toString().trim().isNotEmpty)
            e.key.toString(): e.value.toString(),
      };
    }();
  }

  /// 從匯入的文字解析出書源（JSON 陣列或單一物件）。
  static List<BookSource> parseList(Object? json) {
    final list = json is List ? json : (json is Map ? [json] : const []);
    return [
      for (final e in list)
        if (e is Map && (e['bookSourceUrl'] ?? '').toString().trim().isNotEmpty)
          BookSource(Map<String, dynamic>.from(e)),
    ];
  }
}
