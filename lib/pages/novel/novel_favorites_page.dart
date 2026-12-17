import 'package:flutter/material.dart';
import 'package:venera/components/components.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/content_kind.dart';
import 'package:venera/foundation/dual_screen_shelf.dart';
import 'package:venera/novel/novel_manager.dart';
import 'package:venera/novel/novel_models.dart';
import 'package:venera/pages/novel/novel_shelf_page.dart';

/// 小說的「收藏」：網路小說，和漫畫收藏一樣可以用資料夾分類。
/// 「全部」是所有網路小說，加上放進資料夾的書（匯入的也可以放進資料夾）。
class NovelFavoritesPage extends StatefulWidget {
  const NovelFavoritesPage({super.key});

  @override
  State<NovelFavoritesPage> createState() => _NovelFavoritesPageState();
}

class _NovelFavoritesPageState extends State<NovelFavoritesPage> {
  static const _folderKey = 'novelFavoriteFolder';

  /// 選的資料夾；null 是全部。
  String? _folder;
  List<String> _folders = const [];
  List<NovelSeries> _series = const [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    final saved = appdata.implicitData[_folderKey];
    _folder = saved is String ? saved : null;
    NovelManager().addListener(_reload);
    DualScreenShelf.hiddenChanges.addListener(_reload);
    NovelManager().ensureInit().then((_) => _reload());
  }

  @override
  void dispose() {
    NovelManager().removeListener(_reload);
    DualScreenShelf.hiddenChanges.removeListener(_reload);
    super.dispose();
  }

  void _reload() {
    if (!mounted) return;
    setState(() {
      _folders = NovelManager().folderNames;
      // 資料夾被刪掉或改名了就回到全部
      if (_folder != null && !_folders.contains(_folder)) _folder = null;
      _series = NovelManager().favoriteSeries(_folder);
      _loading = false;
    });
  }

  void _select(String? folder) {
    _folder = folder;
    appdata.implicitData[_folderKey] = folder;
    appdata.writeImplicitData();
    _reload();
  }

  Future<void> _newFolder() async {
    final name = await askNovelFolderName(context, title: '新增資料夾');
    if (name == null || !mounted) return;
    if (!NovelManager().createFolder(name)) {
      context.showMessage(message: '已經有「$name」了');
      return;
    }
    _select(name.trim());
  }

  Future<void> _folderMenu(String name) async {
    String? picked;
    await showMenuX(
      context,
      Offset(MediaQuery.sizeOf(context).width / 2 - 121, MediaQuery.sizeOf(context).height / 2),
      [
        MenuEntry(
          icon: Icons.edit_outlined,
          text: '重新命名',
          onClick: () => picked = 'rename',
        ),
        MenuEntry(
          action: MenuAction.remove,
          destructive: true,
          icon: Icons.delete_outline,
          text: '刪除資料夾',
          onClick: () => picked = 'delete',
        ),
      ],
      title: name,
      subtitle: '小說收藏資料夾',
    );
    if (!mounted) return;
    if (picked == 'rename') {
      final to = await askNovelFolderName(context, title: '重新命名', initial: name);
      if (to == null || !mounted) return;
      if (NovelManager().renameFolder(name, to)) {
        if (_folder == name) _select(to.trim());
      } else if (to.trim() != name) {
        context.showMessage(message: '已經有「${to.trim()}」了');
      }
    } else if (picked == 'delete') {
      final ok = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text('刪除資料夾「$name」？'),
          content: const Text('只刪除資料夾，裡面的書不會被刪。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('刪除')),
          ],
        ),
      );
      if (ok == true) NovelManager().deleteFolder(name);
    }
  }

  Widget _chip(String label, bool selected, VoidCallback onTap, {VoidCallback? onLongPress}) {
    final cs = context.colorScheme;
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: GestureDetector(
        onLongPress: onLongPress,
        child: ChoiceChip(
          label: Text(label),
          selected: selected,
          showCheckmark: false,
          selectedColor: cs.primaryContainer,
          onSelected: (_) => onTap(),
        ),
      ),
    );
  }

  void _open(NovelSeries s) {
    if (s.isSingle) {
      openNovel(context, s.books.first);
    } else {
      context.to(() => NovelSeriesPage(seriesId: s.id));
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = context.colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const KindSwitch(),
        actions: [
          IconButton(
            tooltip: '新增資料夾',
            icon: const Icon(Icons.create_new_folder_outlined),
            onPressed: _newFolder,
          ),
        ],
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            height: 48,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              children: [
                _chip('全部', _folder == null, () => _select(null)),
                for (final f in _folders)
                  _chip(f, _folder == f, () => _select(f), onLongPress: () => _folderMenu(f)),
              ],
            ),
          ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _series.isEmpty
                    ? Center(
                        child: Text(
                          _folder == null
                              ? '還沒有收藏的小說\n在「探索」或「搜尋」找到網路小說，加入收藏'
                              : '這個資料夾還沒有書\n長按書本，選「加入資料夾」',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: cs.outline),
                        ),
                      )
                    : GridView.builder(
                        padding: const EdgeInsets.all(16),
                        gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                          maxCrossAxisExtent: 150,
                          mainAxisSpacing: 16,
                          crossAxisSpacing: 14,
                          childAspectRatio: 0.56,
                        ),
                        itemCount: _series.length,
                        itemBuilder: (context, i) {
                          final s = _series[i];
                          final hidden = DualScreenShelf.isNovelHidden(s.id);
                          return Opacity(
                            opacity: hidden ? 0.45 : 1,
                            child: NovelCoverTile(
                              heroTag: 'novel-fav-${s.id}',
                              coverPath: NovelManager().seriesCoverPath(s),
                              title: s.title,
                              subtitle: [
                                if (hidden) '已隱藏',
                                s.isSingle
                                    ? novelProgressText(s.books.first)
                                    : '${s.books.length} 本',
                              ].join(' · '),
                              stacked: !s.isSingle,
                              progress: s.isSingle ? s.books.first.percent : null,
                              autofocus: i == 0,
                              onTap: () => _open(s),
                              onLongPress: () => showSeriesMenu(context, s),
                            ),
                          );
                        },
                      ),
          ),
        ],
      ),
    );
  }
}

/// 問資料夾名稱（新增、重新命名用）。
Future<String?> askNovelFolderName(BuildContext context,
    {required String title, String initial = ''}) async {
  final controller = TextEditingController(text: initial);
  final name = await showDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: TextField(
        controller: controller,
        autofocus: true,
        decoration: const InputDecoration(hintText: '資料夾名稱'),
        onSubmitted: (v) => Navigator.pop(context, v.trim()),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(
          onPressed: () => Navigator.pop(context, controller.text.trim()),
          child: const Text('確定'),
        ),
      ],
    ),
  );
  return name == null || name.isEmpty ? null : name;
}

/// 「加入資料夾」：勾選這套要放在哪些收藏資料夾，也可以順便新增資料夾。
Future<void> pickNovelFolders(BuildContext context, NovelSeries s) async {
  final manager = NovelManager();
  await showDialog<void>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) {
        final folders = manager.folderNames;
        final inside = manager.foldersOf(s.id);
        return AlertDialog(
          title: Text('把「${s.title}」加入資料夾'),
          contentPadding: const EdgeInsets.fromLTRB(0, 12, 0, 0),
          content: SizedBox(
            width: 420,
            child: ListView(
              shrinkWrap: true,
              children: [
                for (var i = 0; i < folders.length; i++)
                  CheckboxListTile(
                    autofocus: i == 0,
                    title: Text(folders[i]),
                    value: inside.contains(folders[i]),
                    onChanged: (v) => setState(
                        () => manager.setInFolder(s.id, folders[i], v == true)),
                  ),
                ListTile(
                  autofocus: folders.isEmpty,
                  leading: const Icon(Icons.create_new_folder_outlined),
                  title: const Text('新增資料夾'),
                  onTap: () async {
                    final name = await askNovelFolderName(context, title: '新增資料夾');
                    if (name == null) return;
                    manager.createFolder(name);
                    setState(() => manager.setInFolder(s.id, name.trim(), true));
                  },
                ),
              ],
            ),
          ),
          actions: [
            FilledButton(onPressed: () => Navigator.pop(context), child: const Text('完成')),
          ],
        );
      },
    ),
  );
}
