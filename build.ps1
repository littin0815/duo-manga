# 建置 VeneraX 雙屏版 APK，輸出到 dist\
#   powershell -ExecutionPolicy Bypass -File build.ps1            （正式版，arm64）
#   powershell -ExecutionPolicy Bypass -File build.ps1 -Debug     （測試版）
#
# 專案放在含中文、又會被 OneDrive 同步的資料夾：Gradle 在中文路徑下會出錯，
# build\ 也有好幾 GB，不該被同步。所以先把原始碼鏡像到 %LOCALAPPDATA%\VeneraDuoBuild\src
# 再編譯，最後只把 APK 複製回來。
#   powershell -ExecutionPolicy Bypass -File build.ps1 -Demo      （演示版：另一個 applicationId，可與正式版並存、資料從零開始）
param([switch]$Debug, [switch]$Demo)
$ErrorActionPreference = 'Stop'
$env:DUO_DEMO = if ($Demo) { '1' } else { '' }

$tools = if ($env:DUO_DEVTOOLS) { $env:DUO_DEVTOOLS } else { "$env:LOCALAPPDATA\devtools" }
$work = if ($env:DUO_BUILD_DIR) { $env:DUO_BUILD_DIR } else { "$env:LOCALAPPDATA\VeneraDuoBuild" }
$src = "$work\src"

$jdk = Get-ChildItem "$tools\jdk-x" -Directory -ErrorAction SilentlyContinue | Select-Object -First 1
if ($jdk) { $env:JAVA_HOME = $jdk.FullName }
if (-not $env:JAVA_HOME) { throw "找不到 JDK 17（$tools\jdk-x 或 JAVA_HOME）" }
$flutter = "$tools\flutter\bin\flutter.bat"
if (-not (Test-Path $flutter)) { throw "找不到 Flutter：$flutter" }
$sdk = if ($env:ANDROID_HOME) { $env:ANDROID_HOME } else { "$env:LOCALAPPDATA\Android\Sdk" }
if (-not (Test-Path $sdk)) { throw "找不到 Android SDK：$sdk" }
$env:ANDROID_HOME = $sdk
$mingit = "$tools\mingit\cmd"
$env:Path = "$env:JAVA_HOME\bin;$tools\flutter\bin;$mingit;$env:Path"
# 有些 git 相依套件的路徑超過 Windows 260 字元限制；只對這次建置打開長路徑
$env:GIT_CONFIG_COUNT = '1'
$env:GIT_CONFIG_KEY_0 = 'core.longpaths'
$env:GIT_CONFIG_VALUE_0 = 'true'

# 預先編好的 rhttp（Rust）函式庫，省掉安裝 Rust；只用在正式版
$rhttp = "$tools\venerax-rhttp"
if (Test-Path "$rhttp\28.0.13004108-api24\arm64-v8a\librhttp.so") { $env:VENERAX_ANDROID_RHTTP = $rhttp }

# 鏡像原始碼（不含 build 產物）；/MIR 會刪掉目的地多出來的檔案，所以 build 等資料夾要排除
New-Item -ItemType Directory -Force $src | Out-Null
robocopy $PSScriptRoot $src /MIR /NFL /NDL /NJH /NJS /NP /R:2 /W:1 `
  /XD "$PSScriptRoot\build" "$PSScriptRoot\.dart_tool" "$PSScriptRoot\dist" "$PSScriptRoot\.git" `
      "$PSScriptRoot\android\.gradle" "$PSScriptRoot\android\app\.cxx" `
      build .dart_tool .gradle dist .git .cxx ephemeral | Out-Null
if ($LASTEXITCODE -ge 8) { throw "robocopy 失敗（$LASTEXITCODE）" }
[IO.File]::WriteAllText("$src\android\local.properties",
  "sdk.dir=$($sdk -replace '\\','\\')`nflutter.sdk=$("$tools\flutter" -replace '\\','\\')`n")

Push-Location $src
try {
  & $flutter pub get
  if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
  if ($Debug) {
    & $flutter build apk --debug --target-platform android-arm64
  } else {
    & $flutter build apk --release --target-platform android-arm64 --split-per-abi
  }
  if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
} finally { Pop-Location }

New-Item -ItemType Directory -Force "$PSScriptRoot\dist" | Out-Null
$outDir = if ($Debug) { "$src\build\app\outputs\flutter-apk" } else { "$src\build\app\outputs\flutter-apk" }
$apk = Get-ChildItem $outDir -Filter *.apk | Where-Object { $_.Name -match ($(if ($Debug) { 'debug' } else { 'arm64' })) } |
  Sort-Object LastWriteTime -Descending | Select-Object -First 1
if (-not $apk) { throw "找不到輸出的 APK（$outDir）" }
# 檔名要以 -arm64-v8a.apk 結尾：App 內的檢查更新靠這個在 Release 裡找到對應的 APK
$ver = ([regex]::Match([IO.File]::ReadAllText("$PSScriptRoot\pubspec.yaml"), '(?m)^version:\s*([0-9.]+)')).Groups[1].Value
$name = if ($Debug) { "DuoManga-$ver-debug.apk" } elseif ($Demo) { "DuoManga-$ver-demo.apk" } else { "DuoManga-$ver-arm64-v8a.apk" }
Copy-Item $apk.FullName "$PSScriptRoot\dist\$name" -Force
Write-Host "APK: $PSScriptRoot\dist\$name"
