import 'dart:isolate';

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:venera/foundation/app.dart';
import 'package:venera/novel/epub_parser.dart';
import 'package:venera/novel/novel_models.dart';
import 'package:venera/utils/io.dart';

/// EPUB 也可能是漫畫（每一頁只有一張圖）。這種 EPUB 匯入成漫畫，不是小說。
///
/// 是漫畫的話，照 EPUB 的頁序把圖片取出來，打包成暫存的 cbz（附 ComicInfo.xml
/// 記書名、作者），交給漫畫匯入；回傳那個 cbz。不是漫畫（或讀不了）回傳 null。
/// 用完要刪掉回傳檔案所在的資料夾。
/// [outDir] 有給時 cbz 放在那裡（一次匯入很多本時放同一個資料夾）。
Future<File?> epubComicToCbz(File epub, {String? outDir}) async {
  final Uint8List bytes;
  try {
    bytes = await epub.readAsBytes();
  } catch (_) {
    return null;
  }
  final name = epub.name;
  final fallback = name.contains('.') ? name.substring(0, name.lastIndexOf('.')) : name;
  final out = outDir ?? FilePath.join(App.cachePath, 'epub_comic_${DateTime.now().microsecondsSinceEpoch}');
  try {
    final path = await Isolate.run(() => convertEpubComic(bytes, fallback, out));
    return path == null ? null : File(path);
  } catch (_) {
    return null;
  }
}

/// 少於這麼多張圖不當漫畫（插圖很多的小說也只是幾十張圖配上大量文字）。
const _minPages = 8;

/// 平均每張圖配的字數在這以下才算漫畫（頁碼、章名這種零星文字不影響）。
const _maxCharsPerPage = 20;

@visibleForTesting
String? convertEpubComic(Uint8List bytes, String fallbackTitle, String outDir) {
  final eb = EpubBook.open(bytes);
  final meta = eb.parseMeta(fallbackTitle: fallbackTitle);
  final pages = <String>[];
  final seen = <String>{};
  var chars = 0;
  for (final s in meta.sections) {
    for (final b in eb.blocks(s.ref)) {
      switch (b) {
        case ImageBlock(:final path):
          if (seen.add(path)) pages.add(path);
        case ParagraphBlock(:final text):
          chars += text.trim().length;
        case HeadingBlock(:final text):
          chars += text.trim().length;
      }
    }
  }
  if (pages.length < _minPages || chars > pages.length * _maxCharsPerPage) {
    return null;
  }
  final archive = Archive();
  var n = 0;
  for (final p in pages) {
    final data = eb.read(p);
    if (data == null || data.isEmpty) continue;
    n++;
    var ext = p.split('.').last.toLowerCase();
    if (ext.length > 4 || ext.contains('/')) ext = 'jpg';
    archive.addFile(ArchiveFile.noCompress('${n.toString().padLeft(4, '0')}.$ext', data.length, data));
  }
  if (n < _minPages) return null;
  String esc(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;');
  final title = meta.title.trim().isEmpty ? fallbackTitle : meta.title.trim();
  archive.addFile(ArchiveFile.string(
    'ComicInfo.xml',
    '<?xml version="1.0" encoding="utf-8"?>\n<ComicInfo>\n'
        '  <Title>${esc(title)}</Title>\n'
        '${meta.author.isEmpty ? '' : '  <Writer>${esc(meta.author)}</Writer>\n'}'
        '</ComicInfo>\n',
  ));
  final safe = title.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
  final file = File('$outDir/${safe.isEmpty ? 'comic' : safe}.cbz');
  file.parent.createSync(recursive: true);
  file.writeAsBytesSync(ZipEncoder().encodeBytes(archive));
  return file.path;
}

/// 刪掉 [epubComicToCbz] 留下的暫存資料夾。
Future<void> deleteEpubComicTemp(File cbz) async {
  try {
    await cbz.parent.delete(recursive: true);
  } catch (_) {}
}

