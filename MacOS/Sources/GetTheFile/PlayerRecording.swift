import Foundation
import WebKit

/// Owns a single user-started recording in the main frame's isolated content world.
@MainActor
final class PlayerRecording: NSObject, ObservableObject, WKScriptMessageHandlerWithReply {
    @Published private(set) var busy = false
    @Published private(set) var status = ""
    @Published private(set) var saved: URL?
    private(set) var organizationPending = false
    private weak var view: WKWebView?
    private var handle: FileHandle?
    private var tracks: [Int: FileHandle] = [:]
    private var trackSequences: [Int: Int] = [:]
    private var originalScripts: [WKUserScript] = []
    private(set) var waitingForReload = false
    private var monitorMuted = true
    private var streamMode = true
    private var registered = false
    private var activity: NSObjectProtocol?
    private var work: URL?
    private var id = ""
    private var title = ""
    private var source = ""
    private(set) var pagePoster: String?
    private var previewStarted = Date()

    func setPagePoster(_ poster: String?) {
        guard busy, let poster, poster != pagePoster else { return }
        pagePoster = poster
        publishPreview()
    }

    private func publishPreview() {
        guard let state, let session = UUID(uuidString: id) else { return }
        let row = LiveRecordingPreview(id: session, process: ProcessInfo.processInfo.processIdentifier,
                                       started: previewStarted, title: title, thumbnail: pagePoster, isRecording: duration > 0,
                                       sourceKey: LiveRecordingPreview.sourceKey(source))
        row.publish(in: state.engine.supportDir)
    }
    private var sequence = 0
    private var duration = 0.0
    private var state: AppState?
    private var finishing = false

    var batchStarted: ((URL?, String, Double) -> Bool)?
    var batchEnded: ((URL?, Double, String) -> Void)?
    var isBatch: Bool { batchEnded != nil }
    var awaitingFirstMedia: Bool { duration == 0 && !finishing }
    var batchDestination: URL?
    var backgroundOnly = false

    func start(in view: WKWebView, state: AppState, muted: Bool, initialURL: URL? = nil) async {
        guard !busy, let url = initialURL ?? view.url else { return }
        guard state.engine.isReady else { status = "下載引擎尚未就緒。"; return }
        busy = true
        saved = nil
        organizationPending = false
        status = backgroundOnly ? "正在等候背景播放器載入。" : "請按播放頁內的「確認開始影音錄製」。"
        id = UUID().uuidString
        sequence = 0
        tracks = [:]
        trackSequences = [:]
        monitorMuted = muted
        streamMode = true
        duration = 0
        finishing = false
        source = url.absoluteString
        title = AppState.mediaFileTitle(view.title ?? url.deletingPathExtension().lastPathComponent)
        self.state = state
        self.view = view
        pagePoster = nil
        previewStarted = Date()
        publishPreview()
        do {
            let folder = batchDestination ?? URL(fileURLWithPath: state.settings.downloadDirectory, isDirectory: true)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw EngineError.message("下載資料夾未掛載。")
            }
            guard let js = Bundle.main.url(forResource: "record-stream", withExtension: "js") else {
                throw EngineError.message("安裝包缺少錄製元件。")
            }
            let script = try String(contentsOf: js, encoding: .utf8)
                .replacingOccurrences(of: "SESSION_ID", with: "\"" + id + "\"")
                .replacingOccurrences(of: "let monitorMuted = true", with: "let monitorMuted = " + (muted ? "true" : "false"))
            let stage = folder.appendingPathComponent(".recording-" + id, isDirectory: true)
            try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
            work = stage
            let controller = view.configuration.userContentController
            originalScripts = controller.userScripts
            registered = true
            controller.addScriptMessageHandler(self, contentWorld: .defaultClient, name: "recordPlayer")
            controller.addScriptMessageHandler(self, contentWorld: .page, name: "recordMediaBuffers")
            controller.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, muted ? .idleSystemSleepDisabled : .idleDisplaySleepDisabled],
                                                              reason: "錄製使用者選定的播放器")
            waitingForReload = true
            if let initialURL { view.load(URLRequest(url: initialURL)) } else { view.reload() }
        } catch {
            let detail = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String ?? error.localizedDescription
            if busy && !finishing { interrupt(detail) }
        }
    }

    func didStartReload() { waitingForReload = false }

    func setMonitor(muted: Bool) async {
        monitorMuted = muted
        guard let view else { return }
        let script = streamMode ? "globalThis.leoStreamCapture?.setMonitor(muted); return true;"
                                : "globalThis.leoRecording?.setMonitor?.(muted); return true;"
        _ = try? await view.callAsyncJavaScript(script, arguments: ["muted": muted], in: nil,
                                                contentWorld: streamMode ? .page : .defaultClient)
    }

    private func startRenderedCapture() async {
        guard let view, let work, busy, !finishing else { return }
        do {
            guard let js = Bundle.main.url(forResource: "record-player", withExtension: "js") else {
                throw EngineError.message("安裝包缺少錄製元件。")
            }
            let raw = work.appendingPathComponent("capture.mp4")
            try Data().write(to: raw, options: .withoutOverwriting)
            handle = try FileHandle(forWritingTo: raw)
            let script = try String(contentsOf: js, encoding: .utf8)
            _ = try await view.callAsyncJavaScript(script, arguments: ["id": id, "monitorMuted": monitorMuted],
                                                   in: nil, contentWorld: .defaultClient)
        } catch {
            let detail = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String ?? error.localizedDescription
            interrupt(detail)
        }
    }

    func stop() async {
        guard busy, !finishing, let view else { return }
        do {
            let script = streamMode ? "if (!globalThis.leoStreamCapture) throw Error('錄製尚未開始'); leoStreamCapture.stop(); return true;"
                                    : "if (!globalThis.leoRecording) throw Error('錄製尚未開始'); leoRecording.stop(); return true;"
            _ = try await view.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: streamMode ? .page : .defaultClient)
        } catch { if busy && !finishing { interrupt(error.localizedDescription) } }
    }

    func interrupt(_ reason: String) {
        guard busy, !finishing else { return }
        status = "錄製中斷。"+reason
        if sequence > 0, let work { status += " 暫存位於 " + work.lastPathComponent }
        releaseSession()
        batchEnded?(nil, duration, status)
    }

    private func releaseSession() {
        if let state, let session = UUID(uuidString: id) {
            LiveRecordingPreview.remove(session, in: state.engine.supportDir)
        }
        try? handle?.close()
        handle = nil
        for track in tracks.values { try? track.close() }
        tracks.removeAll()
        if registered, let controller = view?.configuration.userContentController {
            controller.removeScriptMessageHandler(forName: "recordPlayer", contentWorld: .defaultClient)
            controller.removeScriptMessageHandler(forName: "recordMediaBuffers", contentWorld: .page)
            if controller.userScripts.count > originalScripts.count {
                controller.removeAllUserScripts()
                for script in originalScripts { controller.addUserScript(script) }
            }
        }
        registered = false
        waitingForReload = false
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        if sequence == 0, let work { try? FileManager.default.removeItem(at: work) }
        activity = nil
        work = nil
        state = nil
        busy = false
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard busy, !finishing, message.frameInfo.isMainFrame, message.webView === view,
              let values = message.body as? [String: Any], values["id"] as? String == id else {
            replyHandler(nil, "錄製工作已結束。")
            return
        }
        switch values["kind"] as? String {
        case "unsupported":
            guard streamMode, sequence == 0 else { replyHandler(nil, "串流格式不符。"); return }
            if isBatch || backgroundOnly {
                interrupt("此頁未提供可自動錄製的主播放器，請手動檢查播放頁。")
                replyHandler(true, nil)
                return
            }
            streamMode = false
            Task { await startRenderedCapture() }
        case "position":
            if let at = values["at"] as? Double, duration > 0 {
                status = "錄製中 · " + Self.time(at) + " / " + Self.time(duration)
            }
        case "samples":
            guard streamMode, let number = values["track"] as? Int, (0..<4).contains(number),
                  let index = values["index"] as? Int, index == (trackSequences[number] ?? 0),
                  let encoded = values["bytes"] as? String, encoded.utf8.count <= 710_000,
                  let data = Data(base64Encoded: encoded), !data.isEmpty, let work else {
                replyHandler(nil, "影音軌片段序號不符。"); return
            }
            do {
                if tracks[number] == nil {
                    let path = work.appendingPathComponent("track-" + String(number) + ".mp4")
                    try Data().write(to: path, options: .withoutOverwriting)
                    tracks[number] = try FileHandle(forWritingTo: path)
                }
                try tracks[number]?.write(contentsOf: data)
                trackSequences[number] = index + 1
                sequence += 1
            } catch { replyHandler(nil, error.localizedDescription); return }
        case "begin":
            guard let length = values["duration"] as? Double, length.isFinite, length > 0 else {
                replyHandler(nil, "來源片長無效。"); return
            }
            if let batchStarted, !batchStarted(view?.url, view?.title ?? "", length) {
                interrupt("播放頁版本不符或改用已核對的候選檔。")
                replyHandler(true, nil)
                return
            }
            duration = length
            if let pageTitle = view?.title, !pageTitle.isEmpty { title = AppState.mediaFileTitle(pageTitle) }
            publishPreview()
            status = "錄製中 · 0 / " + Self.time(length)
        case "chunk":
            guard let number = values["index"] as? Int, number == sequence,
                  let encoded = values["bytes"] as? String, encoded.utf8.count <= 710_000,
                  let data = Data(base64Encoded: encoded), !data.isEmpty, let handle else {
                replyHandler(nil, "錄製片段序號或資料不符。"); return
            }
            do { try handle.write(contentsOf: data) }
            catch { replyHandler(nil, error.localizedDescription); return }
            sequence += 1
            status = "錄製中 · " + Self.time(values["at"] as? Double ?? 0) + " / " + Self.time(duration)
        case "finish":
            let error = values["error"] as? String ?? ""
            guard error.isEmpty, sequence > 0 else {
                interrupt(error.isEmpty ? "沒有收到影音片段。" : error)
                replyHandler(true, nil)
                return
            }
            guard duration > 0 else {
                status = "已取消錄製。"
                if let work { try? FileManager.default.removeItem(at: work) }
                releaseSession()
                batchEnded?(nil, 0, status)
                replyHandler(true, nil)
                return
            }
            let complete = values["complete"] as? Bool == true
            let at = values["at"] as? Double ?? 0
            if backgroundOnly && !complete {
                interrupt("播放器提前結束，請核對錄製暫存。")
                replyHandler(true, nil)
                return
            }
            if let batchEnded {
                let folder = work
                do {
                    for track in tracks.values { try track.synchronize() }
                    try handle?.synchronize()
                    releaseSession()
                    batchEnded(complete ? folder : nil, duration, complete ? "" : "錄製提前停止，保留暫存。")
                } catch { interrupt(error.localizedDescription) }
                replyHandler(true, nil)
                return
            }
            finishing = true
            status = "正在合併並檢查影音與片尾…"
            Task { await finalize(complete: complete, at: at) }
        default:
            replyHandler(nil, "無法辨識錄製事件。"); return
        }
        replyHandler(true, nil)
    }

    private static func time(_ value: Double) -> String {
        let seconds = Int(max(0, value))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private func finalize(complete: Bool, at: Double) async {
        defer { releaseSession() }
        guard let work, let state else { return }
        do {
            for track in tracks.values { try track.synchronize(); try track.close() }
            tracks.removeAll()
            try handle?.synchronize()
            try handle?.close()
            handle = nil
            let script = state.engine.scriptURL.deletingLastPathComponent().appendingPathComponent("finalize_recording.py")
            let directory = work.deletingLastPathComponent()
            let base = title + (complete ? "（錄製）" : "（錄製片段）")
            let result = await EngineManager.collect(state.engine.venvPython,
                ["-I", "-B", script.path, work.path, String(complete ? duration : 0), String(at), base + ".mp4"], env: state.engine.environment)
            guard result.status == 0 else { throw EngineError.message(result.errorLine) }
            struct Published: Decodable { let path, note, status: String }
            let published = try JSONDecoder().decode(Published.self, from: result.out)
            let output = URL(fileURLWithPath: published.path)
            let note = published.note
            if published.status == "organized" { try? FileManager.default.removeItem(at: work) }
            var item = DownloadItem(url: source, title: base, thumbnail: pagePoster, extractor: "播放器錄製", format: .mp4, height: 0,
                                    directory: directory.path, status: .done, note: note, filePath: output.path)
            let bytes = (try? output.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            item.downloadedBytes = Int64(bytes)
            item.totalBytes = Int64(bytes)
            item.fileSize = Int64(bytes)
            item.finishedAt = Date()
            if backgroundOnly {
                state.downloads.recordBackgroundCompletion(item)
            } else {
                state.downloads.enqueue([item])
            }
            organizationPending = published.status != "organized"
            saved = output
            status = (complete ? "整支錄製完成 · " : "已儲存片段 · ") + note
        } catch {
            status = "錄製未通過驗證。" + error.localizedDescription + " 暫存位於 " + work.lastPathComponent
        }
    }
}
