import 'package:venera/foundation/appdata.dart';

/// 翻頁速度（漫畫和小說共用）：fast 快、normal 標準、slow 慢。
const pageTurnSpeeds = <String, String>{
  'fast': '快',
  'normal': '標準',
  'slow': '慢',
};

/// 照「翻頁速度」設定調整翻頁動畫的時間；[ms] 是標準速度的毫秒數。
Duration pageTurnDuration(int ms) {
  final factor = switch (appdata.settings['pageTurnSpeed']) {
    'fast' => 0.7,
    'slow' => 1.4,
    _ => 1.0,
  };
  return Duration(milliseconds: (ms * factor).round());
}

/// 翻頁動畫樣式（漫畫和小說同一組選項）。
const pageTurnStyles = <String, String>{
  'book': '書本',
  'slide': '滑動',
  'none': '無',
};
