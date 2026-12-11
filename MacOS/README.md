# LEO 媒體終端 · macOS

SwiftUI 主視窗、WebKit 播放工作階段及本機下載引擎位於此目錄。建置、安裝與操作說明見[專案首頁](../README.md)及[繁體中文操作手冊](../README.zh-Hant.md)。

在專案根目錄可執行下列檢查。

```sh
swift build --package-path MacOS -c release
python3 -B MacOS/Tests/test_video_date_quality.py
```

`Tools/install-local.sh` 安裝此 Mac 使用的版本。`Tools/build-app.sh` 建立包含 Intel 與 Apple Silicon 可執行檔的 App。`Tools/make-dmg.sh` 和 `Tools/publish-release.sh` 用於另行封裝與發佈正式版本。
