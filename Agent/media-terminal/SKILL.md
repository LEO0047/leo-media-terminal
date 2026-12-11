---
name: media-terminal
description: 在 Leo 的 Mac 使用已安裝的 LEO 媒體終端下載單一影片、背景錄製或接續已授權的 CSV 批次，查詢既有工作並讀取驗證及歸檔結果。
---

# 媒體終端

在本機命令環境執行。下載前確認目的磁碟已掛載。預設使用 `/Volumes/Transcend/下載`。一般下載使用同目錄下的 `scripts/leo-video`，需要 yt-dlp、aria2c、FFmpeg、ffprobe 及已安裝的 Mac App。帶有授權參數的網址以標準輸入傳入，回報時省略連結。

```sh
scripts/leo-video download - < "$one_url_file"
```

`downloaded` 或 `already_downloaded` 回傳驗證過的檔案路徑。`organization_pending` 回傳待處理的衝突與保留位置。影片會自動按建立日期與畫質歸檔，直接使用回傳路徑。

使用者授權錄製，且需要實際播放時，可以用背景 WebKit 工作階段。

```sh
"$HOME/Applications/本機影片下載器.app/Contents/MacOS/GetTheFile" --agent-record - < "$one_url_file"
```

CSV 批次使用逐行對應的播放頁清單，經驗證後會更新原 CSV。「清單行、片號、來源版本、狀態、檔案位置、解析度、片長秒數、備註、本次查核」是必要欄位。先啟動，再等待最後摘要。

```sh
scripts/leo-video-batch start "$csv" "$url_list"
scripts/leo-video-batch wait "$csv"
```

離開對話後可用 `scripts/leo-video-batch status "$csv"` 取得狀態。遇到 busy 時查既有工作；遇到需要登入、授權或人工互動的來源，回報該筆狀態並保留暫存。
