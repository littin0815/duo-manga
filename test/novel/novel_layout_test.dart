import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/novel/novel_layout.dart';
import 'package:venera/novel/novel_models.dart';

void main() {
  test('段落跨到寬度不同的另一個螢幕時照新寬度斷行', () {
    const style = NovelStyle(
      fontSize: 20,
      lineHeight: 1.8,
      paragraphSpacing: 0.5,
      margin: EdgeInsets.all(10),
      textColor: Color(0xFF000000),
      background: Color(0xFFFFFFFF),
      vertical: false,
      cjk: true,
    );
    const sizes = [Size(600, 200), Size(300, 200)];
    final blocks = [ParagraphBlock('天' * 400)];
    final layout = NovelLayout.paginate(blocks, sizes, style);
    expect(layout.pages.length, greaterThan(2));
    for (var i = 0; i < layout.pages.length; i++) {
      final width = style.margin.deflateSize(sizes[i % 2]).width;
      for (final op in layout.pages[i].ops.whereType<TextSliceOp>()) {
        expect(op.painter.width, lessThanOrEqualTo(width + 0.5),
            reason: '第 ${i + 1} 頁的文字比頁面寬');
      }
    }
    layout.dispose();
  });
}
