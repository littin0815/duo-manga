import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:enough_convert/enough_convert.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/novel/epub_parser.dart';
import 'package:venera/novel/novel_models.dart';
import 'package:venera/novel/novel_sort.dart';
import 'package:venera/novel/txt_parser.dart';

const _story = '話說天下大勢，分久必合，合久必分。這是一個很長的故事，'
    '我們從這裡開始說起，他們走到了山上看見了很多人在那裡等著。';

String _chapters(int n) => [
      for (var i = 1; i <= n; i++) '第${'一二三四五'[i - 1]}章 標題$i\n${_story * 8}',
    ].join('\n');

void main() {
  group('TXT 編碼', () {
    test('UTF-8 含 BOM', () {
      final bytes = Uint8List.fromList([0xEF, 0xBB, 0xBF, ...utf8.encode('你好')]);
      expect(TxtParser.decode(bytes), ('你好', 'utf-8'));
    });

    test('GBK 簡體', () {
      final text = '这是一个很长的故事，我们从这里开始说起。' * 20;
      final bytes = Uint8List.fromList(const GbkCodec().encode(text));
      final (decoded, enc) = TxtParser.decode(bytes);
      expect(enc, 'gbk');
      expect(decoded, text);
    });

    test('Big5 繁體', () {
      final text = '這是一個很長的故事，我們從這裡開始說起。' * 20;
      final bytes = Uint8List.fromList(const Big5Codec().encode(text));
      final (decoded, enc) = TxtParser.decode(bytes);
      expect(enc, 'big5');
      expect(decoded, text);
    });
  });

  group('TXT 切章', () {
    test('第X章 標題', () {
      final text = TxtParser.normalize('書名\n作者\n${_chapters(3)}');
      final chapters = TxtParser.splitChapters(text);
      expect(chapters.map((c) => c.$1).toList(),
          ['開始', '第一章 標題1', '第二章 標題2', '第三章 標題3']);
      // 範圍接得起來
      for (var i = 1; i < chapters.length; i++) {
        expect(chapters[i].$2, chapters[i - 1].$3);
      }
      expect(chapters.last.$3, text.length);
    });

    test('內文裡的「第一次」不是章節', () {
      final text = TxtParser.normalize('$_story\n第一次見面\n$_story');
      final chapters = TxtParser.splitChapters(text);
      expect(chapters.length, 1);
    });

    test('沒有章節標題就照長度切', () {
      final text = TxtParser.normalize(List.filled(400, _story).join('\n'));
      final chapters = TxtParser.splitChapters(text);
      expect(chapters.length, greaterThan(1));
      expect(chapters.first.$1, '第 1 段');
      expect(chapters.last.$3, text.length);
    });
  });

  group('EPUB', () {
    Uint8List makeEpub({String? seriesMeta, String rights = ''}) {
      final archive = Archive();
      void add(String name, String text) =>
          archive.add(ArchiveFile.string(name, text));
      add('mimetype', 'application/epub+zip');
      add('META-INF/container.xml',
          '<container><rootfiles><rootfile full-path="OEBPS/content.opf"/></rootfiles></container>');
      add('OEBPS/content.opf', '''<?xml version="1.0"?>
<package xmlns="http://www.idpf.org/2007/opf"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
<dc:title>測試書</dc:title><dc:creator>作者</dc:creator><dc:language>zh</dc:language>
<dc:rights>$rights</dc:rights>
<meta name="cover" content="cov"/>${seriesMeta ?? ''}
</metadata><manifest>
<item id="cov" href="Images/cover.jpg" media-type="image/jpeg"/>
<item id="c1" href="Text/ch1.xhtml" media-type="application/xhtml+xml"/>
<item id="c2" href="Text/ch%202.xhtml" media-type="application/xhtml+xml"/>
<item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
</manifest><spine toc="ncx"><itemref idref="c1"/><itemref idref="c2"/></spine></package>''');
      add('OEBPS/toc.ncx', '''<ncx><navMap>
<navPoint><navLabel><text>第一章</text></navLabel><content src="Text/ch1.xhtml"/></navPoint>
<navPoint><navLabel><text>第二章</text></navLabel><content src="Text/ch%202.xhtml#p1"/></navPoint>
</navMap></ncx>''');
      add('OEBPS/Images/cover.jpg', 'JPEG');
      add('OEBPS/Text/ch1.xhtml', '''<html><body>
<h1>第一章</h1><p>第一段<b>粗體</b>文字</p><p>第二段<br/>換行</p>
<div><img src="../Images/cover.jpg"/></div><p><ruby>漢<rt>かん</rt></ruby>字</p></body></html>''');
      add('OEBPS/Text/ch 2.xhtml', '<html><body><p>第二章內容</p></body></html>');
      return Uint8List.fromList(ZipEncoder().encode(archive));
    }

    test('中繼資料、封面、目錄', () {
      final book = EpubBook.open(makeEpub(
        seriesMeta: '<meta name="calibre:series" content="某套書"/>'
            '<meta name="calibre:series_index" content="3.0"/>',
        rights: 'Copyright (c) 1999 by Someone',
      ));
      final meta = book.parseMeta(fallbackTitle: 'x');
      expect(meta.title, '測試書');
      expect(meta.author, '作者');
      expect(meta.seriesName, '某套書');
      expect(meta.seriesIndex, 3.0);
      expect(meta.year, 1999);
      expect(meta.coverPath, 'OEBPS/Images/cover.jpg');
      expect(meta.sections.map((s) => s.ref),
          ['OEBPS/Text/ch1.xhtml', 'OEBPS/Text/ch 2.xhtml']);
      expect(meta.toc.map((t) => (t.title, t.section)),
          [('第一章', 0), ('第二章', 1)]);
      expect(book.read(meta.coverPath!), isNotNull);
    });

    test('XHTML 轉區塊', () {
      final book = EpubBook.open(makeEpub());
      final blocks = book.blocks('OEBPS/Text/ch1.xhtml');
      expect(blocks[0], isA<HeadingBlock>());
      expect((blocks[1] as ParagraphBlock).text, '第一段粗體文字');
      expect((blocks[2] as ParagraphBlock).text, '第二段');
      expect((blocks[3] as ParagraphBlock).text, '換行');
      expect((blocks[4] as ImageBlock).path, 'OEBPS/Images/cover.jpg');
      // 注音不顯示
      expect((blocks[5] as ParagraphBlock).text, '漢字');
    });
  });

  group('套書排序', () {
    List<String> sorted(List<SortableBook> books) =>
        [for (final i in NovelSort.order(books)) books[i].title];

    test('書名數字（中文、阿拉伯），沒有數字的放最後', () {
      final books = [
        for (final t in ['第10卷', '【番外】無星夜', '第2章', '第1章', '第三集'])
          SortableBook(title: t),
      ];
      expect(sorted(books), ['第1章', '第2章', '第三集', '第10卷', '【番外】無星夜']);
    });

    test('沒有序號時照出版年', () {
      final books = [
        SortableBook(title: 'Chamber', year: 1998),
        SortableBook(title: 'Cursed', year: 2016),
        SortableBook(title: 'Sorcerer', year: 1997),
      ];
      expect(sorted(books), ['Sorcerer', 'Chamber', 'Cursed']);
    });

    test('子系列：本傳在前，其他照出版時間', () {
      final books = [
        SortableBook(title: 'EX1', subSeries: 'EX', seriesIndex: 1, year: 2018),
        SortableBook(title: 'M2', subSeries: 'M', seriesIndex: 2, year: 2016),
        SortableBook(title: 'M10', subSeries: 'M', seriesIndex: 10, year: 2017),
        SortableBook(title: 'M1', subSeries: 'M', seriesIndex: 1, year: 2016),
        SortableBook(title: 'B1', subSeries: 'B', seriesIndex: 1, year: 2016),
      ];
      expect(sorted(books), ['M1', 'M2', 'M10', 'B1', 'EX1']);
    });
  });
}
