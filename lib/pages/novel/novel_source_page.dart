import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:venera/components/components.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/novel/source/book_source.dart';
import 'package:venera/novel/source/novel_source_manager.dart';
import 'package:venera/utils/io.dart';
import 'package:venera/pages/source_kind_switch.dart';

/// 小說書源管理：匯入閱讀（Legado）格式的書源，開關、刪除。
class NovelSourcePage extends StatefulWidget {
  const NovelSourcePage({super.key});

  @override
  State<NovelSourcePage> createState() => _NovelSourcePageState();
}

class _NovelSourcePageState extends State<NovelSourcePage> {
  final _filter = TextEditingController();
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    NovelSourceManager().addListener(_reload);
    NovelSourceManager().ensureLoaded().then((_) => _reload());
  }

  @override
  void dispose() {
    NovelSourceManager().removeListener(_reload);
    _filter.dispose();
    super.dispose();
  }

  void _reload() {
    if (mounted) setState(() => _loading = false);
  }

  List<BookSource> get _shown {
    final q = _filter.text.trim().toLowerCase();
    var all = NovelSourceManager().sources;
    if (_onlyBad) all = [for (final s in all) if (_badReason(s) != null) s];
    if (q.isEmpty) return all;
    return [
      for (final s in all)
        if (s.name.toLowerCase().contains(q) ||
            s.group.toLowerCase().contains(q) ||
            s.url.toLowerCase().contains(q) ||
            // 也可以用上次檢查的原因篩（例如「JS」）
            (_badReason(s)?.toLowerCase().contains(q) ?? false))
          s,
    ];
  }

  static String _typeLabel(BookSource s) => switch (s.type) {
        0 => '小說',
        1 => '聽書',
        2 => '漫畫',
        3 => '檔案',
        _ => '影片',
      };

  Future<void> _import() async {
    final how = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(title: Text('匯入書源（閱讀 / Legado 格式）')),
            const Divider(height: 1),
            ListTile(
              autofocus: true,
              leading: const Icon(Icons.link),
              title: const Text('從網址匯入'),
              subtitle: const Text('書源訂閱網址或 .json 檔的網址'),
              onTap: () => Navigator.pop(context, 'url'),
            ),
            ListTile(
              leading: const Icon(Icons.file_open_outlined),
              title: const Text('從檔案匯入'),
              onTap: () => Navigator.pop(context, 'file'),
            ),
            ListTile(
              leading: const Icon(Icons.content_paste),
              title: const Text('從剪貼簿匯入'),
              onTap: () => Navigator.pop(context, 'clip'),
            ),
          ],
        ),
      ),
    );
    if (how == null || !mounted) return;
    String? text;
    String? url;
    if (how == 'url') {
      url = await _askUrl();
      if (url == null || url.isEmpty) return;
    } else if (how == 'file') {
      final f = await selectFile(ext: ['json', 'txt']);
      if (f == null) return;
      text = await File(f.path).readAsString();
    } else {
      text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
      if (text == null || text.trim().isEmpty) {
        if (mounted) context.showMessage(message: '剪貼簿是空的');
        return;
      }
    }
    if (!mounted) return;
    final dialog = showLoadingDialog(context, barrierDismissible: false, allowCancel: false, message: '匯入中…');
    try {
      final r = url != null
          ? await NovelSourceManager().importUrl(url)
          : await NovelSourceManager().importText(text!);
      dialog.close();
      final parts = [
        '新增 ${r.added} 個',
        if (r.updated > 0) '更新 ${r.updated} 個',
        if (r.nonText > 0) '其中 ${r.nonText} 個不是小說書源，不會用來搜尋',
      ];
      App.rootContext.showMessage(message: parts.join('，'));
    } catch (e) {
      dialog.close();
      App.rootContext.showMessage(message: '匯入失敗：$e');
    }
  }

  Future<String?> _askUrl() {
    final c = TextEditingController();
    return showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('書源網址'),
        content: TextField(
          controller: c,
          autofocus: true,
          keyboardType: TextInputType.url,
          decoration: const InputDecoration(hintText: 'https://…'),
          onSubmitted: (v) => Navigator.pop(context, v.trim()),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(context, c.text.trim()), child: const Text('匯入')),
        ],
      ),
    );
  }

  /// 一個書源能不能用：搜尋 → 書籍資訊 → 目錄都要成功。
  /// 回傳 (null, _) 是可以用，否則是 (原因, 詳細錯誤)。
  static Future<(String?, String)> _checkOne(BookSource s) async {
    if (!s.isText) return ('不是小說書源', '');
    if (!s.canSearch) return ('沒有搜尋網址', '');
    final rule = s.ruleSearch;
    final kw = (rule['checkKeyWord']?.toString().trim().isNotEmpty ?? false)
        ? rule['checkKeyWord'].toString().trim()
        : '我的';
    var stage = '搜尋';
    try {
      final wb = NovelSourceManager().webBook(s);
      final list = await wb.search(kw).timeout(const Duration(seconds: 20));
      if (list.isEmpty) return ('搜尋沒有結果', kw);
      stage = '書籍資訊';
      final info = await wb.info(list.first).timeout(const Duration(seconds: 20));
      stage = '目錄';
      final toc = await wb.toc(info).timeout(const Duration(seconds: 30));
      if (!toc.any((c) => !c.isVolume)) return ('目錄是空的', info.tocUrl);
      return (null, '');
    } on TimeoutException {
      return ('網站沒有回應', stage);
    } catch (e) {
      final m = '$stage: $e';
      if (m.contains('WebView')) return ('需要 WebView', m);
      if (m.contains('SocketException') || m.contains('HandshakeException') || m.contains('timed out')) {
        return ('網站連不上', m);
      }
      if (m.contains('回應錯誤')) return ('網站回應錯誤', m);
      if (m.contains('JS')) return ('JS 錯誤', m);
      return ('其他錯誤', m);
    }
  }

  /// 只看上次檢查不能用的。
  bool _onlyBad = false;

  static String? _badReason(BookSource s) {
    final c = s.raw['duoCheck'];
    return c is Map && c['ok'] == false ? c['reason']?.toString() : null;
  }

  /// 把檢查結果寫進掌機的 App 外部資料夾，方便用電腦看詳細錯誤。
  static Future<void> _writeReport(List<BookSource> list) async {
    final dir = App.externalStoragePath ?? App.dataPath;
    final buf = StringBuffer();
    for (final s in list) {
      final c = s.raw['duoCheck'];
      if (c is! Map) continue;
      buf.writeln([s.name, c['ok'] == true ? 'OK' : c['reason'], c['detail'] ?? ''].join('\t'));
    }
    try {
      await File(FilePath.join(dir, 'novel_source_check.txt')).writeAsString(buf.toString());
    } catch (_) {}
  }

  /// 檢查目前列表（有篩選就只檢查篩選出來的），把不能用的停用或刪除。
  Future<void> _check() async {
    final list = _shown;
    if (list.isEmpty) return;
    var cancelled = false;
    var done = 0;
    final bad = <BookSource, String>{};
    // 之前檢查不能用（多半被停用了）、這次可以用的：自動重新啟用
    final revived = <BookSource>[];
    final dialog = showLoadingDialog(
      context,
      barrierDismissible: false,
      withProgress: true,
      message: '檢查書源 0 / ${list.length}',
      cancelButtonText: '停止',
      onCancel: () => cancelled = true,
    );
    var next = 0;
    Future<void> worker() async {
      while (!cancelled && next < list.length) {
        final s = list[next++];
        await Future<void>.delayed(const Duration(milliseconds: 16));
        final (reason, detail) = await _checkOne(s);
        if (reason != null) {
          bad[s] = reason;
        } else if (_badReason(s) != null && !s.enabled) {
          revived.add(s);
        }
        s.raw['duoCheck'] = {
          'ok': reason == null,
          if (reason != null) 'reason': reason,
          if (detail.isNotEmpty) 'detail': detail.length > 300 ? detail.substring(0, 300) : detail,
          'time': DateTime.now().millisecondsSinceEpoch,
        };
        done++;
        if (!cancelled && !dialog.closed) {
          dialog.setProgress(done / list.length);
          dialog.setMessage('檢查書源 $done / ${list.length}（不能用 ${bad.length}）');
        }
      }
    }

    await Future.wait([for (var i = 0; i < 8; i++) worker()]);
    dialog.close();
    // 結果先存起來：就算下面的對話框沒出現，也能用「只看不能用的」再處理
    if (revived.isNotEmpty) await NovelSourceManager().setEnabled(revived, true);
    await NovelSourceManager().saveChecks();
    await _writeReport(list);
    if (!mounted) return;
    setState(() {});
    final revivedText = revived.isEmpty ? '' : '之前不能用、現在可以用的 ${revived.length} 個已經重新啟用。\n\n';
    if (bad.isEmpty) {
      context.showMessage(message: '檢查了 $done 個，全部都能用。$revivedText'.trim());
      return;
    }
    final reasons = <String, int>{};
    for (final r in bad.values) {
      reasons[r] = (reasons[r] ?? 0) + 1;
    }
    final summary = (reasons.entries.toList()..sort((a, b) => b.value.compareTo(a.value)))
        .map((e) => '${e.key}：${e.value} 個')
        .join('\n');
    final action = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: Text('${cancelled ? '已停止。' : ''}檢查了 $done 個，${bad.length} 個不能用'),
        content: SingleChildScrollView(
          child: Text('$summary\n\n能用的有 ${done - bad.length} 個。$revivedText'
              '網站一時連不上的書源，之後可能又會恢復。'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('不處理')),
          TextButton(onPressed: () => Navigator.pop(context, 'off'), child: const Text('停用不能用的')),
          FilledButton(onPressed: () => Navigator.pop(context, 'delete'), child: const Text('刪除不能用的')),
        ],
      ),
    );
    if (action == 'off') {
      await NovelSourceManager().setEnabled(bad.keys, false);
      if (mounted) context.showMessage(message: '已停用 ${bad.length} 個');
    } else if (action == 'delete') {
      await NovelSourceManager().remove(bad.keys);
      if (mounted) context.showMessage(message: '已刪除 ${bad.length} 個');
    }
  }

  Future<void> _menu(String action) async {
    if (action == 'check') return _check();
    final list = _shown;
    if (list.isEmpty) return;
    final filtered = _filter.text.trim().isNotEmpty || _onlyBad;
    switch (action) {
      case 'on':
        await NovelSourceManager().setEnabled(list, true);
      case 'off':
        await NovelSourceManager().setEnabled(list, false);
      case 'delete':
        final ok = await _confirm(
          filtered ? '刪除篩選出來的 ${list.length} 個書源？' : '刪除全部 ${list.length} 個書源？',
          '已經加入書架的網路小說會讀不到還沒下載的章節。',
        );
        if (ok) await NovelSourceManager().remove(list);
      case 'export':
        // 閱讀（Legado）的書源格式：JSON 陣列。拿掉這個 App 自己加的檢查紀錄。
        final data = [
          for (final s in list) {for (final e in s.raw.entries) if (e.key != 'duoCheck') e.key: e.value},
        ];
        final text = const JsonEncoder.withIndent('  ').convert(data);
        final ok = await saveFile(
          data: Uint8List.fromList(utf8.encode(text)),
          filename: '小說書源_${list.length}個.json',
        );
        if (ok && mounted) context.showMessage(message: '已匯出 ${list.length} 個書源');
    }
  }

  Future<bool> _confirm(String title, String content) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(content),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('刪除')),
        ],
      ),
    );
    return ok == true;
  }

  @override
  Widget build(BuildContext context) {
    final all = NovelSourceManager().sources;
    final shown = _shown;
    final searchable = NovelSourceManager().searchable.length;
    final filtered = _filter.text.trim().isNotEmpty || _onlyBad;
    final badCount = all.where((s) => _badReason(s) != null).length;
    return Scaffold(
      appBar: AppBar(
        // 和漫畫源合在一起管理：最上面切換漫畫／小說
        title: const SourceKindSwitch(novel: true),
        actions: [
          IconButton(
            tooltip: '匯入書源',
            icon: const Icon(Icons.add),
            onPressed: _import,
          ),
          PopupMenuButton<String>(
            tooltip: '更多',
            onSelected: _menu,
            itemBuilder: (context) => [
              PopupMenuItem(value: 'check', child: Text(filtered ? '檢查篩選出來的（篩掉不能用的）' : '檢查全部（篩掉不能用的）')),
              PopupMenuItem(value: 'on', child: Text(filtered ? '啟用篩選出來的' : '全部啟用')),
              PopupMenuItem(value: 'off', child: Text(filtered ? '停用篩選出來的' : '全部停用')),
              PopupMenuItem(value: 'delete', child: Text(filtered ? '刪除篩選出來的' : '全部刪除')),
              PopupMenuItem(value: 'export', child: Text(filtered ? '匯出篩選出來的' : '匯出全部')),
            ],
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : all.isEmpty
              ? _empty(context)
              : Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                      child: TextField(
                        controller: _filter,
                        onChanged: (_) => setState(() {}),
                        decoration: InputDecoration(
                          isDense: true,
                          prefixIcon: const Icon(Icons.filter_list),
                          hintText: '篩選名稱、分組',
                          helperText: '共 ${all.length} 個，可以搜尋小說的 $searchable 個'
                              '${filtered ? '，篩選出 ${shown.length} 個' : ''}',
                        ),
                      ),
                    ),
                    if (badCount > 0 || _onlyBad)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: FilterChip(
                            label: Text('只看上次檢查不能用的（$badCount）'),
                            selected: _onlyBad,
                            onSelected: (v) => setState(() => _onlyBad = v),
                          ),
                        ),
                      ),
                    Expanded(
                      child: ListView.builder(
                        itemCount: shown.length,
                        itemBuilder: (context, i) {
                          final s = shown[i];
                          return SwitchListTile(
                            dense: true,
                            value: s.enabled,
                            onChanged: (v) => NovelSourceManager().setEnabled([s], v),
                            title: Text(s.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                            subtitle: Text(
                              [
                                _typeLabel(s),
                                if (s.group.isNotEmpty) s.group,
                                if (s.isText && !s.canSearch) '沒有搜尋網址',
                                if (_badReason(s) != null) '⚠ ${_badReason(s)}',
                              ].join(' · '),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            secondary: IconButton(
                              tooltip: '刪除',
                              icon: const Icon(Icons.delete_outline),
                              onPressed: () async {
                                if (await _confirm('刪除「${s.name}」？', '已經加入書架的網路小說會讀不到還沒下載的章節。')) {
                                  await NovelSourceManager().remove([s]);
                                }
                              },
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                ),
    );
  }

  Widget _empty(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.travel_explore, size: 56, color: context.colorScheme.outline),
            const SizedBox(height: 12),
            const Text('還沒有書源'),
            const SizedBox(height: 4),
            Text(
              '支援「閱讀」（Legado）的書源格式。App 不內建任何書源，請自行匯入。',
              textAlign: TextAlign.center,
              style: TextStyle(color: context.colorScheme.outline, fontSize: 13),
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              autofocus: true,
              onPressed: _import,
              icon: const Icon(Icons.add),
              label: const Text('匯入書源'),
            ),
          ],
        ),
      ),
    );
  }
}
