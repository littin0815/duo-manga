import 'dart:convert';
import 'dart:typed_data';

import 'package:enough_convert/enough_convert.dart';
import 'package:venera/novel/novel_models.dart';

/// TXT 小說：判斷編碼、整理換行、切章節。全部是純函式，可以在 isolate 裡跑。
abstract class TxtParser {
  /// 兩種寫法都常見的字（簡繁共用），用來判斷 GBK / Big5 哪個解碼才是對的：
  /// 用錯的編碼解出來大多是罕用字，這些字的比例會很低。
  static const _common =
      '的一是不了人我在有他中大上到就出也你生能而子那得下自之年作用道行所然家'
      '事成方多去如都同起看定天分好小部其主心她本前但因只想日者意力它把機十民'
      '第公此已工使情明性知全三又關点點正外兩高間由問很最重並物手應向頭文體相見'
      '被利什二等或新己制身果加西月話合回特代內信表化老給世位次度門任常先海通教'
      '兒原東聲提立及比員解水名真論處走義各入几幾口認條平系氣題活爾更別打女變四'
      '神總何電數安少報才結反受目太量再感建務做接必場件計管期市直資命山金指克許'
      '統區保至隊形社便空決治展馬科司五基眼書非則聽白卻界達光放強即像難且權思王'
      '這個們來說會時要對於著過後裡種經麼現當沒動面還進樣理開從實發';

  static final Set<int> _commonRunes = _common.runes.toSet();

  /// 把位元組解成文字。回傳（文字, 編碼名稱）。
  static (String, String) decode(Uint8List bytes) {
    // BOM
    if (bytes.length >= 3 &&
        bytes[0] == 0xEF &&
        bytes[1] == 0xBB &&
        bytes[2] == 0xBF) {
      return (utf8.decode(bytes.sublist(3), allowMalformed: true), 'utf-8');
    }
    if (bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) {
      return (_utf16(bytes.sublist(2), littleEndian: true), 'utf-16le');
    }
    if (bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
      return (_utf16(bytes.sublist(2), littleEndian: false), 'utf-16be');
    }
    try {
      return (const Utf8Decoder(allowMalformed: false).convert(bytes), 'utf-8');
    } catch (_) {}
    String? gbk, big5;
    try {
      gbk = const GbkDecoder().convert(bytes);
    } catch (_) {}
    try {
      big5 = const Big5Decoder().convert(bytes);
    } catch (_) {}
    if (gbk != null && big5 != null) {
      return _score(gbk) >= _score(big5) ? (gbk, 'gbk') : (big5, 'big5');
    }
    if (gbk != null) return (gbk, 'gbk');
    if (big5 != null) return (big5, 'big5');
    // 都不行：用寬鬆模式，各自算分數挑一個
    final g = const GbkDecoder(allowInvalid: true).convert(bytes);
    final b = const Big5Decoder(allowInvalid: true).convert(bytes);
    final u = utf8.decode(bytes, allowMalformed: true);
    final scores = {
      'gbk': _score(g),
      'big5': _score(b),
      'utf-8': _score(u),
    };
    final best = scores.entries.reduce((a, c) => c.value > a.value ? c : a).key;
    return (best == 'gbk' ? g : best == 'big5' ? b : u, best);
  }

  static String _utf16(Uint8List bytes, {required bool littleEndian}) {
    final units = <int>[];
    for (var i = 0; i + 1 < bytes.length; i += 2) {
      units.add(littleEndian
          ? bytes[i] | (bytes[i + 1] << 8)
          : (bytes[i] << 8) | bytes[i + 1]);
    }
    return String.fromCharCodes(units);
  }

  /// 常用字在中日韓文字裡的比例（取前 20 萬字就夠了）。
  static double _score(String text) {
    var cjk = 0, common = 0, n = 0;
    for (final r in text.runes) {
      if (++n > 200000) break;
      if (r >= 0x4E00 && r <= 0x9FFF) {
        cjk++;
        if (_commonRunes.contains(r)) common++;
      }
    }
    return cjk == 0 ? 0 : common / cjk;
  }

  /// 統一換行、去掉 BOM 和多餘的空行；每一行去掉頭尾空白（段首縮排排版時再加）。
  static String normalize(String text) {
    text = text.replaceAll('﻿', '').replaceAll('\r\n', '\n');
    text = text.replaceAll('\r', '\n');
    final lines = text.split('\n');
    final out = StringBuffer();
    var blank = false;
    for (var line in lines) {
      line = line.replaceAll(RegExp(r'^[\s　]+|[\s　]+$'), '');
      if (line.isEmpty) {
        blank = true;
        continue;
      }
      if (out.isNotEmpty) out.write(blank ? '\n' : '\n');
      out.write(line);
      blank = false;
    }
    return out.toString();
  }

  static const _num = r'[0-9０-９零〇○一二三四五六七八九十百千萬万两兩]+';

  /// 章節標題的規則，由嚴到寬。
  static final _rules = <RegExp>[
    RegExp(
      '^(?:第$_num[章回節节卷集部篇話话幕]|序章|序幕|序言|楔子|引子|終章|终章|尾聲|尾声|'
      '後記|后记|番外|插曲|間章|间章|外傳|外传)[^\\n]{0,40}\$',
      multiLine: true,
    ),
    RegExp(r'^(?:Chapter|CHAPTER|Prologue|Epilogue)\b[^\n]{0,60}$',
        multiLine: true),
    // 只有一個數字的行（輕小說常見的小節編號 1、2、3…）
    RegExp(r'^[0-9０-９]{1,3}$', multiLine: true),
  ];

  /// 切章節。[text] 是 [normalize] 過的。
  static List<(String, int, int)> splitChapters(String text) {
    if (text.isEmpty) return [('全文', 0, 0)];
    List<(String, int)>? best;
    for (final rule in _rules) {
      final marks = <(String, int)>[];
      for (final m in rule.allMatches(text)) {
        marks.add((m.group(0)!.trim(), m.start));
      }
      if (marks.length < 2) continue;
      if (_reasonable(marks, text.length)) {
        best = marks;
        break;
      }
    }
    final chapters = <(String, int, int)>[];
    if (best == null) {
      // 切不出來：每 6000 字一段，盡量在換行處切
      const size = 6000;
      var start = 0, n = 1;
      while (start < text.length) {
        var end = start + size;
        if (end >= text.length) {
          end = text.length;
        } else {
          final nl = text.indexOf('\n', end);
          if (nl != -1 && nl - end < 800) end = nl + 1;
        }
        chapters.add(('第 $n 段', start, end));
        start = end;
        n++;
      }
      return chapters;
    }
    // 第一個標題前面還有內容（書名、作者、序）就當成一段「開始」
    if (best.first.$2 > 0 && text.substring(0, best.first.$2).trim().isNotEmpty) {
      chapters.add(('開始', 0, best.first.$2));
    }
    for (var i = 0; i < best.length; i++) {
      final end = i + 1 < best.length ? best[i + 1].$2 : text.length;
      chapters.add((best[i].$1, best[i].$2, end));
    }
    return chapters;
  }

  /// 標題之間的平均長度要合理，太密（像是內文裡剛好有「第一次」）就不用這條規則。
  static bool _reasonable(List<(String, int)> marks, int length) {
    final avg = length / marks.length;
    return avg >= 300;
  }

  /// 整本解析：回傳（整理過的文字, 段落清單, 目錄）。
  static (String, List<NovelSection>, List<NovelTocEntry>) parse(
    Uint8List bytes,
  ) {
    final (raw, _) = decode(bytes);
    final text = normalize(raw);
    final chapters = splitChapters(text);
    final sections = <NovelSection>[];
    final toc = <NovelTocEntry>[];
    for (final (title, start, end) in chapters) {
      toc.add(NovelTocEntry(title, sections.length));
      sections.add(NovelSection(ref: '', start: start, end: end));
    }
    return (text, sections, toc);
  }

  /// 一段文字轉成區塊：每一行一段；段首是章節標題的話當標題。
  static List<NovelBlock> blocks(String text) {
    final out = <NovelBlock>[];
    final lines = text.split('\n');
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      if (line.isEmpty) continue;
      if (i == 0 && _rules.first.hasMatch(line)) {
        out.add(HeadingBlock(line, 2));
      } else {
        out.add(ParagraphBlock(line));
      }
    }
    return out;
  }

  /// 書名：檔名去掉副檔名。
  static String titleOf(String fileName) =>
      fileName.replaceAll(RegExp(r'\.txt$', caseSensitive: false), '').trim();
}
