#if DEBUG
import AppKit
import SwiftUI

/// Отладочная самопроверка без окна: `GTF_SNAPSHOT=<папка> .build/debug/GetTheFile`
/// рендерит все разделы в PNG (тёмная и светлая темы). Ничего не пишет в данные приложения.
@MainActor
enum Snapshot {
    static func runIfRequested() {
        guard let dir = ProcessInfo.processInfo.environment["GTF_SNAPSHOT"] else { return }
        let out = URL(fileURLWithPath: dir, isDirectory: true)
        let width = Double(ProcessInfo.processInfo.environment["GTF_SNAPSHOT_WIDTH"] ?? "") ?? 1140
        let height = Double(ProcessInfo.processInfo.environment["GTF_SNAPSHOT_HEIGHT"] ?? "") ?? 760
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

        let state = AppState.shared
        let originalTheme = state.settings.theme
        state.urlText = "https://media.example/field-notes/coast"
        state.engine.markReadyForPreview()
        state.showSetup = ProcessInfo.processInfo.environment["GTF_SNAPSHOT_SETUP"] != nil
        if state.showSetup {
            state.engine.components = [
                EnvComponent(kind: .python, state: .ok("3.14.7 · /opt/homebrew/bin/python3")),
                EnvComponent(kind: .ffmpeg, state: .installing("下載 FFmpeg（1/2）· 18 / 31 MB", 0.58)),
                EnvComponent(kind: .js, state: .missing),
                EnvComponent(kind: .engine, state: .missing),
            ]
        }
        state.video = VideoInfo(
            id: "demo", title: "花東海岸線：清晨的七星潭", uploader: "外景素材",
            extractor: "Youtube", duration: 754, views: 256_400_000, thumbnail: nil,
            url: state.urlText,
            qualities: [
                Quality(height: 2160, label: "4K (2160p)", badge: "4K", size: 1_900_000_000, fps: 60),
                Quality(height: 1440, label: "2K (1440p)", badge: "2K", size: 1_150_000_000, fps: 60),
                Quality(height: 1080, label: "Full HD (1080p)", badge: "HD", size: 720_000_000, fps: 30),
                Quality(height: 720, label: "HD (720p)", badge: "HD", size: 480_000_000, fps: 30),
                Quality(height: 480, label: "SD (480p)", badge: "SD", size: 320_000_000, fps: 30),
                Quality(height: 360, label: "360p", badge: "", size: 180_000_000, fps: 30),
            ],
            audioSize: 12_000_000, hasAudio: true, isLive: false)
        state.selectedQualityID = 2160
        // GTF_SNAPSHOT_FILE=1 — справа карточка файла по прямой ссылке вместо видео
        if ProcessInfo.processInfo.environment["GTF_SNAPSHOT_FILE"] != nil {
            state.video = VideoInfo(
                id: nil, title: "ubuntu-24.04.1-desktop-amd64.iso", uploader: "releases.ubuntu.com", extractor: "file",
                duration: nil, views: nil, thumbnail: nil, url: "https://releases.ubuntu.com/24.04/ubuntu-24.04.1-desktop-amd64.iso",
                qualities: [], audioSize: nil, hasAudio: false, isLive: false,
                file: true, size: 6_114_656_256, mime: "application/x-iso9660-image", resumable: true, threads: 8)
            state.videoName = state.video?.title ?? ""
        }
        state.batch = Batch(title: "外景拍攝素材", uploader: "外景攝影", url: nil, thumbnail: nil,
                            source: .playlist,
                            entries: (1...12).map { PlaylistEntry(id: "\($0)", title: "東海岸片段 \($0)", url: "https://youtu.be/x\($0)",
                                                                  duration: Double(180 + $0 * 7), uploader: "現場收音", thumbnail: nil) })
        state.batchSelection = [0, 1, 2, 4, 7]

        for theme in [ThemeMode.dark, .light] {
            state.settings.theme = theme
            let frame = NSRect(x: 0, y: 0, width: width, height: height)
            let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: theme == .dark ? .darkAqua : .aqua)
            for page in Page.allCases {
                state.page = page
                let view = RootView()
                    .environment(state)
                    .environment(\.snapshotMode, true)
                    .frame(width: width, height: height)
                let host = NSHostingView(rootView: view)
                host.frame = frame
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                host.displayIfNeeded()
                guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { exit(1) }
                host.cacheDisplay(in: host.bounds, to: bitmap)
                guard let png = bitmap.representation(using: .png, properties: [:]) else { exit(1) }
                do {
                    try png.write(to: out.appendingPathComponent("\(theme.rawValue)-\(page.rawValue).png"))
                } catch {
                    fputs("快照寫入失敗：\(error)\n", stderr)
                    exit(1)
                }
            }
            window.close()
        }
        state.settings.theme = originalTheme
        print("snapshots → \(out.path)")
        exit(0)
    }
}

/// Самотест очереди без окна: `GTF_SUPPORT_DIR=<папка> GTF_SELFTEST=<ссылка> [GTF_SELFTEST_DIR=…]`.
/// Проходит настоящий путь: разведка → DownloadItem → процесс движка → события → done.
@MainActor
enum SelfTest {
    static func runIfRequested() {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["GTF_SELFTEST"] else { return }
        let state = AppState.shared
        var finished = false
        Task {
            await state.engine.bootstrap(allowUpdate: false)
            for c in state.engine.components { print("env:", c.kind.rawValue, c.state) }
            if state.engine.status == .needsSetup || env["GTF_SELFTEST_INSTALL"] != nil {
                await state.engine.installMissing()
                for c in state.engine.components { print("after install:", c.kind.rawValue, c.state) }
            }
            print("engine:", state.engine.status, state.engine.ytdlpVersion ?? "-")
            if url == "none" { finished = true; return }
            if let file = env["GTF_SELFTEST_LINKS_FILE"] {
                state.openLinksFile(file)
                print("imported:", state.batch?.entries.count ?? 0)
                guard state.batch?.entries.count == 1 else {
                    print("Expected a single URL in the test file.")
                    finished = true
                    return
                }
                state.batchHeight = 0
                state.batchFormat = .mp4
                state.downloadBatch()
            } else {
                do {
                    guard case .video(let info) = try await state.engine.inspect(url) else {
                        print("inspect: playlist"); finished = true; return
                    }
                    print("inspect:", info.title, "hls:", info.isHLS, "qualities:", info.qualities.map(\.label))
                    state.video = info
                    state.videoName = info.isHLS ? info.title + " selftest" : ""
                    state.selectedFormat = OutputFormat(rawValue: env["GTF_SELFTEST_FORMAT"] ?? "mp4") ?? .mp4
                    state.selectedQualityID = info.qualities.last?.id ?? 0
                    state.settings.downloadDirectory = env["GTF_SELFTEST_DIR"] ?? NSTemporaryDirectory()
                    state.downloadVideo(info)
                } catch {
                    print("inspect error:", error.localizedDescription); finished = true; return
                }
            }
            var last = ""
            while let item = state.downloads.items.first, item.status.isActive {
                let line = "\(item.status) \(Int(item.progress * 100))% \(item.stage ?? "") \(item.note ?? "")"
                if line != last { print(line); last = line }
                try? await Task.sleep(for: .milliseconds(500))
            }
            if let item = state.downloads.items.first {
                print("result:", item.status, item.filePath ?? "-", item.fileSize ?? 0, item.error ?? "")
            }
            finished = true
        }
        while !finished { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1)) }
        exit(0)
    }
}

extension EngineManager {
    func markReadyForPreview() {
        status = .ready
    }
}
#endif
