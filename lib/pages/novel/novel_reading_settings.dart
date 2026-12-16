import 'package:flutter/material.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/page_turn_speed.dart';
import 'package:venera/novel/novel_text.dart';
import 'package:venera/pages/novel/novel_reader_page.dart' show NovelReaderSettings;

/// 設定頁的「小說閱讀」：全部小說共用的閱讀設定，不用打開小說也能調。
/// 開了「此小說特定設定」的書用它自己的那份，不受這裡影響。
class NovelReadingSettings extends StatefulWidget {
  const NovelReadingSettings({super.key});

  @override
  State<NovelReadingSettings> createState() => _NovelReadingSettingsState();
}

class _NovelReadingSettingsState extends State<NovelReadingSettings> {
  var settings = NovelReaderSettings.load();

  void _change(VoidCallback f) {
    setState(f);
    settings.save();
  }

  Widget _segments<T>(List<(T, String)> options, T value, ValueChanged<T> onChanged) {
    final has = options.any((o) => o.$1 == value);
    return SegmentedButton<T>(
      showSelectedIcon: false,
      emptySelectionAllowed: !has,
      style: const ButtonStyle(visualDensity: VisualDensity.compact),
      segments: [for (final o in options) ButtonSegment(value: o.$1, label: Text(o.$2))],
      selected: has ? {value} : <T>{},
      onSelectionChanged: (s) {
        if (s.isNotEmpty) onChanged(s.first);
      },
    );
  }

  Widget _row(String title, Widget child, {String? subtitle}) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 16,
        runSpacing: 8,
        children: [
          SizedBox(
            width: 120,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: const TextStyle(fontSize: 14)),
                if (subtitle != null)
                  Text(subtitle,
                      style: TextStyle(fontSize: 11, color: context.colorScheme.outline)),
              ],
            ),
          ),
          child,
        ],
      ),
    );
  }

  Widget _header(String text) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 4),
        child: Text(
          text,
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
            color: context.colorScheme.primary,
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final cs = context.colorScheme;
    final continuous = settings.mode.startsWith('continuous');
    final theme = NovelReaderSettings.themes[settings.theme];
    return Scaffold(
      appBar: AppBar(title: const Text('小說閱讀')),
      body: ListView(
        padding: EdgeInsets.only(bottom: context.padding.bottom + 24),
        children: [
          // 預覽：目前的背景、字級、行距
          Container(
            margin: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: theme.$2,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: cs.outlineVariant),
            ),
            child: Text(
              '　　這是預覽文字。調整下面的字級、行距和背景，這裡會跟著變。',
              style: TextStyle(
                color: theme.$3,
                fontSize: settings.fontSize * 0.8,
                height: settings.lineHeight,
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Text(
              '這裡改的是全部小說共用的設定；在閱讀器裡開了「此小說特定設定」的書不受影響。',
              style: TextStyle(fontSize: 12, color: cs.outline),
            ),
          ),
          _header('文字'),
          _row(
            '字級',
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton.outlined(
                  tooltip: '縮小',
                  icon: const Icon(Icons.text_decrease),
                  onPressed: settings.fontSize > 14
                      ? () => _change(() => settings.fontSize -= 2)
                      : null,
                ),
                SizedBox(
                  width: 48,
                  child: Text('${settings.fontSize.round()}',
                      textAlign: TextAlign.center, style: const TextStyle(fontSize: 16)),
                ),
                IconButton.outlined(
                  tooltip: '放大',
                  icon: const Icon(Icons.text_increase),
                  onPressed: settings.fontSize < 44
                      ? () => _change(() => settings.fontSize += 2)
                      : null,
                ),
              ],
            ),
          ),
          _row(
            '行距',
            _segments<double>(
              const [(1.5, '緊'), (1.8, '標準'), (2.1, '寬')],
              settings.lineHeight,
              (v) => _change(() => settings.lineHeight = v),
            ),
          ),
          _row(
            '背景',
            Wrap(
              spacing: 4,
              children: [
                for (var i = 0; i < NovelReaderSettings.themes.length; i++)
                  Tooltip(
                    message: NovelReaderSettings.themes[i].$1,
                    child: InkWell(
                      customBorder: const CircleBorder(),
                      onTap: () => _change(() => settings.theme = i),
                      child: Padding(
                        padding: const EdgeInsets.all(6),
                        child: Container(
                          width: 36,
                          height: 36,
                          decoration: BoxDecoration(
                            color: NovelReaderSettings.themes[i].$2,
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: settings.theme == i ? cs.primary : cs.outlineVariant,
                              width: settings.theme == i ? 3 : 1,
                            ),
                          ),
                          child: Center(
                            child: Text('文',
                                style: TextStyle(
                                    color: NovelReaderSettings.themes[i].$3, fontSize: 14)),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          _row(
            '文字方向',
            _segments<String>(
              const [('auto', '自動'), ('h', '橫排'), ('v', '直排')],
              settings.writing,
              (v) => _change(() => settings.writing = v),
            ),
            subtitle: '自動：中文書直拿直排、橫拿橫排',
          ),
          _row(
            '簡繁',
            _segments<NovelScript>(
              [for (final s in NovelScript.values) (s, s.label)],
              settings.script,
              (v) => _change(() => settings.script = v),
            ),
          ),
          _header('翻頁'),
          _row(
            '閱讀模式',
            _segments<bool>(
              const [(false, '翻頁'), (true, '連續捲動')],
              continuous,
              (v) {
                if (v == continuous) return;
                // 連續捲動的方向閱讀器會跟著文字方向調整
                _change(() => settings.mode = v ? 'continuousTopToBottom' : 'auto');
              },
            ),
          ),
          if (!continuous)
            _row(
              '方向',
              _segments<String>(
                [
                  ('auto', '自動'),
                  for (final k in const [
                    'galleryLeftToRight',
                    'galleryRightToLeft',
                    'galleryTopToBottom',
                  ])
                    (k, NovelReaderSettings.modes[k]!),
                ],
                settings.mode,
                (v) => _change(() => settings.mode = v),
              ),
              subtitle: '自動：橫排左到右、直排右到左',
            ),
          if (!continuous)
            _row(
              '翻頁動畫',
              _segments<String>(
                [for (final e in pageTurnStyles.entries) (e.key, e.value)],
                settings.turnStyle,
                (v) => _change(() => settings.turnStyle = v),
              ),
            ),
          _row(
            '翻頁速度',
            _segments<String>(
              [for (final e in pageTurnSpeeds.entries) (e.key, e.value)],
              appdata.settings['pageTurnSpeed']?.toString() ?? 'normal',
              (v) {
                setState(() => appdata.settings['pageTurnSpeed'] = v);
                appdata.saveData();
              },
            ),
            subtitle: '漫畫和小說共用',
          ),
        ],
      ),
    );
  }
}
