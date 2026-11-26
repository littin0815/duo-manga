<p align="center">
  <img src="docs/icon-options/b-round-preview.png" width="420" alt="雙屏漫畫" />
</p>

# 雙屏漫畫 Duo Manga

專為 **Retroid Pocket Duo** 等上下雙螢幕掌機設計的漫畫閱讀器。上螢幕看一頁、下螢幕看下一頁，也可以讓一頁放大貫穿上下兩屏。

A comic reader for dual-screen handhelds such as the **Retroid Pocket Duo**: one page on each screen, or one page spanning both.

本專案是 [VeneraX](https://github.com/Kyosee/VeneraX) 的修改版本（VeneraX 本身 fork 自 [Venera](https://github.com/venera-app/venera)），保留原有的漫畫源、收藏、同步、翻譯等功能，另外加上雙螢幕閱讀。

**下載：** 到本倉庫的 [Releases](../../releases) 頁面下載 `DuoManga-<版本>-arm64-v8a.apk`。

---

## 雙屏功能

- **上下各一頁**：上螢幕第 N 頁、下螢幕第 N+1 頁，一次前進一頁。
- **另一個螢幕可以觸控**：點一下另一個螢幕就往那一頁的方向翻，也可以滑動翻頁。
- **App 內旋轉**：不旋轉／順轉 90°／逆轉 90°，系統強制橫屏時也能轉；直向時兩個螢幕左右並排，像翻開的書。
- **跨屏顯示**：橫屏時一頁放大貫穿上下屏，依兩塊面板的實際像素密度對齊（RP Duo：上屏 401 PPI、下屏 356 PPI），轉軸距離可以用公釐微調。
- **類比搖桿**：推搖桿放大 1.5 倍並看推的方向那一區，放開恢復；跨屏模式也能放大。
- **手把按鍵**：預設 A 上一頁、B 下一頁、Start 開關選單，可以在閱讀選單裡重新設定。

在只有一個螢幕的裝置上，App 的行為和 VeneraX 相同。

## 和 VeneraX 的差別（修改說明）

自 2026 年 11 月起修改，主要變更：

- 新增雙螢幕閱讀（`lib/foundation/dual_screen.dart`、`android/.../DualScreen.kt`）及上述各項功能。
- 讀取 Android 手把類比搖桿；關閉用十字鍵時的系統焦點框。
- 改名為「雙屏漫畫」，套件名稱 `com.cyt.duo_manga`，換上新的圖示；Android 上不提供切換桌面圖示。
- 使用者協議、關於頁等文字改為雙屏漫畫，並註明修改版關係。
- 檢查更新改為指向本倉庫的 Releases。
- 移除 VeneraX 的 GitHub Actions 工作流程與 Issue 自動化（依賴原作者的簽章金鑰與設定）。

## 建置

需求：

- Flutter 3.44.3、JDK 17、Android SDK（platform 36）、Android NDK 28.0.13004108
- 簽章設定：`android/key.properties` 與 `android/keystore.jks`（不在倉庫裡，請自己產生）

Windows 上執行：

```powershell
powershell -ExecutionPolicy Bypass -File build.ps1
```

腳本會把原始碼複製到 `%LOCALAPPDATA%\VeneraDuoBuild` 再編譯（Gradle 在中文路徑下會出錯），輸出 `dist\DuoManga-<版本>-arm64-v8a.apk`。若 `%LOCALAPPDATA%\devtools\venera-rhttp` 裡有預先編譯好的 rhttp 函式庫，就不需要安裝 Rust。

## 授權

本專案以 **GNU General Public License v3.0** 授權，詳見 [LICENSE](LICENSE)。修改後再散布時，也必須依 GPL 公開原始碼。

使用前請閱讀 App 內的《雙屏漫畫 使用者協議與免責聲明》。

## 致謝

- [VeneraX](https://github.com/Kyosee/VeneraX)（Kyosee）
- [Venera](https://github.com/venera-app/venera)

Retroid 與 Retroid Pocket 為其所有者的商標。本專案與 Retroid、VeneraX、Venera 的維護者均無關聯。
