import AppKit
import Foundation
import Observation
@preconcurrency import UserNotifications

/// Очередь загрузок: по процессу движка на элемент, пауза = остановка процесса,
/// продолжение = новый запуск (yt-dlp дописывает `.part`). Список и история — JSON в Application Support.
@MainActor
@Observable
final class DownloadManager {
    private(set) var items: [DownloadItem] = []
    private(set) var history: [HistoryEntry] = []
    private(set) var historyError: String?
    private let historyStore: DownloadHistory
    static let historyChanged = Notification.Name("local.leo.mediaqueue.history-changed")

    private let engine: EngineManager
    private let settings: AppSettings
    private var jobs: [UUID: EngineJob] = [:]
    private var stopping: Set<UUID> = []
    private var lastSaved = Date.distantPast
    @ObservationIgnored private var posterQueue: [UUID] = []
    @ObservationIgnored private var attemptedPosters = Set<UUID>()
    @ObservationIgnored private var fetchingPoster = false

    func loadQueuedPoster(for id: UUID) async {
        guard let i = index(id), SourcePoster.pageURL(for: items[i]) != nil,
              !attemptedPosters.contains(id), !posterQueue.contains(id) else { return }
        posterQueue.append(id)
        guard !fetchingPoster else { return }
        fetchingPoster = true
        Task {
            defer { fetchingPoster = false }
            while !posterQueue.isEmpty {
                let next = posterQueue.removeFirst()
                guard let i = index(next), let url = SourcePoster.pageURL(for: items[i]) else { continue }
                attemptedPosters.insert(next)
                if let cover = await SourcePoster.fetch(url), let current = index(next),
                   items[current].status.isActive, items[current].thumbnail == nil {
                    items[current].thumbnail = cover
                    save()
                }
            }
        }
    }

    func cancelQueuedPoster(for id: UUID) {
        posterQueue.removeAll { $0 == id }
    }

    private var itemsURL: URL { engine.supportDir.appendingPathComponent("downloads.json") }

    init(engine: EngineManager, settings: AppSettings) {
        historyStore = DownloadHistory(directory: engine.supportDir)
        self.engine = engine
        self.settings = settings
        load()
    }

    var activeCount: Int { items.lazy.filter { $0.status.isActive }.count }
    var runningCount: Int { items.lazy.filter { $0.status == .running }.count }

    // MARK: Постановка в очередь

    func enqueue(_ new: [DownloadItem]) {
        guard !new.isEmpty else { return }
        items.insert(contentsOf: new.map { item in
            var item = item
            if item.status == .done { item.historyRecorded = false }
            return item
        }, at: 0)
        save()
        if new.contains(where: { $0.status == .done }) { reconcileHistory() }
        schedule()
    }

    func schedule() {
        guard engine.isReady else { return }
        var free = settings.maxConcurrent - runningCount
        // Первыми идут поставленные раньше; внутри пакета (общее время) — по порядку в плейлисте
        let queue = items.enumerated()
            .filter { $0.element.status == .queued }
            .sorted { ($0.element.createdAt, $0.offset) < ($1.element.createdAt, $1.offset) }
        for (_, item) in queue where free > 0 {
            start(item.id)
            free -= 1
        }
        updateDockBadge()
    }

    private func start(_ id: UUID) {
        guard let idx = index(id) else { return }
        var item = items[idx]
        let transcend = URL(fileURLWithPath: "/Volumes/Transcend")
        let transcendMounted = (try? transcend.resourceValues(forKeys: [.isVolumeKey]).isVolume) == true
        if item.directory.hasPrefix("/Volumes/Transcend/"),
           !transcendMounted || !FileManager.default.isWritableFile(atPath: "/Volumes/Transcend/下載") {
            items[idx].status = .failed
            items[idx].error = "找不到可寫入的 Transcend 下載資料夾。掛載硬碟後可重試。"
            save()
            return
        }

        var args = ["-I", engine.scriptURL.path, "download",
                    "--url", item.url,
                    "--format", item.format.rawValue,
                    "--height", String(item.height),
                    "--dir", item.directory,
                    "--bitrate", String(settings.audioBitrate),
                    "--threads", String(settings.threadsPerDownload)]
        if settings.quickTimeCompatible { args.append("--compat") }
        if item.isFile {
            args.append("--file")
            if let name = item.customName, !name.isEmpty { args += ["--name", name] }
            if let headers = item.headers { args += headers.arguments }
        } else if item.isHLS || LinkParser.isHLS(item.url) {
            args.append("--hls")
            if let v = item.variant { args += ["--variant", String(v)] }
            if let name = item.customName, !name.isEmpty { args += ["--name", name] }
            if let headers = item.headers { args += headers.arguments }
        }

        let job = EngineJob(executable: engine.venvPython, arguments: args, environment: engine.environment)
        job.onEvent = { [weak self] event in self?.handle(event, for: id) }
        job.onExit = { [weak self] status, tail in self?.finished(id, status: status, stderr: tail) }

        item.status = .running
        item.error = nil
        item.note = nil
        item.stage = "連線中…"
        item.speed = nil
        item.eta = nil
        items[idx] = item
        do {
            try job.start()
            jobs[id] = job
        } catch {
            items[idx].status = .failed
            items[idx].error = "無法啟動下載引擎。\(error.localizedDescription)"
        }
        save()
    }

    // MARK: События движка

    private func handle(_ e: [String: Any], for id: UUID) {
        guard let idx = index(id), items[idx].status == .running else { return }
        var item = items[idx]
        switch e["event"] as? String {
        case "stage":
            switch e["stage"] as? String {
            case "downloading":
                item.stage = nil
                if let title = e["title"] as? String, !title.isEmpty, item.title.hasPrefix("http") || item.title.isEmpty {
                    item.title = title
                }
                if item.thumbnail == nil { item.thumbnail = SourcePoster.address(e["thumbnail"] as? String) }
                // Ссылка из пакета оказалась файлом — движок понял это сам, показываем как файл
                if e["file"] as? Bool == true, !item.isFile {
                    item.file = true
                    item.extractor = "file"
                    if let host = e["host"] as? String, item.uploader.isEmpty { item.uploader = host }
                }
            case "merging": item.stage = "正在合併影音…"
            case "converting": item.stage = "正在轉成 \(item.format.title)…"
            case "finishing": item.stage = "收尾中…"
            case "verifying": item.stage = "正在驗證影音…"
            default: break
            }
        case "progress":
            item.downloadedBytes = int64(e["downloaded"]) ?? item.downloadedBytes
            item.totalBytes = int64(e["total"]) ?? item.totalBytes
            item.speed = e["speed"] as? Double
            item.eta = (e["eta"] as? Double) ?? (e["eta"] as? Int).map(Double.init)
            if let done = e["segments"] as? Int, let total = e["segments_total"] as? Int {
                item.note = "片段 \(done)/\(total)"
            } else if let threads = e["threads"] as? Int, threads > 1 {
                item.note = Fmt.threads(threads)
            } else if let part = e["part"] as? Int, let parts = e["parts"] as? Int, parts > 1 {
                item.note = part == 1 ? "影片" : "音訊"
            } else {
                item.note = nil
            }
            if item.stage == "連線中…" { item.stage = nil }
        case "file":
            if let path = e["path"] as? String, !item.tempFiles.contains(path) { item.tempFiles.append(path) }
        case "retry":
            let attempt = e["attempt"] as? Int ?? 2
            let total = e["attempts"] as? Int ?? 6
            item.stage = "連線中斷，正在重試（\(attempt)/\(total)）"
        case "done":
            item.status = .done
            item.stage = nil
            item.note = e["verification"] as? String
            item.speed = nil
            item.eta = nil
            item.filePath = e["path"] as? String
            item.fileSize = int64(e["size"])
            item.finishedAt = Date()
            item.tempFiles = []
            item.historyRecorded = false
            notifyDone(item)
        case "error":
            item.status = .failed
            item.stage = nil
            item.speed = nil
            item.error = e["message"] as? String ?? "下載失敗"
        default:
            break
        }
        items[idx] = item
        if item.status != .running || Date().timeIntervalSince(lastSaved) > 5 { save() }
        if item.status == .done { reconcileHistory() }
    }

    private func finished(_ id: UUID, status: Int32, stderr: String) {
        jobs[id] = nil
        let wasStopping = stopping.remove(id) != nil
        if let idx = index(id), items[idx].status == .running, !wasStopping {
            // Процесс умер, не сообщив итог: показываем последнюю строку его stderr
            items[idx].status = .failed
            items[idx].stage = nil
            let line = stderr.split(separator: "\n").map(String.init).last { !$0.hasPrefix("WARNING") }
            items[idx].error = line ?? "下載引擎結束，代碼 \(status)"
        }
        save()
        schedule()
    }

    // MARK: Управление

    func pause(_ id: UUID) {
        guard let idx = index(id), items[idx].status.isActive else { return }
        if let job = jobs[id] {
            stopping.insert(id)
            job.terminate()
        }
        items[idx].status = .paused
        items[idx].stage = nil
        items[idx].speed = nil
        items[idx].eta = nil
        save()
        schedule()
    }

    func resume(_ id: UUID) {
        guard let idx = index(id), items[idx].status == .paused || items[idx].status == .failed else { return }
        items[idx].status = .queued
        items[idx].error = nil
        save()
        schedule()
    }

    func pauseAll() { items.filter { $0.status.isActive }.forEach { pause($0.id) } }
    func resumeAll() { items.filter { $0.status == .paused }.forEach { resume($0.id) } }

    /// Отмена: остановить и удалить ровно те недокачанные файлы, о которых сообщил движок.
    func cancel(_ id: UUID) {
        guard let idx = index(id) else { return }
        guard !items[idx].needsHistory || reconcileHistory() else { return }
        if let job = jobs[id] {
            stopping.insert(id)
            job.terminate()
        }
        let temps = items[idx].status == .done ? [] : items[idx].tempFiles
        items.remove(at: idx)
        save()
        schedule()
        if !temps.isEmpty {
            // Даём процессу завершиться, иначе он успеет дописать .part после удаления
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { Self.removeTempFiles(temps) }
        }
    }

    func remove(_ id: UUID) {
        guard let idx = index(id), !items[idx].status.isActive else { return }
        guard !items[idx].needsHistory || reconcileHistory() else { return }
        items.remove(at: idx)
        save()
    }

    func clearFinished() {
        guard reconcileHistory() else { return }
        items.removeAll { $0.status == .done }
        save()
    }

    func removeHistory(_ id: UUID) {
        guard reconcileHistory() else { return }
        applyHistoryChange { try historyStore.remove([id]) }
    }

    func clearHistory() {
        guard reconcileHistory() else { return }
        let visible = Set(history.map(\.id))
        applyHistoryChange { try historyStore.remove(visible) }
    }

    /// При выходе: остановить процессы, активные загрузки продолжатся при следующем запуске.
    func suspendForQuit() {
        for (id, job) in jobs {
            stopping.insert(id)
            job.terminate()
        }
        for i in items.indices where items[i].status == .running {
            items[i].status = .queued
            items[i].stage = nil
            items[i].speed = nil
        }
        save()
    }

    private static func removeTempFiles(_ paths: [String]) {
        let fm = FileManager.default
        for path in paths {
            let name = (path as NSString).lastPathComponent
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
                removeSegmentsFolder(path)
                continue
            }
            // Только промежуточные файлы yt-dlp: .part, .ytdl и потоки вида «.f137.mp4»
            let isTemp = name.hasSuffix(".part") || name.contains(".part-Frag") || name.hasSuffix(".ytdl")
                || name.range(of: #"\.f[0-9a-z\-]+\.[a-z0-9]+(\.part)?$"#, options: .regularExpression) != nil
            guard isTemp else { continue }
            try? fm.removeItem(atPath: path)
            try? fm.removeItem(atPath: path + ".ytdl")
            try? fm.removeItem(atPath: path + ".json")   // карта кусков многопоточной загрузки (direct.py)
        }
    }

    /// Папка сегментов HLS «<имя>.parts»: удаляем, только если в ней одни наши сегменты.
    private static func removeSegmentsFolder(_ path: String) {
        let fm = FileManager.default
        guard path.hasSuffix(".parts"), let names = try? fm.contentsOfDirectory(atPath: path) else { return }
        let ours = names.allSatisfy { name in
            name.range(of: #"^(a?\d{6}\.part(\.tmp)?|a?init\.mp4(\.tmp)?|audio\.bin|merged\.bin|playlist\.json|output\.(mp4|mp3|m4a)|ffmpeg\.log|\.DS_Store)$"#, options: .regularExpression) != nil
        }
        guard ours else { return }
        try? fm.removeItem(atPath: path)
    }

    // MARK: История и уведомления

    /// A missing flag on a legacy player recording identifies the completion path
    /// that skipped history. Ordinary legacy downloads may have been explicitly cleared.
    @discardableResult
    func reconcileHistory() -> Bool {
        let indices = items.indices.filter { items[$0].needsHistory }
        guard !indices.isEmpty else { return true }
        let pending = indices.map { items[$0] }
        guard applyHistoryChange({ try historyStore.record(pending) }) else { return false }
        for i in indices { items[i].historyRecorded = true }
        guard save() else {
            for (i, item) in zip(indices, pending) { items[i].historyRecorded = item.historyRecorded }
            historyError = "歷史已寫入，但無法儲存佇列的同步狀態。請確認儲存空間後重試。"
            return false
        }
        return true
    }

    func recordBackgroundCompletion(_ item: DownloadItem) {
        applyHistoryChange { try historyStore.record([item], matchPublishedFile: true) }
    }

    func refreshHistory() {
        do {
            history = try historyStore.read()
            historyError = nil
        } catch {
            historyError = "無法讀取下載歷史。\(error.localizedDescription)"
        }
    }

    @discardableResult
    private func applyHistoryChange(_ operation: () throws -> [HistoryEntry]) -> Bool {
        do {
            history = try operation()
            historyError = nil
            DistributedNotificationCenter.default().postNotificationName(
                Self.historyChanged, object: engine.supportDir.path, userInfo: nil, deliverImmediately: true)
            return true
        } catch {
            historyError = "無法更新下載歷史。\(error.localizedDescription)"
            return false
        }
    }

    private func notifyDone(_ item: DownloadItem) {
        guard settings.notifyOnFinish, Bundle.main.bundleIdentifier != nil, !NSApp.isActive else { return }
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = "下載完成"
            content.body = item.title
            content.sound = .default
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: item.id.uuidString, content: content, trigger: nil))
        }
    }

    private func updateDockBadge() {
        let n = activeCount
        NSApp?.dockTile.badgeLabel = n > 0 ? "\(n)" : nil
    }

    // MARK: Хранение

    private func load() {
        let decoder = JSONDecoder()
        if let data = try? Data(contentsOf: itemsURL), let saved = try? decoder.decode([DownloadItem].self, from: data) {
            // После перезапуска «шедшие» загрузки снова в очереди — продолжатся с места остановки
            items = saved.map { item in
                var item = item
                if item.status == .running { item.status = .queued }
                item.stage = nil
                item.speed = nil
                item.eta = nil
                return item
            }
        }
        refreshHistory()
    }

    @discardableResult
    func save() -> Bool {
        updateDockBadge()
        do {
            try JSONEncoder().encode(items).write(to: itemsURL, options: .atomic)
            lastSaved = Date()
            return true
        } catch {
            return false
        }
    }

    private func index(_ id: UUID) -> Int? { items.firstIndex { $0.id == id } }

    private func int64(_ value: Any?) -> Int64? {
        switch value {
        case let v as Int: return Int64(v)
        case let v as Int64: return v
        case let v as Double: return Int64(v)
        case let v as NSNumber: return v.int64Value
        default: return nil
        }
    }
}
