---
name: media-terminal
description: 在 Mac 透過媒體終端排入影片、TXT 或已授權的 CSV 錄製，立即取得工作編號，定期追蹤下載與驗證結果。
---

# 媒體終端

## 送件與追蹤

在 Mac 使用本技能的 `scripts/leo-video-queue`。需要已安裝含背景佇列的媒體終端、yt-dlp、aria2c、ffmpeg 和 ffprobe。首次使用先執行 `scripts/leo-video-queue install` 啟用使用者層級的背景服務。確認來源已授權、目的磁碟已掛載。預設存到 `/Volumes/Transcend/下載`，可用 `--dest` 指定其他資料夾。驗證成品後會依台北日期及實測畫質歸檔。

- 一般下載用 `scripts/leo-video-queue add "$url_list"`。輸入為 UTF-8 TXT，每行一個 HTTP(S) 網址，單一網址亦可從標準輸入交給 `add -`。保留完整網址與參數，回報省略連結。
- 只有使用者已授權錄製、需要播放器時才用 `add --record "$url_list"`。可回填的既有批次用 `scripts/leo-video-queue batch "$csv" "$url_list"`，保留原始路徑。CSV 需要「清單行、片號、來源版本、狀態、檔案位置、解析度、片長秒數、備註、本次查核」。核對版本及順序，沿用原進度。預設同時錄製 2 支，使用者指定時加 `--jobs 1` 到 `--jobs 5`，仍受 App「同時下載數」限制。
- 拿到 `ids` 和 `counts` 後回報實際工作編號與狀態，結束本輪。重送同來源和目的地會拿到既有編號。只有 `done` 代表完成。若先前已有對應的舊批次，先用 `scripts/leo-video-batch status "$csv"` 讀一次既有進度，已完成或只剩人工處理時保留原狀。
- 用 `scripts/leo-video-queue status` 讀摘要，查指定工作可在末尾加編號。批次看 `ledger_counts` 的 done、recording、issue 和實際上限 `recording_limit`。等待磁碟或系統壓力恢復時由程式接手。需要登入、403、片段不完整或 `issue` 時保留暫存，先確認原因及授權再使用 `retry 編號`。
- 需要定期追蹤時，透過 Codex 的 `automation_update` 共用一個「媒體終端佇列進度」heartbeat。已有啟用中的排程就沿用，已暫停就恢復，確認不存在才建立。每 30 分鐘只讀一次摘要，回報有意義的變化。沒有 queued、running、following 和待匯入清單時暫停排程。使用者只要求排入時可直接結束。禁止用 `run`、`wait`、`sleep`、反覆呼叫工具或持續開啟播放器來監看。
