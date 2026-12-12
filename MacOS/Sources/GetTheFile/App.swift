import AppKit
import SwiftUI

@main
enum MediaQueueMain {
    @MainActor static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args == ["--agent-queue"] {
            // Run the bundled worker under this app's identity without opening a scene.
            guard let script = Bundle.main.url(forResource: "leo-video-queue", withExtension: nil,
                                               subdirectory: "Agent") else { exit(1) }
            let worker = Process()
            worker.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            worker.arguments = ["-I", "-B", script.path, "work"]
            do {
                try worker.run()
                worker.waitUntilExit()
                exit(worker.terminationStatus)
            } catch {
                exit(1)
            }
        } else if args.first?.hasPrefix("--agent-") == true {
            BackgroundRecorder.run(args)
        } else {
            GetTheFileApp.main()
        }
    }
}

struct GetTheFileApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var state = AppState.shared

    init() {
        #if DEBUG
        Snapshot.runIfRequested()
        SelfTest.runIfRequested()
        #endif
    }

    var body: some Scene {
        Window("LEO 媒體終端", id: "main") {
            RootView()
                .environment(state)
                .frame(minWidth: 900, minHeight: 620)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1140, height: 760)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("新增播放頁") { state.mediaWindows.open(state: state) }
                    .keyboardShortcut("n", modifiers: .command)
            }
            CommandGroup(replacing: .appSettings) {
                Button("設定…") { state.page = .settings }
                    .keyboardShortcut(",", modifiers: .command)
            }
            CommandMenu("下載") {
                Button("貼上連結") {
                    state.page = .home
                    state.pasteFromClipboard()
                }
                    .keyboardShortcut("v", modifiers: [.command, .shift])
                Button("匯入網址清單…") { state.chooseLinksFile() }
                    .keyboardShortcut("o", modifiers: .command)
                Divider()
                Button("從 CSV 開始批次錄製…") { state.recordingBatch.choose(state) }
                    .disabled(state.recordingBatch.running)
                Button(state.recordingBatch.paused ? "繼續錄製補位" : "暫停錄製補位") { state.recordingBatch.paused.toggle() }
                    .disabled(!state.recordingBatch.running)
                Button("查看批次錄製進度") { state.recordingBatch.showProgress() }
                Divider()
                Button("全部暫停") { state.downloads.pauseAll() }
                Button("全部繼續") { state.downloads.resumeAll() }
                Divider()
                Button("檢查下載環境…") { state.showSetup = true }
                Button("開啟下載資料夾") { state.openDownloadFolder() }
                    .keyboardShortcut("d", modifiers: [.command, .shift])
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Выход при идущих загрузках: предупреждаем и останавливаем процессы движка
    /// (иначе они продолжили бы качать без окна). Продолжатся при следующем запуске.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            let activeRecordings = AppState.shared.mediaWindows.busyCount
            if activeRecordings > 0 || AppState.shared.recordingBatch.verifying {
                let alert = NSAlert()
                alert.messageText = "還有 \(activeRecordings) 個錄製工作進行中"
                alert.informativeText = "請等錄製存檔完成，或到播放頁按「停止並儲存片段」後再結束。"
                alert.addButton(withTitle: "返回")
                alert.runModal()
                return .terminateCancel
            }
            let downloads = AppState.shared.downloads
            if downloads.activeCount > 0 {
                let alert = NSAlert()
                alert.messageText = "下載進行中"
                alert.informativeText = "下載會暫停，重新開啟 App 後會從上次進度繼續。"
                alert.addButton(withTitle: "結束")
                alert.addButton(withTitle: "取消")
                if alert.runModal() != .alertFirstButtonReturn { return .terminateCancel }
            }
            downloads.suspendForQuit()
            return .terminateNow
        }
    }
}
