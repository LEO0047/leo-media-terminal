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

CSV 批次使用逐行對應的播放頁清單，經驗證後會更新原 CSV。「清單行、片號、來源版本、狀態、檔案位置、解析度、片長秒數、備註、本次查核」是必要欄位。同一份 CSV 由一個背景批次管理，錄製中的筆數要看進度裡的 `ledger_counts.recording`。背景批次啟動時讀取設定的「同時下載數」（1 至 5 支），依序開啟隱藏播放器。進度的 `recording_limit` 是上限，`recording` 是當下占用的筆數。系統有記憶體或散熱壓力時會等候；驗證和回填 CSV 同時只處理一支。「每筆下載的連線數」用於一般分段下載。兩個 Agent 指向相同的 CSV 和網址清單時，會共用同一個 `run`。

```sh
scripts/leo-video-batch run "$csv" "$url_list"
```

第一個呼叫會啟動批次，在命令層等待完成並回傳驗證摘要。重複呼叫會立即回傳 `already_running` 和同一個執行 ID，這表示已有工作接手。若使用者只要求加進佇列，收到該結果即可回報；如果另外指定你接手監看，再使用 `scripts/leo-video-batch wait "$csv"`。

用 `scripts/leo-video-batch status "$csv"` 取得目前的工作 ID、逐筆狀態與最後更新時間。「done」計已驗證的筆數，「recording」計進行中的錄製，「captured」計已錄完待驗證。播放中進度檔可以數分鐘不變。有活躍的錄製時，原始片段仍可能持續增加。遇到需要登入、授權或人工互動的來源，回報該筆狀態並保留暫存。
