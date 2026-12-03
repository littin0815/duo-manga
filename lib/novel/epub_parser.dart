import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'package:venera/novel/novel_models.dart';
import 'package:xml/xml.dart';

class EpubFormatException implements Exception {
  EpubFormatException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// EPUB 小說：讀 OPF（書名、作者、套書、封面、spine）、目錄，和每一段的內容。
class EpubBook {
  EpubBook._(this._archive);

  final Archive _archive;

  static EpubBook open(Uint8List bytes) {
    final Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(bytes);
    } catch (e) {
      throw EpubFormatException('不是有效的 EPUB 檔（$e）');
    }
    return EpubBook._(archive);
  }

  Uint8List? read(String path) {
    final file = _archive.findFile(path) ?? _findIgnoreCase(path);
    if (file == null || !file.isFile) return null;
    return file.content;
  }

  ArchiveFile? _findIgnoreCase(String path) {
    final lower = path.toLowerCase();
    for (final f in _archive.files) {
      if (f.name.toLowerCase() == lower) return f;
    }
    return null;
  }

  String? _readText(String path) {
    final bytes = read(path);
    if (bytes == null) return null;
    return utf8.decode(bytes, allowMalformed: true);
  }

  /// 解析中繼資料、spine、目錄。
  NovelMeta parseMeta({required String fallbackTitle}) {
    final container = _readText('META-INF/container.xml');
    if (container == null) throw EpubFormatException('EPUB 缺少 container.xml');
    final opfPath = RegExp(r'full-path\s*=\s*"([^"]+)"')
        .firstMatch(container)
        ?.group(1);
    if (opfPath == null) throw EpubFormatException('EPUB 找不到 OPF');
    final encryption = _readText('META-INF/encryption.xml');
    if (encryption != null && encryption.contains('EncryptedData')) {
      // 只加密字型（常見的字型混淆）不影響閱讀；加密內文才是 DRM
      final onlyFonts = !RegExp(r'URI="[^"]+\.(x?html?|xml)"', caseSensitive: false)
          .hasMatch(encryption);
      if (!onlyFonts) throw EpubFormatException('這本 EPUB 有 DRM，無法開啟');
    }
    final opfText = _readText(opfPath);
    if (opfText == null) throw EpubFormatException('EPUB 找不到 OPF');
    final opf = XmlDocument.parse(opfText);
    final base = _dir(opfPath);

    Iterable<XmlElement> all(String local) =>
        opf.descendants.whereType<XmlElement>().where((e) => e.localName == local);
    String text(String local) {
      final e = all(local).firstOrNull;
      return e?.innerText.trim() ?? '';
    }

    final title = text('title').isNotEmpty ? text('title') : fallbackTitle;
    final author = text('creator');
    final language = text('language');

    // manifest
    final manifest = <String, (String, String, String)>{}; // id -> (href, type, props)
    for (final item in all('item')) {
      final id = item.getAttribute('id') ?? '';
      final href = item.getAttribute('href') ?? '';
      if (href.isEmpty) continue;
      manifest[id] = (
        _join(base, href),
        item.getAttribute('media-type') ?? '',
        item.getAttribute('properties') ?? '',
      );
    }

    // 套書
    var seriesName = '';
    double? seriesIndex;
    String? collectionId;
    for (final m in all('meta')) {
      final name = m.getAttribute('name');
      final content = m.getAttribute('content');
      if (name == 'calibre:series' && content != null) seriesName = content.trim();
      if (name == 'calibre:series_index' && content != null) {
        seriesIndex = double.tryParse(content);
      }
      if (m.getAttribute('property') == 'belongs-to-collection' &&
          seriesName.isEmpty) {
        seriesName = m.innerText.trim();
        collectionId = m.getAttribute('id');
      }
    }
    if (collectionId != null && seriesIndex == null) {
      for (final m in all('meta')) {
        if (m.getAttribute('refines') == '#$collectionId' &&
            m.getAttribute('property') == 'group-position') {
          seriesIndex = double.tryParse(m.innerText.trim());
        }
      }
    }

    // 出版年：dc:date 合理的話用它，不然從版權宣告找
    int? year;
    final date = text('date');
    final y = int.tryParse(date.length >= 4 ? date.substring(0, 4) : '');
    if (y != null && y >= 1400 && y <= 2200) year = y;
    if (year == null) {
      final rights = text('rights');
      final m = RegExp(r'(?:©|\(c\)|copyright)[^0-9]{0,20}((?:1[4-9]|20)\d\d)',
              caseSensitive: false)
          .firstMatch(rights);
      if (m != null) year = int.parse(m.group(1)!);
    }

    // 封面
    String? cover;
    for (final m in all('meta')) {
      if (m.getAttribute('name') == 'cover') {
        final id = m.getAttribute('content');
        final item = manifest[id];
        if (item != null && item.$2.startsWith('image/')) cover = item.$1;
        // 有些書 content 直接寫檔名
        if (cover == null && id != null) {
          for (final it in manifest.values) {
            if (it.$2.startsWith('image/') && it.$1.endsWith(id)) cover = it.$1;
          }
        }
      }
    }
    cover ??= manifest.values
        .where((it) => it.$3.split(' ').contains('cover-image'))
        .firstOrNull
        ?.$1;
    cover ??= manifest.entries
        .where((e) =>
            e.value.$2.startsWith('image/') &&
            (e.key.toLowerCase().contains('cover') ||
                e.value.$1.toLowerCase().contains('cover')))
        .firstOrNull
        ?.value
        .$1;

    // spine
    final sections = <NovelSection>[];
    String? tocId;
    for (final spine in all('spine')) {
      tocId = spine.getAttribute('toc');
      for (final ref in spine.childElements.where((e) => e.localName == 'itemref')) {
        final item = manifest[ref.getAttribute('idref')];
        if (item == null) continue;
        if (!item.$2.contains('html') && !item.$2.contains('xml')) continue;
        sections.add(NovelSection(ref: item.$1));
      }
    }
    if (sections.isEmpty) throw EpubFormatException('EPUB 沒有內容');
    // 還是沒有封面：用第一段裡的第一張圖
    cover ??= _firstImage(sections.first.ref);

    // 目錄：EPUB3 nav 優先，再來 NCX
    var toc = <NovelTocEntry>[];
    final nav = manifest.values
        .where((it) => it.$3.split(' ').contains('nav'))
        .firstOrNull;
    if (nav != null) toc = _parseNav(nav.$1, sections);
    if (toc.isEmpty) {
      final ncx = manifest[tocId] ??
          manifest.values
              .where((it) => it.$2 == 'application/x-dtbncx+xml')
              .firstOrNull;
      if (ncx != null) toc = _parseNcx(ncx.$1, sections);
    }
    if (toc.isEmpty) {
      for (var i = 0; i < sections.length; i++) {
        toc.add(NovelTocEntry('第 ${i + 1} 節', i));
      }
    }

    return NovelMeta(
      title: title,
      author: author,
      seriesName: seriesName,
      seriesIndex: seriesIndex,
      year: year,
      coverPath: cover,
      sections: sections,
      toc: toc,
      language: language,
    );
  }

  String? _firstImage(String xhtml) {
    final text = _readText(xhtml);
    if (text == null) return null;
    final m = RegExp(r'''<(?:img[^>]*\ssrc|image[^>]*\shref|image[^>]*xlink:href)\s*=\s*["']([^"']+)''',
            caseSensitive: false)
        .firstMatch(text);
    if (m == null) return null;
    return _join(_dir(xhtml), m.group(1)!);
  }

  int _sectionOf(String href, List<NovelSection> sections) {
    final path = href.split('#').first;
    for (var i = 0; i < sections.length; i++) {
      if (sections[i].ref == path) return i;
    }
    final lower = path.toLowerCase();
    for (var i = 0; i < sections.length; i++) {
      if (sections[i].ref.toLowerCase() == lower) return i;
    }
    return -1;
  }

  List<NovelTocEntry> _parseNcx(String path, List<NovelSection> sections) {
    final text = _readText(path);
    if (text == null) return [];
    final XmlDocument doc;
    try {
      doc = XmlDocument.parse(text);
    } catch (_) {
      return [];
    }
    final base = _dir(path);
    final out = <NovelTocEntry>[];
    void walk(XmlElement parent, int depth) {
      for (final p in parent.childElements.where((e) => e.localName == 'navPoint')) {
        final label = p.descendants
                .whereType<XmlElement>()
                .where((e) => e.localName == 'text')
                .firstOrNull
                ?.innerText
                .trim() ??
            '';
        final src = p.childElements
            .where((e) => e.localName == 'content')
            .firstOrNull
            ?.getAttribute('src');
        if (src != null && label.isNotEmpty) {
          final i = _sectionOf(_join(base, src), sections);
          if (i >= 0) out.add(NovelTocEntry(label, i, depth: depth));
        }
        walk(p, depth + 1);
      }
    }

    final navMap = doc.descendants
        .whereType<XmlElement>()
        .where((e) => e.localName == 'navMap')
        .firstOrNull;
    if (navMap != null) walk(navMap, 0);
    return out;
  }

  List<NovelTocEntry> _parseNav(String path, List<NovelSection> sections) {
    final text = _readText(path);
    if (text == null) return [];
    final doc = html_parser.parse(text);
    final base = _dir(path);
    dom.Element? nav;
    for (final n in doc.getElementsByTagName('nav')) {
      final type = n.attributes['epub:type'] ?? n.attributes['type'] ?? '';
      if (type.contains('toc')) nav = n;
    }
    nav ??= doc.getElementsByTagName('nav').firstOrNull;
    if (nav == null) return [];
    final out = <NovelTocEntry>[];
    void walk(dom.Element list, int depth) {
      for (final li in list.children.where((e) => e.localName == 'li')) {
        final a = li.children.where((e) => e.localName == 'a').firstOrNull;
        final href = a?.attributes['href'];
        final label = a?.text.trim() ?? '';
        if (href != null && label.isNotEmpty) {
          final i = _sectionOf(_join(base, href), sections);
          if (i >= 0) out.add(NovelTocEntry(label, i, depth: depth));
        }
        for (final sub in li.children.where((e) => e.localName == 'ol')) {
          walk(sub, depth + 1);
        }
      }
    }

    for (final ol in nav.children.where((e) => e.localName == 'ol')) {
      walk(ol, 0);
    }
    return out;
  }

  /// 一段（一個 XHTML 檔）的內容。
  List<NovelBlock> blocks(String path) {
    final text = _readText(path);
    if (text == null) return const [];
    return parseXhtml(text, _dir(path));
  }

  /// XHTML 轉成區塊：標題、段落、插圖。CSS 一律忽略。
  static List<NovelBlock> parseXhtml(String xhtml, String baseDir) {
    final doc = html_parser.parse(xhtml);
    final body = doc.body ?? doc.documentElement;
    if (body == null) return const [];
    final out = <NovelBlock>[];
    final buffer = StringBuffer();
    int? heading;

    void flush() {
      var s = buffer.toString();
      buffer.clear();
      s = s
          .replaceAll(RegExp(r'[ \t\r\f\v]+'), ' ')
          .replaceAll(RegExp(r' ?\n ?'), '\n')
          .replaceAll(RegExp(r'^[\s　]+|[\s　]+$'), '');
      if (s.isEmpty) {
        heading = null;
        return;
      }
      if (heading != null) {
        out.add(HeadingBlock(s.replaceAll('\n', ' '), heading!));
      } else {
        for (final line in s.split('\n')) {
          final t = line.replaceAll(RegExp(r'^[\s　]+|[\s　]+$'), '');
          if (t.isNotEmpty) out.add(ParagraphBlock(t));
        }
      }
      heading = null;
    }

    const blocksTags = {
      'p', 'div', 'section', 'article', 'blockquote', 'li', 'ul', 'ol', 'tr',
      'table', 'header', 'footer', 'aside', 'figure', 'figcaption', 'pre',
      'dl', 'dt', 'dd', 'hr', 'center',
    };

    void walk(dom.Node node) {
      if (node is dom.Text) {
        buffer.write(node.text.replaceAll('\n', ' '));
        return;
      }
      if (node is! dom.Element) return;
      final tag = node.localName?.toLowerCase() ?? '';
      if (tag == 'script' || tag == 'style' || tag == 'head') return;
      if (tag == 'rt' || tag == 'rp') return; // 注音（ruby）不顯示
      if (tag == 'br') {
        buffer.write('\n');
        return;
      }
      if (tag == 'img' || tag == 'image') {
        final src = node.attributes['src'] ??
            node.attributes['xlink:href'] ??
            node.attributes['href'];
        if (src != null && src.isNotEmpty && !src.startsWith('data:')) {
          flush();
          out.add(ImageBlock(_join(baseDir, src)));
        }
        return;
      }
      final h = RegExp(r'^h([1-6])$').firstMatch(tag);
      if (h != null) {
        flush();
        heading = int.parse(h.group(1)!);
        for (final c in node.nodes) {
          walk(c);
        }
        flush();
        return;
      }
      final isBlock = blocksTags.contains(tag);
      if (isBlock) flush();
      for (final c in node.nodes) {
        walk(c);
      }
      if (isBlock) flush();
    }

    walk(body);
    flush();
    return out;
  }

  static String _dir(String path) {
    final i = path.lastIndexOf('/');
    return i < 0 ? '' : path.substring(0, i);
  }

  /// 把相對路徑接到 [base] 後面，處理 ../ 和 %20。
  static String _join(String base, String href) {
    href = href.split('#').first;
    try {
      href = Uri.decodeFull(href);
    } catch (_) {}
    final parts = <String>[
      if (!href.startsWith('/') && base.isNotEmpty) ...base.split('/'),
    ];
    for (final p in href.split('/')) {
      if (p.isEmpty || p == '.') continue;
      if (p == '..') {
        if (parts.isNotEmpty) parts.removeLast();
      } else {
        parts.add(p);
      }
    }
    return parts.join('/');
  }
}
