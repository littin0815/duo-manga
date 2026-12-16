import 'package:flutter/material.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/content_kind.dart';
import 'package:venera/pages/comic_source_page.dart';
import 'package:venera/pages/novel/novel_source_page.dart';

/// 打開書源管理：照目前的「漫畫／小說」打開漫畫源或小說源。
Future<void> openSourcePage(BuildContext context) {
  return context.to(() => ContentKind.novel.value
      ? const NovelSourcePage()
      : const ComicSourcePage());
}

/// 書源頁最上面的「漫畫／小說」切換：換成另一種的書源頁（不多疊一頁）。
class SourceKindSwitch extends StatelessWidget {
  const SourceKindSwitch({super.key, required this.novel});

  /// 這一頁是小說源頁。
  final bool novel;

  @override
  Widget build(BuildContext context) {
    // 靠左、不撐滿（漫畫源頁的標題列會把它拉滿整行）
    return Align(
      alignment: Alignment.centerLeft,
      child: KindSwitch(
        page: novel,
        onChanged: (toNovel) {
          if (toNovel == novel) return;
          context.toReplacement(() =>
              toNovel ? const NovelSourcePage() : const ComicSourcePage());
        },
      ),
    );
  }
}
