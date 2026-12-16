import 'package:flutter/material.dart';
import 'package:venera/foundation/appdata.dart';

/// 全 App 共用的「漫畫／小說」模式：探索、搜尋、本機在一處切換，其他地方跟著切。
/// 兩種模式各有一個圖標顏色（底色不變）。
class ContentKind {
  ContentKind._();

  static const _key = 'contentKindNovel';

  /// true 是小說模式。第一次用時沿用舊的「本機頁切到小說」設定。
  static final ValueNotifier<bool> novel = ValueNotifier<bool>(
    (appdata.settings[_key] ?? appdata.settings['localPageNovel']) == true,
  );

  static void set(bool value) {
    if (novel.value == value) return;
    novel.value = value;
    appdata.settings[_key] = value;
    appdata.saveData();
  }

  /// 漫畫的圖標顏色（珊瑚橘，和下方螢幕書架的強調色一致）。
  static const comicColor = Color(0xFFFF8A65);

  /// 目前模式的圖標顏色；小說用 App 的主題色。
  static Color iconColor(ColorScheme scheme, {bool? isNovel}) =>
      (isNovel ?? novel.value) ? scheme.primary : comicColor;
}

/// 「漫畫／小說」切換鈕：每個地方都用這一個，長相、位置習慣都一樣。
class KindSwitch extends StatelessWidget {
  const KindSwitch({super.key, this.page, this.onChanged});

  /// 這一頁本身是哪一種（書源頁這種只放一種的頁面用）；null 是跟著全 App 的切換。
  final bool? page;

  /// 切換後要做的事（例如換成另一種的書源頁）。
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ValueListenableBuilder<bool>(
      valueListenable: ContentKind.novel,
      builder: (context, novel, _) => SegmentedButton<bool>(
        showSelectedIcon: false,
        style: const ButtonStyle(visualDensity: VisualDensity.compact),
        segments: [
          ButtonSegment(
            value: false,
            icon: const Icon(Icons.collections_bookmark_outlined,
                color: ContentKind.comicColor),
            label: const Text('漫畫'),
          ),
          ButtonSegment(
            value: true,
            icon: Icon(Icons.menu_book_outlined,
                color: ContentKind.iconColor(scheme, isNovel: true)),
            label: const Text('小說'),
          ),
        ],
        selected: {page ?? novel},
        onSelectionChanged: (s) {
          ContentKind.set(s.first);
          onChanged?.call(s.first);
        },
      ),
    );
  }
}
