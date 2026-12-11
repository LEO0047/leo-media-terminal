import AppKit
import Foundation

/// Agent entry point. Keep the AppKit run loop for WebKit without starting a SwiftUI scene.
@MainActor
enum BackgroundRecorder {
    static func run(_ args: [String]) {
        let single = args.first == "--agent-record" && (2...3).contains(args.count)
        let batch = args.first == "--agent-batch" && (3...4).contains(args.count)
        guard single || batch else {
            finish("error", "使用 --agent-record URL|- [目的資料夾] 或 --agent-batch CSV 網址清單 [目的資料夾]")
        }
        let folder = args.count == (single ? 3 : 4) ? args.last! : AppSettings.defaultDownloadDirectory
        let destination = URL(fileURLWithPath: folder, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: destination.path, isDirectory: &isDirectory),
              isDirectory.boolValue, FileManager.default.isWritableFile(atPath: destination.path) else {
            finish("error", "目的資料夾必須已存在且可寫入。")
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let state = AppState.shared
        let lock = state.engine.supportDir.appendingPathComponent("agent-record.lock")
        let fd = Darwin.open(lock.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { finish("error", "無法建立背景錄製鎖定檔。") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { finish("busy", "已有背景錄製工作。") }
        Task {
            await state.engine.bootstrap(allowUpdate: false)
            guard state.engine.isReady else { finish("error", "下載引擎尚未就緒。") }
            if single {
                let input = args[1] == "-" ? readLine() ?? "" : args[1]
                guard let url = MediaPage.webURL(input) else { finish("error", "請提供完整的播放頁網址。") }
                await record(url, destination: destination, state: state)
            } else {
                let batch = state.recordingBatch
                batch.start(state, csv: args[1], list: args[2], handoff: nil, trial: false,
                            background: true, outputDirectory: destination.path)
                var previous = ""
                while batch.running {
                    if batch.status != previous {
                        previous = batch.status
                        emit("progress", previous)
                    }
                    try? await Task.sleep(for: .seconds(1))
                }
                finish(batch.completedSuccessfully ? "done" : "error", batch.status)
            }
        }
        app.run()
    }

    private static func record(_ url: URL, destination: URL, state: AppState) async {
        let page = MediaPage(address: url.absoluteString, recordOnOpen: true)
        let recorder = PlayerRecording()
        page.recorder = recorder
        recorder.backgroundOnly = true
        recorder.batchDestination = destination
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 840, height: 600),
                              styleMask: .borderless, backing: .buffered, defer: true)
        window.contentView = page.webView
        await recorder.start(in: page.webView, state: state, muted: true, initialURL: url)
        let deadline = ContinuousClock.now + .seconds(95)
        var previous = ""
        while recorder.busy {
            if recorder.status != previous {
                previous = recorder.status
                emit("progress", previous)
            }
            if recorder.awaitingFirstMedia && ContinuousClock.now >= deadline {
                recorder.interrupt("背景播放逾時，請確認來源是否需要手動操作。")
            }
            try? await Task.sleep(for: .seconds(1))
        }
        withExtendedLifetime(window) { page.close() }
        if recorder.organizationPending { finish("organization_pending", recorder.status, path: recorder.saved?.path) }
        finish(recorder.saved == nil ? "error" : "done", recorder.status, path: recorder.saved?.path)
    }

    private static func emit(_ event: String, _ message: String, path: String? = nil) {
        var row = ["event": event, "message": message]
        row["path"] = path
        if var data = try? JSONSerialization.data(withJSONObject: row) {
            data.append(10)
            FileHandle.standardOutput.write(data)
        }
    }

    private static func finish(_ event: String, _ message: String, path: String? = nil) -> Never {
        emit(event, message, path: path)
        exit(event == "done" ? 0 : 1)
    }
}
