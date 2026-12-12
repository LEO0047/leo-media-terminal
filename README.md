# MEDIA TERMINAL

[![macOS CI](https://github.com/LEO0047/leo-media-terminal/actions/workflows/ci.yml/badge.svg)](https://github.com/LEO0047/leo-media-terminal/actions/workflows/ci.yml) [![Release](https://img.shields.io/github/v/release/LEO0047/leo-media-terminal)](https://github.com/LEO0047/leo-media-terminal/releases/latest) [![MIT](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

一個給 macOS 的本機影片下載器。用 SwiftUI 視窗管理影片、播放清單與錄製工作，也可以讓 Agent 在背景操作同一份 App。網頁擴充功能可把目前分頁選定的媒體送到下載佇列。

![MEDIA TERMINAL 擷取頁，使用虛構的海岸拍攝素材](docs/terminal.png)

## 安裝

需要 macOS 14 或更新版本、Swift 5.9 以上的 Xcode 命令列工具，以及 Homebrew。公開版本提供原始碼安裝。執行以下指令會在這台 Mac 建置 App、建立獨立 Python 環境，並設定 Chrome 本機接收程式。

```sh
brew install python ffmpeg
git clone --branch v0.6.2 --depth 1 https://github.com/LEO0047/leo-media-terminal.git
cd leo-media-terminal
bash MacOS/Tools/install-local.sh
open "$HOME/Applications/本機影片下載器.app"
```

第一次開啟時，到「設定」選擇自己的下載資料夾。此版本沿用原先的外接磁碟預設值 `/Volumes/Transcend/下載`。可在同一頁調整同時下載數、每筆連線數與介面字級。下載 Agent 的命令列工具另外需要 `brew install yt-dlp aria2`。[版本下載](https://github.com/LEO0047/leo-media-terminal/releases/latest) · [完整操作手冊](README.zh-Hant.md)

## 使用方式

| 想做的事 | 入口 |
| --- | --- |
| 下載影片、直接檔案或 HLS 串流 | 在「擷取」貼上來源網址，讀取後選畫質與格式。 |
| 匯入多個網址 | 按 ⌘O 開啟 TXT、Markdown 或 M3U8 清單，在「網址清單」選取工作。 |
| 保存播放器裡的影片 | 以 ⌘N 開啟播放頁，選擇來源或開始靜音錄製。請使用有權下載或錄製的素材。 |
| 找回已完成的影片 | 「歷史紀錄」保存完成時間和檔案位置。「下載佇列」可暫停、重試或移出工作。 |
| 排隊時辨認影片 | 優先使用來源頁的封面或播放器海報，等候中、下載中與錄製中都可顯示。 |
| 預覽本機影片 | 在下載佇列或歷史紀錄點選成品縮圖，可查看不同時間點的劇照。 |
| 整理新成品 | 驗證影音與片尾後，依台北日期及實測畫質歸檔，保留主要檔名。 |

## 背景模式與 Chrome

從 0.6.2 起，可在安裝後於專案根目錄執行一次 `Agent/media-terminal/scripts/leo-video-queue install`。把每行一個網址的 UTF-8 TXT 放進 `~/Media Terminal/待下載`，macOS 會在背景啟動 App 收件。Agent 也能直接提交清單並取得工作編號。[操作和進度查詢](README.zh-Hant.md#agent-背景模式)

先把單一播放頁網址存成一行文字，再將檔案交給背景播放器。指令會輸出 JSON Lines，從最後一筆取得狀態與成品位置。一般單支錄製和 CSV 批次共用同一份桌面 App。

```sh
"$HOME/Applications/本機影片下載器.app/Contents/MacOS/GetTheFile" --agent-record - "$HOME/Downloads" < one-url.txt
```

透過佇列提交的 CSV 預設同時錄製 2 支，可用 `--jobs` 設為 1 到 5 支，實際上限受 App 的「同時下載數」限制。多個 Agent 交付同一批時會取得相同的工作 ID。記憶體或散熱壓力升高時會延後補位，片尾驗證與 CSV 寫回依序執行。

Codex 可將 `Agent/media-terminal` 複製到自己的 skills 目錄。Chrome 使用者可在擴充功能頁選「載入未封裝項目」，指向本專案的 `Chrome` 資料夾。[Agent 指令與 CSV 格式](Agent/media-terminal/SKILL.md) · [Chrome 與錄製說明](README.zh-Hant.md)

## 開發與回報

從專案根目錄執行測試。GitHub Actions 也會建置 Release App 並檢查套件簽章與授權檔。

```sh
swift test --package-path MacOS --jobs 2
python3 -B -m unittest discover -s MacOS/Tests -p 'test_*.py'
```

使用問題可到 Discussions 討論，能重現的錯誤可開 Issue。請使用合成素材並移除帶授權參數的網址。[討論區](https://github.com/LEO0047/leo-media-terminal/discussions) · [問題追蹤](https://github.com/LEO0047/leo-media-terminal/issues) · [私人安全通報](SECURITY.md)

## 來源與授權

MEDIA TERMINAL 是 LEO0047 獨立維護的衍生版本，macOS 下載器基於 Rustam Gulov 的 GetTheFile v1.2.0。本專案以 MIT 授權散布，原作者的版權聲明及授權全文會隨原始碼與安裝後的 App 提供。執行時另行安裝的 yt-dlp、FFmpeg 等工具各自適用其授權，媒體內容的權利歸各權利人所有。[上游 GetTheFile](https://github.com/guloff/GetTheFile/tree/v1.2.0) · [MIT 授權全文](LICENSE)
