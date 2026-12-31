import 'package:venera/foundation/gallery_layout.dart';

/// 雙屏一次翻兩頁時，哪兩頁放在一起。
///
/// 「頁」是 [GalleryLayout] 的一格（從 1 開始）；兩頁掃在一起的圖切開後，
/// 左右半頁各算一頁。規則：切開的兩個半頁一定同時顯示，前後的單頁不會和
/// 其中半頁配成一組；剩下一張單頁時，另一個螢幕留空。
/// 沒有切開的圖時，和原本「前後各翻兩頁」完全一樣。
class DualPagePairing {
  const DualPagePairing(
    this.layout, {
    required this.mainFirst,
    required this.totalPages,
  });

  final GalleryLayout layout;

  /// 主畫面放一組裡較前面的那一頁。
  final bool mainFirst;

  /// 含章末評論頁。
  final int totalPages;

  bool _isFirst(int page) => layout.halfOf(page) == GalleryHalf.first;

  bool _isSecond(int page) => layout.halfOf(page) == GalleryHalf.second;

  /// 主畫面能不能放 [page]；半頁放錯邊時移到同一張圖的另外半頁。
  int align(int page) {
    if (mainFirst && _isSecond(page)) return page - 1;
    if (!mainFirst && _isFirst(page)) return page + 1;
    return page;
  }

  /// 主畫面是 [page] 時另一個螢幕的頁；null 是留空。
  /// [lone]：這一頁是翻頁時單獨留下的（見 [next]、[previous]）。
  int? companion(int page, {bool lone = false}) {
    if (lone) return null;
    if (page > layout.screenCount) return null; // 評論頁
    final other = mainFirst ? page + 1 : page - 1;
    if (other < 1 || other > layout.screenCount) return null;
    if (mainFirst ? _isFirst(other) : _isSecond(other)) return null;
    return other;
  }

  /// 往後翻要到的主畫面頁；null 是沒有下一組。
  ({int page, bool lone})? next(int page, {bool lone = false}) {
    // 這一組較後面那一頁的下一頁
    final other = companion(page, lone: lone) ?? page;
    final start = (other > page ? other : page) + 1;
    if (start > totalPages) return null;
    if (_isFirst(start)) {
      return (page: mainFirst ? start : start + 1, lone: false);
    }
    if (_isFirst(start + 1)) return (page: start, lone: true);
    // 主畫面放後一頁、只剩一張圖：主畫面放它，另一個螢幕是看過的前一頁。
    // 評論頁自己一組。
    if (mainFirst || start + 1 > layout.screenCount) {
      return (page: start, lone: false);
    }
    return (page: start + 1, lone: false);
  }

  /// 往前翻要到的主畫面頁；null 是沒有上一組。
  ({int page, bool lone})? previous(int page, {bool lone = false}) {
    final other = companion(page, lone: lone) ?? page;
    final end = (other < page ? other : page) - 1;
    if (end < 1) return null;
    if (_isSecond(end)) return (page: mainFirst ? end - 1 : end, lone: false);
    if (_isSecond(end - 1)) return (page: end, lone: true);
    if (!mainFirst || end == 1) return (page: end, lone: false);
    return (page: end - 1, lone: false);
  }

  /// 圖片解碼後才知道要切開，頁碼重排（[before] → 這個版面）之後該停在哪裡。
  /// [page]、[other] 是重排前主畫面和另一個螢幕的頁，[kept] 是主畫面那張圖
  /// 重排後的頁碼。先翻到的那張圖一定留著，才不會跳過它；[backward] 是往前
  /// 翻過來的，先翻到的是較後面那一頁。不是翻過來的（[turned] 為 false：剛打開
  /// 或跳頁），要看的是主畫面那一頁，就留著它。
  ({int page, bool lone}) afterRegroup(
    GalleryLayout before, {
    required int page,
    required int? other,
    required int kept,
    bool lone = false,
    bool backward = false,
    bool turned = true,
  }) {
    if (other == null) return (page: align(kept), lone: lone && _single(kept));
    final (near, far) = !turned || mainFirst != backward
        ? (page, other)
        : (other, page);
    final nearImage = before.imagesOf(near).$1;
    final farImage = before.imagesOf(far).$1;
    bool newlyCut(int oldPage, int image) =>
        before.halfOf(oldPage) == null &&
        layout.halfOf(layout.screenOf(image)) != null;
    if (newlyCut(near, nearImage)) {
      return (page: align(layout.screenOf(nearImage)), lone: false);
    }
    if (newlyCut(far, farImage)) {
      return (page: layout.screenOf(nearImage), lone: true);
    }
    return (page: align(kept), lone: false);
  }

  bool _single(int page) => layout.halfOf(page) == null;
}
