import 'dart:convert';

import 'package:venera/foundation/image_translation/llm_translator.dart';
import 'package:venera/foundation/image_translation/translation_targets.dart';
import 'package:venera/foundation/log.dart';
import 'package:venera/novel/novel_manager.dart';
import 'package:venera/novel/novel_models.dart';
import 'package:venera/utils/io.dart';
import 'package:venera/utils/opencc.dart';

/// 文字轉換：簡繁互換。
enum NovelScript {
  original('原文'),
  traditional('繁體'),
  simplified('簡體');

  const NovelScript(this.label);

  final String label;

  static NovelScript fromName(String? name) => NovelScript.values
      .firstWhere((s) => s.name == name, orElse: () => original);

  String apply(String text) => switch (this) {
        original => text,
        traditional => OpenCC.simplifiedToTraditional(text),
        simplified => OpenCC.traditionalToSimplified(text),
      };
}

List<NovelBlock> convertScript(List<NovelBlock> blocks, NovelScript script) {
  if (script == NovelScript.original) return blocks;
  return [
    for (final b in blocks)
      switch (b) {
        HeadingBlock(:final text, :final level) =>
          HeadingBlock(script.apply(text), level),
        ParagraphBlock(:final text) => ParagraphBlock(script.apply(text)),
        ImageBlock() => b,
      },
  ];
}

/// 用使用者在「圖片翻譯」設定好的 AI 服務翻譯小說，翻好的存在書的資料夾裡，
/// 同一段不會再花第二次錢。
abstract class NovelTranslator {
  static const _prompt =
      '你是资深的文学翻译。将用户提供的 JSON 对象中 lines 数组里每个元素的 text 字段'
      '翻译成\$target。要求：忠实原文，文笔流畅自然，符合小说的叙事语气，对白保留'
      '角色的说话口吻，不要增删内容，不要加注释。\n'
      '人名、地名、咒语、组织名等专有名词的译法必须前后一致：glossary 字段给出的是'
      '已确定的译法（键为原文，值为译文），出现时必须沿用；本次新出现的专有名词连同'
      '采用的译法收集到 names 字段返回（只收录简短的专有名词）。\n'
      '只输出一个 JSON 对象，格式为 {"lines":[{"id":0,"text":"译文"}],'
      '"names":{"原文":"译文"}}，lines 中每个 id 恰好出现一次，不要输出任何其他内容。';

  static bool get isConfigured => LlmTranslator.isConfigured;

  static String _cachePath(Novel book, String target, int section) =>
      FilePath.join(NovelManager().bookDir(book), 'tr_${target}_$section.json');

  static String _glossaryPath(Novel book, String target) =>
      FilePath.join(NovelManager().bookDir(book), 'tr_${target}_names.json');

  static bool isCached(Novel book, String target, int section) =>
      File(_cachePath(book, target, section)).existsSync();

  /// 翻譯一段。[onProgress] 回報（已翻好的段落數, 全部段落數）。
  static Future<List<NovelBlock>> translate(
    Novel book,
    int section,
    List<NovelBlock> blocks,
    String target, {
    void Function(int done, int total)? onProgress,
  }) async {
    final texts = <String>[
      for (final b in blocks)
        if (b is HeadingBlock) b.text else if (b is ParagraphBlock) b.text,
    ];
    if (texts.isEmpty) return blocks;
    final translated = await _translateTexts(
        book, texts, target, _cachePath(book, target, section), onProgress);
    var k = 0;
    return [
      for (final b in blocks)
        switch (b) {
          HeadingBlock(:final level) => HeadingBlock(translated[k++], level),
          ParagraphBlock() => ParagraphBlock(translated[k++]),
          ImageBlock() => b,
        },
    ];
  }

  /// 拆成一句一句（英文以 . ! ? 結尾、中日文以。！？結尾，後面可接引號括號）。
  static List<String> splitSentences(String text) {
    final out = <String>[];
    final re = RegExp(r'''[^.!?。！？…]*(?:[.!?。！？…]+|$)["'”’」』）)]*\s*''');
    for (final m in re.allMatches(text)) {
      final s = m.group(0)!.trim();
      if (s.isEmpty) continue;
      // 太短的（例如 Mr. 、縮寫）接回前一句
      if (out.isNotEmpty &&
          (s.length < 4 || RegExp(r'(Mr|Mrs|Ms|Dr|St|Prof)\.$').hasMatch(out.last))) {
        out[out.length - 1] = '${out.last} $s';
      } else {
        out.add(s);
      }
    }
    return out.isEmpty ? [text] : out;
  }

  /// 對照模式：一句原文接一句譯文（原文在前）。逐句翻譯，存在另一個快取。
  static Future<List<NovelBlock>> translateBilingual(
    Novel book,
    int section,
    List<NovelBlock> blocks,
    String target, {
    void Function(int done, int total)? onProgress,
  }) async {
    final units = <List<String>>[
      for (final b in blocks)
        switch (b) {
          HeadingBlock(:final text) => [text],
          ParagraphBlock(:final text) => splitSentences(text),
          ImageBlock() => const <String>[],
        },
    ];
    final texts = [for (final u in units) ...u];
    if (texts.isEmpty) return blocks;
    final cache = FilePath.join(
        NovelManager().bookDir(book), 'tr_${target}_s_$section.json');
    final translated =
        await _translateTexts(book, texts, target, cache, onProgress);
    var k = 0;
    final out = <NovelBlock>[];
    for (var i = 0; i < blocks.length; i++) {
      final b = blocks[i];
      if (b is ImageBlock) {
        out.add(b);
        continue;
      }
      for (final s in units[i]) {
        final t = translated[k++];
        if (b is HeadingBlock) {
          out.add(HeadingBlock(s, b.level));
          if (t.trim() != s.trim()) out.add(HeadingBlock(t, b.level));
        } else {
          out.add(ParagraphBlock(s));
          if (t.trim() != s.trim()) out.add(ParagraphBlock(t));
        }
      }
    }
    return out;
  }

  static Future<List<String>> _translateTexts(
    Novel book,
    List<String> texts,
    String target,
    String cachePath,
    void Function(int done, int total)? onProgress,
  ) async {
    final cache = File(cachePath);
    List<String>? translated;
    if (cache.existsSync()) {
      try {
        final v = jsonDecode(await cache.readAsString());
        if (v is List && v.length == texts.length) {
          translated = [for (final e in v) e.toString()];
        }
      } catch (_) {}
    }
    if (translated == null) {
      final glossaryFile = File(_glossaryPath(book, target));
      var glossary = <String, String>{};
      if (glossaryFile.existsSync()) {
        try {
          glossary = Map<String, String>.from(
              jsonDecode(await glossaryFile.readAsString()) as Map);
        } catch (_) {}
      }
      final prompt =
          _prompt.replaceAll(r'$target', TranslationTargets.promptName(target));
      final out = <String>[];
      // 一次送一批：最多 40 段或 3000 字
      var i = 0;
      while (i < texts.length) {
        final batch = <String>[];
        var chars = 0;
        while (i < texts.length &&
            batch.length < 40 &&
            (batch.isEmpty || chars + texts[i].length <= 3000)) {
          batch.add(texts[i]);
          chars += texts[i].length;
          i++;
        }
        onProgress?.call(out.length, texts.length);
        final result = await LlmTranslator.translateBatch(
          batch,
          target,
          glossary: glossary,
          systemPrompt: prompt,
        );
        for (var k = 0; k < batch.length; k++) {
          final t = k < result.texts.length ? result.texts[k].trim() : '';
          out.add(t.isEmpty ? batch[k] : t);
        }
        if (result.glossary.isNotEmpty) {
          glossary = {...glossary, ...result.glossary};
          try {
            await glossaryFile.writeAsString(jsonEncode(glossary));
          } catch (e) {
            Log.warning('Novel', 'Failed to save glossary: $e');
          }
        }
      }
      onProgress?.call(texts.length, texts.length);
      translated = out;
      try {
        await cache.writeAsString(jsonEncode(out));
      } catch (e) {
        Log.warning('Novel', 'Failed to save translation: $e');
      }
    }
    return translated;
  }
}
