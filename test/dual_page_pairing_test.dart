import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/dual_page_pairing.dart';
import 'package:venera/foundation/gallery_layout.dart';

GalleryLayout _layout(int n, Set<int> wide) => GalleryLayout(
  imageCount: n,
  imagesPerScreen: 1,
  splitWide: true,
  wide: wide,
);

/// 一組實際看到的頁，由前到後。
List<int> _shown(DualPagePairing p, int page, bool lone) =>
    [page, ?p.companion(page, lone: lone)]..sort();

Iterable<Set<int>> _subsets(int n) sync* {
  for (var bits = 0; bits < 1 << n; bits++) {
    yield {for (var i = 0; i < n; i++) if (bits >> i & 1 == 1) i};
  }
}

void main() {
  test('沒有切開的圖時和原本一次兩頁相同', () {
    for (var n = 1; n <= 9; n++) {
      for (final mainFirst in [true, false]) {
        final p = DualPagePairing(
          _layout(n, {}),
          mainFirst: mainFirst,
          totalPages: n,
        );
        bool ok(int page) => page >= 1 && page <= n;
        for (var page = 1; page <= n; page++) {
          final oldNext = ok(page + 2)
              ? page + 2
              : (!mainFirst && ok(page + 1) ? page + 1 : null);
          final oldPrevious = ok(page - 2)
              ? page - 2
              : (mainFirst && ok(page - 1) ? page - 1 : null);
          final label = 'n=$n page=$page mainFirst=$mainFirst';
          expect(p.next(page)?.page, oldNext, reason: label);
          expect(p.previous(page)?.page, oldPrevious, reason: label);
          expect(p.next(page)?.lone ?? false, isFalse);
          expect(p.previous(page)?.lone ?? false, isFalse);
          final other = mainFirst ? page + 1 : page - 1;
          expect(p.companion(page), ok(other) ? other : null);
          expect(p.align(page), page);
        }
      }
    }
  });

  test('任何寬圖排列：往後、往前翻都不漏頁，兩個半頁一定同時出現', () {
    for (var n = 1; n <= 7; n++) {
      for (final wide in _subsets(n)) {
        final layout = _layout(n, wide);
        final count = layout.screenCount;
        for (final (mainFirst, comments) in [
          (true, false),
          (false, false),
          (true, true),
          (false, true),
        ]) {
          final total = comments ? count + 1 : count; // 章末評論頁
          final p = DualPagePairing(
            layout,
            mainFirst: mainFirst,
            totalPages: total,
          );
          final label =
              'n=$n wide=$wide mainFirst=$mainFirst comments=$comments';
          void check(List<int> shown) {
            for (final page in shown) {
              final half = layout.halfOf(page);
              if (half == null) continue;
              expect(shown, [
                half == GalleryHalf.first ? page : page - 1,
                half == GalleryHalf.first ? page + 1 : page,
              ], reason: label);
            }
          }

          // 從任何一頁開始（使用者可能偏移過配對）
          for (var from = 1; from <= count; from++) {
            var page = p.align(from);
            var lone = false;
            var shown = _shown(p, page, lone);
            check(shown);
            for (var steps = 0; ; steps++) {
              expect(steps, lessThan(total + 2), reason: label);
              final to = p.next(page, lone: lone);
              if (to == null) break;
              final now = _shown(p, to.page, to.lone);
              check(now);
              expect(now.last, greaterThan(shown.last), reason: label);
              expect(now.first, lessThanOrEqualTo(shown.last + 1));
              expect(p.align(to.page), to.page, reason: label);
              (page, lone, shown) = (to.page, to.lone, now);
            }
            expect(shown.last, total, reason: '$label from=$from 沒翻到最後');
            for (var steps = 0; ; steps++) {
              expect(steps, lessThan(total + 2), reason: label);
              final to = p.previous(page, lone: lone);
              if (to == null) break;
              final now = _shown(p, to.page, to.lone);
              check(now);
              expect(now.first, lessThan(shown.first), reason: label);
              expect(now.last, greaterThanOrEqualTo(shown.first - 1));
              (page, lone, shown) = (to.page, to.lone, now);
            }
            expect(shown.first, 1, reason: '$label from=$from 沒翻回第一頁');
          }
        }
      }
    }
  });

  test('翻過去才發現是寬圖：先翻到的那張一定留在畫面上', () {
    const n = 7;
    for (final wide in _subsets(n)) {
      for (final mainFirst in [true, false]) {
        for (final backward in [true, false]) {
          final before = _layout(n, {});
          final old = DualPagePairing(
            before,
            mainFirst: mainFirst,
            totalPages: n,
          );
          for (var page = 1; page <= n; page++) {
            final other = old.companion(page);
            final after = before.regroupedAround(page, wide);
            final p = DualPagePairing(
              after,
              mainFirst: mainFirst,
              totalPages: after.screenCount,
            );
            final to = p.afterRegroup(
              before,
              page: page,
              other: other,
              kept: after.screenMatching(before, page, backward: backward),
              backward: backward,
            );
            final images = {
              for (final s in _shown(p, to.page, to.lone)) after.imagesOf(s).$1,
            };
            final old2 = [page, ?other]..sort();
            final near = (backward ? old2.last : old2.first) - 1;
            expect(
              images,
              contains(near),
              reason: 'wide=$wide page=$page mainFirst=$mainFirst '
                  'backward=$backward',
            );
            expect(p.align(to.page), to.page);

            // 剛打開或跳頁：主畫面那張圖一定留著
            final opened = p.afterRegroup(
              before,
              page: page,
              other: other,
              kept: after.screenMatching(before, page, backward: backward),
              backward: backward,
              turned: false,
            );
            expect(
              _shown(p, opened.page, opened.lone).map(
                (s) => after.imagesOf(s).$1,
              ),
              contains(page - 1),
            );
          }
        }
      }
    }
  });
}
