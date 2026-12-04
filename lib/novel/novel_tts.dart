import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/novel/novel_layout.dart';
import 'package:venera/novel/novel_models.dart';

/// 要唸的一句：[start] 是在這一段（section）裡的字元位置，用來決定翻到哪一頁。
class TtsChunk {
  const TtsChunk(this.start, this.text);

  final int start;
  final String text;

  int get end => start + text.length;
}

/// 小說朗讀：Android 系統的文字轉語音（原生端見 NovelTts.kt）。
/// 一次送一句，唸完原生端回報 done，閱讀頁再送下一句、需要時翻頁。
abstract class NovelTts {
  static const _channel = MethodChannel('venera/tts');

  static void Function(String id)? onDone;
  static void Function(String message)? onError;

  static bool _listening = false;

  static void _listen() {
    if (_listening) return;
    _listening = true;
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'done':
          onDone?.call(call.arguments as String? ?? '');
        case 'error':
          onError?.call('${call.arguments}');
      }
    });
  }

  /// 唸一句。[next] 是下一句：用台灣語音時先在背景合成好，換句才不會停頓。
  static Future<void> speak(String text, String id, {String? lang, String? next}) async {
    _listen();
    try {
      await _channel.invokeMethod('speak', {
        'text': text,
        'id': id,
        'rate': rate,
        'volume': volume,
        'pitch': pitch,
        'lang': lang,
        if (speakerOf(voice) case final s?) ...{
          'primeDir': primeDir,
          'speaker': s,
          'next': next,
        },
      });
    } on MissingPluginException {
      onError?.call('這個平台不支援朗讀');
    }
  }

  static Future<void> stop() async {
    try {
      await _channel.invokeMethod('stop');
    } on MissingPluginException {
      // 沒有原生端（桌面版）：本來就沒在唸
    }
  }

  /// 暫停。回傳 true 是停在句子中間、可以 [resume] 接著唸（台灣語音）；
  /// false 是已經停掉了（系統語音做不到暫停），繼續時要重唸這句。
  static Future<bool> pause() async {
    try {
      return await _channel.invokeMethod<bool>('pause') ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 從暫停的地方接著唸；回傳 false 表示接不下去（要重唸這句）。
  static Future<bool> resume() async {
    try {
      return await _channel.invokeMethod<bool>('resume') ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 打開 Android 的「文字轉語音」設定（換引擎、下載語音資料）。
  static Future<bool> openSystemSettings() async {
    try {
      return await _channel.invokeMethod<bool>('openSettings') ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  static T _get<T>(String key, T fallback) => appdata.settings[key] as T? ?? fallback;

  static void _set(String key, Object value) {
    appdata.settings[key] = value;
    appdata.saveData();
  }

  /// 朗讀音量（0..1，相對於系統媒體音量），改了馬上生效。
  static double get volume => (_get<num>('novelTtsVolume', 1.0)).toDouble();

  static set volume(double v) {
    _set('novelTtsVolume', v);
    _channel.invokeMethod('volume', {'volume': v}).catchError((_) {});
  }

  /// 音調（只有系統語音能調）。
  static double get pitch => (_get<num>('novelTtsPitch', 1.0)).toDouble();
  static set pitch(double v) => _set('novelTtsPitch', v);

  /// 句子之間多停多久（毫秒）。
  static int get gap => _get<int>('novelTtsGap', 0);
  static set gap(int v) => _set('novelTtsGap', v);

  /// 唸到下一頁時自動翻頁。
  static bool get follow => _get<bool>('novelTtsFollow', true);
  static set follow(bool v) => _set('novelTtsFollow', v);

  /// 一章唸完接著唸下一章。
  static bool get continueChapter => _get<bool>('novelTtsNextChapter', true);
  static set continueChapter(bool v) => _set('novelTtsNextChapter', v);

  // ---------- 聲音：系統語音或下載的台灣語音（PrimeTTS 欣然、安辰、柏文） ----------

  static const systemVoice = 'system';
  static const primeVoice = 'prime';
  static const anchenVoice = 'prime_anchen';
  static const bowenVoice = 'prime_bowen';

  /// 台灣語音的說話人編號（0 欣然、1 安辰、2 柏文）；系統語音回傳 null。
  static int? speakerOf(String v) => switch (v) {
        primeVoice => 0,
        anchenVoice => 1,
        bowenVoice => 2,
        _ => null,
      };

  static String get voice => appdata.settings['novelTtsVoice'] as String? ?? systemVoice;

  static set voice(String v) {
    appdata.settings['novelTtsVoice'] = v;
    appdata.saveData();
  }

  static String get primeDir => '${App.dataPath}/primetts';

  /// [speaker] 這個聲音的檔案都下載好了沒（0 欣然、1/2 男聲）。
  static Future<bool> primeReady([int speaker = 0]) async {
    try {
      return await _channel.invokeMethod<bool>(
            'primeReady',
            {'dir': primeDir, 'speaker': speaker},
          ) ??
          false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 台灣語音共用的檔案：存成的檔名 → 在 Hugging Face 上的路徑、大小（都是 Apache-2.0）。
  /// 模型：https://huggingface.co/Luigi/PrimeTTS；
  /// 注音字典、BERT 字表、英文發音字典取自它的網頁試聽版。
  static const _primeCommon = {
    'g2pw.onnx': ('Luigi/PrimeTTS/resolve/main/g2pw_int8/g2pw_int8.onnx', 159709000),
    'bert_vocab.txt': ('spaces/Luigi/PrimeTTS-vs-Inflect-Nano-v1/resolve/main/assets/g2pw/bert_vocab.txt', 110000),
    'g2pw_meta.json': ('spaces/Luigi/PrimeTTS-vs-Inflect-Nano-v1/resolve/main/assets/g2pw/g2pw_meta.json', 292000),
    'char_bopomofo_dict.json': ('spaces/Luigi/PrimeTTS-vs-Inflect-Nano-v1/resolve/main/assets/g2pw/char_bopomofo_dict.json', 1851000),
    'cmudict.json': ('spaces/Luigi/PrimeTTS-vs-Inflect-Nano-v1/resolve/main/assets/text/cmudict.json', 6361000),
  };

  /// 欣然：單人聲模型（音質最乾淨）。
  static const _xinranModel = (
    'model.onnx',
    'Luigi/PrimeTTS/resolve/main/v2_mbistft_16k/primetts_v2_xinran_fp16.onnx',
    55762000,
  );

  /// 安辰、柏文：三人聲模型，兩個男聲共用一個檔。
  static const _maleModel = (
    'model_v21.onnx',
    'Luigi/PrimeTTS/resolve/main/v21_mbistft_16k/primetts_v21_3voice.onnx',
    116947806,
  );

  /// [speaker] 需要的全部檔案。
  static Map<String, (String, int)> _primeFilesFor(int speaker) {
    final (name, path, size) = speaker == 0 ? _xinranModel : _maleModel;
    return {name: (path, size), ..._primeCommon};
  }

  /// 這個聲音還要下載多少 MB（已經有的檔案不算）。
  static Future<int> primeDownloadMB(int speaker) async {
    var total = 0;
    for (final MapEntry(key: name, value: (_, size)) in _primeFilesFor(speaker).entries) {
      if (!await File('$primeDir/$name').exists()) total += size;
    }
    return (total / 1000000).round();
  }

  /// 這個聲音刪掉會省下多少 MB（另一組聲音還要用的共用檔不算）。
  static Future<int> primeDeleteMB(int speaker) async {
    final (name, _, size) = speaker == 0 ? _xinranModel : _maleModel;
    final (other, _, _) = speaker == 0 ? _maleModel : _xinranModel;
    var total = size;
    if (!await File('$primeDir/$other').exists()) {
      total += _primeCommon.values.fold<int>(0, (a, b) => a + b.$2);
    }
    if (!await File('$primeDir/$name').exists()) return 0;
    return (total / 1000000).round();
  }

  /// 下載 [speaker] 這個台灣語音。Hugging Face 連不上（例如在中國）就改用 hf-mirror.com。
  static Future<void> downloadPrime(
    int speaker,
    void Function(double progress) onProgress,
    CancelToken cancel,
  ) async {
    final dir = Directory(primeDir);
    await dir.create(recursive: true);
    final missing = <String, (String, int)>{};
    for (final e in _primeFilesFor(speaker).entries) {
      if (!await File('${dir.path}/${e.key}').exists()) missing[e.key] = e.value;
    }
    final total = missing.values.fold<int>(0, (a, b) => a + b.$2);
    if (total == 0) {
      onProgress(1);
      return;
    }
    var done = 0;
    final dio = Dio(BaseOptions(
      connectTimeout: const Duration(seconds: 20),
      receiveTimeout: const Duration(seconds: 60),
    ));
    for (final MapEntry(key: name, value: (path, size)) in missing.entries) {
      final file = File('${dir.path}/$name');
      final part = '${file.path}.part';
      Object? error;
      for (final host in const ['https://huggingface.co/', 'https://hf-mirror.com/']) {
        try {
          await dio.download(
            '$host$path',
            part,
            cancelToken: cancel,
            onReceiveProgress: (got, all) {
              final expected = all > 0 ? all : size;
              onProgress((done + size * (got / expected).clamp(0.0, 1.0)) / total);
            },
          );
          error = null;
          break;
        } on DioException catch (e) {
          if (CancelToken.isCancel(e)) rethrow;
          error = e;
        }
      }
      if (error != null) throw error;
      await File(part).rename(file.path);
      done += size;
      onProgress(done / total);
    }
  }

  /// 刪掉 [speaker] 這組台灣語音（欣然，或兩個男聲一起）；另一組也沒了就整個資料夾刪掉。
  /// 先讓原生端關掉模型。
  static Future<void> deletePrime(int speaker) async {
    try {
      await _channel.invokeMethod('primeRelease');
    } on MissingPluginException {
      // 桌面版沒有原生端
    }
    final (name, _, _) = speaker == 0 ? _xinranModel : _maleModel;
    final (other, _, _) = speaker == 0 ? _maleModel : _xinranModel;
    final dir = Directory(primeDir);
    if (await File('$primeDir/$other').exists()) {
      final f = File('$primeDir/$name');
      if (await f.exists()) await f.delete();
    } else if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
    final current = speakerOf(voice);
    if (current != null && (current == 0) == (speaker == 0)) voice = systemVoice;
  }

  static const rates = [0.75, 1.0, 1.25, 1.5, 2.0];

  /// 語速（1 是正常），全部小說共用。
  static double get rate =>
      (appdata.settings['novelTtsRate'] as num?)?.toDouble() ?? 1.0;

  static set rate(double v) {
    appdata.settings['novelTtsRate'] = v;
    appdata.saveData();
  }

  static String rateLabel(double r) => r == r.roundToDouble()
      ? '${r.toInt()}x'
      : '${double.parse(r.toStringAsFixed(2))}x';

  /// 句尾：中日文句讀（連同後面的右引號、右括號），英文句點後面接空白，或換行。
  static final _sentenceEnd = RegExp(
    r'[。！？!?；;…]+[」』”’）)\]"]*|\.(?=\s)[”’"]*|\n',
  );

  /// 句子太長時找逗號再切，翻頁才跟得上唸到的地方。
  static const _maxLength = 120;
  static final _comma = RegExp(r'[，,、：:]');

  /// 把一段內容切成一句一句（插圖跳過）。
  static List<TtsChunk> chunks(List<NovelBlock> blocks) {
    final out = <TtsChunk>[];
    void add(String text, int base, int from, int to) {
      while (to - from > _maxLength) {
        var cut = -1;
        for (final m in _comma.allMatches(text.substring(from, from + _maxLength))) {
          if (m.end >= 30) cut = from + m.end;
        }
        if (cut < 0) cut = from + _maxLength;
        add(text, base, from, cut);
        from = cut;
      }
      final piece = text.substring(from, to);
      final lead = piece.length - piece.trimLeft().length;
      final trimmed = piece.trim();
      if (trimmed.isEmpty) return;
      out.add(TtsChunk(base + from + lead, trimmed));
    }

    final offsets = blockOffsets(blocks);
    for (var i = 0; i < blocks.length; i++) {
      final text = switch (blocks[i]) {
        HeadingBlock(:final text) => text,
        ParagraphBlock(:final text) => text,
        ImageBlock() => null,
      };
      if (text == null) continue;
      var from = 0;
      for (final m in _sentenceEnd.allMatches(text)) {
        add(text, offsets[i], from, m.end);
        from = m.end;
      }
      add(text, offsets[i], from, text.length);
    }
    return out;
  }
}
