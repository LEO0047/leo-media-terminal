import AppKit
import CryptoKit
import Foundation
import Observation
import UniformTypeIdentifiers

private struct CandidateEvidence: Codable {
    let path: String
    let seconds: Double?
    let resolution: String?
    let pageMatched: Bool?
    let error: String?
}
private struct OldRecording: Codable {
    let url: String
    let pid: Int32
    let history: String
}
private struct RecordingRow: Codable {
    let id: Int
    let code, version, url: String
    var state, path: String
    var duration: Double
    var note: String
    var audit: [CandidateEvidence]
    var attempts: Int?
    var stage: String?
    var thumbnail: String?
    var legacy: OldRecording?
}
private struct QueueSnapshot: Codable {
    let csv, list, destination: String
    let rows: [RecordingRow]
    var recordingLimit: Int?
}

enum BatchAdmission {
    static func backgroundLimit(_ preference: Int, requested: Int? = nil) -> Int {
        max(1, min(5, preference, requested ?? 5))
    }

    static func canOpen(active: Int, limit: Int, paused: Bool, resourcePressure: Bool, eligibleAt: Date) -> Bool {
        active < limit && !paused && !resourcePressure && Date() >= eligibleAt
    }
}

@MainActor @Observable
final class RecordingBatch {
    private(set) var running = false
    var paused = false
    private(set) var verifying = false
    private(set) var status = "尚未啟動批次錄製"
    private var rows: [RecordingRow] = []
    private var csv = ""
    private var list = ""
    private var destination = ""
    private var ledger: URL?
    private var lockFD: Int32 = -1
    private var trialUntil: Date?
    private var activity: NSObjectProtocol?
    private weak var app: AppState?
    private var receiptsChecked = Date.distantPast
    private var storageError = false
    private var background = false
    private var networkPause = false
    private var backgroundLimit = 1
    private var consecutiveNetworkFailures = 0
    private var retryAfter = Date.distantPast
    private(set) var completedSuccessfully = false

    func choose(_ state: AppState) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.commaSeparatedText]; panel.message = "選擇要更新的原 CSV"
        guard panel.runModal() == .OK, let csv = panel.url else { return }
        panel.allowedContentTypes = [.plainText]; panel.message = "選擇逐行對應的原網址清單"
        guard panel.runModal() == .OK, let list = panel.url else { return }
        start(state, csv: csv.path, list: list.path, handoff: nil, trial: false)
    }

    func start(_ state: AppState, csv: String, list: String, handoff: String?, trial: Bool, background: Bool = false, outputDirectory: String? = nil) {
        guard !running, state.engine.isReady else { state.showToast("批次正在執行，或引擎尚未就緒"); return }
        self.csv = URL(fileURLWithPath: csv).resolvingSymlinksInPath().path
        self.list = URL(fileURLWithPath: list).resolvingSymlinksInPath().path
        self.background = background
        let requested = ProcessInfo.processInfo.environment["MEDIA_TERMINAL_RECORDING_LIMIT"].flatMap(Int.init)
        backgroundLimit = BatchAdmission.backgroundLimit(state.settings.maxConcurrent, requested: requested)
        networkPause = false
        completedSuccessfully = false
        consecutiveNetworkFailures = 0
        retryAfter = .distantPast
        destination = outputDirectory ?? state.settings.downloadDirectory
        app = state
        let key = SHA256.hash(data: Data(self.csv.utf8)).map { String(format:"%02x",$0) }.joined()
        let dir = state.engine.supportDir.appendingPathComponent("batches/" + key)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let fd = Darwin.open(dir.appendingPathComponent("active.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw EngineError.message("無法建立批次鎖定檔") }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); throw EngineError.message("另一個視窗正在處理這份 CSV") }
            lockFD = fd; ledger = dir.appendingPathComponent("progress.json")
        } catch { report(error.localizedDescription); return }
        running = true; paused = false; storageError = false; status = "正在核對清單與已有檔案的版本"
        activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled], reason: "批次靜音錄製")
        Task {
            do {
                let data = try await helper("plan")
                var fresh = try JSONDecoder().decode([RecordingRow].self, from:data)
                if let ledger, FileManager.default.fileExists(atPath:ledger.path) {
                    let old = try JSONDecoder().decode(QueueSnapshot.self, from:Data(contentsOf:ledger))
                    guard old.csv == self.csv, old.list == self.list, URL(fileURLWithPath: old.destination).resolvingSymlinksInPath() == URL(fileURLWithPath: destination).resolvingSymlinksInPath(),
                          old.rows.map(\.url) == fresh.map(\.url) else { throw EngineError.message("續跑清單或目的地已變動") }
                    for i in fresh.indices where fresh[i].state != "done" {
                        let prior = old.rows[i]
                        switch prior.state {
                        case "external","check","captured","issue":
                            fresh[i] = prior
                            if background && prior.state == "issue" && prior.attempts == nil &&
                                (prior.note.contains("播放器已停滯 90 秒") || prior.note == "錄製中斷。The request timed out.") {
                                fresh[i].state = "queued"
                                fresh[i].attempts = 1
                            }
                        case "queued": fresh[i].attempts = prior.attempts
                        case "recording":
                            fresh[i].state = "issue"; fresh[i].note = "上次錄製中斷，保留暫存待核對。"
                        default: break
                        }
                    }
                }
                if let handoff {
                    let legacy = try JSONDecoder().decode([OldRecording].self, from:Data(contentsOf:URL(fileURLWithPath:handoff)))
                    for item in legacy {
                        guard let i = fresh.firstIndex(where: { $0.url == item.url }) else { throw EngineError.message("交接網址不在原清單內") }
                        if ["queued","external"].contains(fresh[i].state) { fresh[i].legacy=item; fresh[i].state="external" }
                    }
                }
                rows = fresh
                trialUntil = trial ? Date().addingTimeInterval(330) : nil
                try save()
                while running {
                    tick()
                    try await Task.sleep(for:.seconds(2))
                }
            } catch { stop(error.localizedDescription) }
        }
    }

    private func helper(_ command: String, job: RecordingRow? = nil) async throws -> Data {
        guard let engine = app?.engine else { throw EngineError.message("引擎未啟動") }
        let script = engine.scriptURL.deletingLastPathComponent().appendingPathComponent("record_batch.py")
        var args = ["-I","-B",script.path,command,csv,list,destination]
        if let job { args.append(String(decoding:try JSONEncoder().encode(job),as:UTF8.self)) }
        let result = await EngineManager.collect(engine.venvPython,args,env:engine.environment)
        guard result.status == 0 else { throw EngineError.message(result.errorLine) }
        return result.out
    }
    private func save() throws {
        guard let ledger else { throw EngineError.message("批次進度位置不明") }
        let data = try JSONEncoder().encode(QueueSnapshot(csv:csv,list:list,destination:destination,rows:rows,recordingLimit: background ? backgroundLimit : nil))
        try data.write(to:ledger,options:.atomic)
    }
    private func checkpoint() {
        do { try save() } catch { storageError=true; report("無法保存批次進度，已暫停補位。"+error.localizedDescription) }
    }
    private func report(_ message: String) { status=message; app?.showToast(message) }
    private func stop(_ message: String) {
        running=false
        if lockFD >= 0 { close(lockFD); lockFD = -1 }
        if let activity { ProcessInfo.processInfo.endActivity(activity); self.activity=nil }
        report(message)
    }
    private func isPublishedPath(_ path: String) -> Bool {
        let parent = URL(fileURLWithPath: path).resolvingSymlinksInPath().deletingLastPathComponent()
        let root = URL(fileURLWithPath: destination).resolvingSymlinksInPath().path
        return parent.path == root || (parent.deletingLastPathComponent().path == root &&
            parent.lastPathComponent.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil)
    }
    private func adopt() {
        for i in rows.indices where rows[i].state == "external" {
            guard let legacy=rows[i].legacy else { continue }
            let data=try? Data(contentsOf:URL(fileURLWithPath:legacy.history))
            let items=data.flatMap { try? JSONSerialization.jsonObject(with:$0) as? [[String:Any]] } ?? []
            if let item=items.first(where:{ ($0["url"] as? String)==legacy.url && ($0["status"] as? String)=="done" &&
                ($0["extractor"] as? String)=="播放器錄製" && ($0["title"] as? String)?.hasSuffix("（錄製）")==true &&
                ($0["note"] as? String)?.hasPrefix("已驗證")==true }),
               let path=item["filePath"] as? String, isPublishedPath(path),
               FileManager.default.fileExists(atPath:path), let note=item["note"] as? String,
               let seconds=note.split(separator:"·").last?.split(separator:" ").first.flatMap({Double($0)}), seconds>0 {
                rows[i].duration=seconds; rows[i].path=path; rows[i].state="check"; rows[i].note="舊 App 完整錄製收據與播放頁版本一致"
                checkpoint()
            } else if kill(legacy.pid,0) != 0 && errno==ESRCH {
                rows[i].state="issue"; rows[i].note="原錄製程序已離開，未找到完整成品收據"; checkpoint()
            }
        }
    }
    private var waitingForResources: Bool {
        let thermal = ProcessInfo.processInfo.thermalState
        if thermal == .serious || thermal == .critical { return true }

        var level: Int32 = 0
        var size = MemoryLayout.size(ofValue: level)
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else { return false }
        let pressure = DispatchSource.MemoryPressureEvent(rawValue: UInt(level))
        return !pressure.intersection([.warning, .critical]).isEmpty
    }

    private func tick() {
        guard let app else { return }
        if storageError {
            if background && app.mediaWindows.busyCount == 0 && !verifying { stop(status) }
            return
        }
        if Date().timeIntervalSince(receiptsChecked)>8 { adopt(); receiptsChecked=Date() }
        if !FileManager.default.isReadableFile(atPath:csv) || !FileManager.default.isWritableFile(atPath:destination) {
            status="等待原 CSV 與目的磁碟"; return
        }
        let wait = waitingForResources
        if background && wait {
            // Give the system time to recover before creating another WebKit session.
            retryAfter = max(retryAfter, Date().addingTimeInterval(120))
        }
        if !wait, !verifying, let i=rows.firstIndex(where:{ ["captured","check"].contains($0.state) }) {
            verifying=true
            let job=rows[i]
            Task {
                do {
                    let data=try await helper("finish",job:job)
                    let result=try JSONDecoder().decode([String:String].self,from:data)
                    rows[i].state="done"; rows[i].path=result["path"] ?? job.path; rows[i].note=result["playback"] ?? ""
                    if job.state == "captured", let path = result["path"], !path.isEmpty {
                        let output = URL(fileURLWithPath: path)
                        var item = DownloadItem(url: job.url, title: output.deletingPathExtension().lastPathComponent,
                                                thumbnail: job.thumbnail, extractor: "播放器錄製", duration: job.duration, format: .mp4, height: 0,
                                                directory: destination, status: .done, filePath: path)
                        item.fileSize = (try? output.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
                        item.finishedAt = Date()
                        app.downloads.recordBackgroundCompletion(item)
                    }
                } catch {
                    if job.state=="check" && job.legacy==nil && job.stage==nil {
                        rows[i].state="queued"; rows[i].path=""; rows[i].duration=0
                    } else { rows[i].state="issue" }
                    rows[i].note=error.localizedDescription
                }
                checkpoint(); verifying=false
            }
        }
        let limit = background ? backgroundLimit : ((trialUntil ?? .distantPast) > Date() ? 4 : 3)
        var busy=rows.filter { ["recording","external"].contains($0.state) }.count
        let hold = paused || networkPause || (background && verifying)
        if BatchAdmission.canOpen(active: busy, limit: limit, paused: hold, resourcePressure: wait, eligibleAt: retryAfter),
           let i = rows.firstIndex(where: { $0.state == "queued" }) {
            rows[i].attempts = (rows[i].attempts ?? 0) + 1
            rows[i].state="recording"; checkpoint()
            guard !storageError else { return }
            open(i,app); busy+=1
            if background { retryAfter = Date().addingTimeInterval(5) }
        }
        let done=rows.filter{$0.state=="done"}.count, issues=rows.filter{$0.state=="issue"}.count
        status="已驗證 \(done)/\(rows.count) · 錄製 \(busy)/\(limit) · 待驗 \(rows.filter{["captured","check"].contains($0.state)}.count) · 待查 \(issues)"
        if networkPause {
            status += " · 網路連續失敗，等待已開始的工作存檔"
            if busy == 0 && !verifying && !rows.contains(where: { $0.state == "captured" }) {
                stop("連續兩次網路載入失敗，已保存進度。網路恢復後可接續同一批。")
            }
        } else if done+issues==rows.count && !verifying {
            completedSuccessfully = issues == 0
            stop(status)
        }
        else if wait { status += " · 等待記憶體或溫度恢復再啟動新工作" }
        else if busy < limit && Date() < retryAfter { status += " · 等待下一個播放器" }
    }

    private func open(_ i: Int,_ app: AppState) {
        let job=rows[i]
        app.mediaWindows.open(state:app,address:job.url,recordOnOpen:true,background:background) { recorder,window in
            recorder.batchDestination=URL(fileURLWithPath:self.destination)
            recorder.batchStarted={ url, title, duration in
                let expected=URL(string:job.url)
                guard url?.host?.lowercased()==expected?.host?.lowercased(),
                      url?.lastPathComponent.lowercased()==job.version.lowercased(),
                      title.localizedCaseInsensitiveContains(job.code) else { return false }
                if !job.path.isEmpty && job.note.contains("完整播放頁網址") {
                    self.rows[i].duration=duration; self.rows[i].state="check"; self.checkpoint(); return false
                }
                return true
            }
            recorder.batchEnded={ [weak window, weak recorder] stage,duration,detail in
                if self.rows[i].state=="recording" {
                    self.rows[i].thumbnail = recorder?.pagePoster
                    self.rows[i].stage=stage?.path; self.rows[i].duration=duration
                    self.rows[i].state=stage==nil ? "issue" : "captured"
                    self.rows[i].note=stage==nil ? detail : "本機 App 靜音錄製，播放頁版本及主影片片號相符"
                    if self.background {
                        let network = detail.contains("連線暫時失敗")
                        self.consecutiveNetworkFailures = network ? self.consecutiveNetworkFailures + 1 : 0
                        let retryable = network || detail.contains("播放器已停滯 90 秒")
                        if self.consecutiveNetworkFailures >= 2 {
                            // Preserve this row for the next explicitly resumed run after the outage.
                            self.rows[i].state = "queued"
                            self.rows[i].attempts = 0
                        } else if stage == nil && retryable && (self.rows[i].attempts ?? 0) < 2 {
                            self.rows[i].state = "queued"
                            self.retryAfter = Date().addingTimeInterval(30)
                        }
                    }
                    self.checkpoint()
                    if self.background && self.consecutiveNetworkFailures >= 2 { self.networkPause = true }
                }
                Task { @MainActor in window?.close() }
            }
            Task { @MainActor [weak recorder] in
                try? await Task.sleep(for:.seconds(95))
                if let recorder, recorder.busy && recorder.awaitingFirstMedia { recorder.interrupt("等候播放頁或網站確認逾時") }
            }
        }
    }
    func showProgress() {
        let alert=NSAlert(); alert.messageText="批次錄製"; alert.informativeText=status
        if let ledger {
            alert.addButton(withTitle:"完成"); alert.addButton(withTitle:"顯示逐筆紀錄")
            if alert.runModal() == .alertSecondButtonReturn { NSWorkspace.shared.activateFileViewerSelecting([ledger]) }
        } else { alert.runModal() }
    }
}
