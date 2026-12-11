import AppKit
import CryptoKit
import SwiftUI

/// A background recorder and the desktop have separate processes. This small receipt
/// belongs to a live session only and never enters the persistent download queue.
struct LiveRecordingPreview: Codable, Identifiable, Equatable {
    let id: UUID
    let process: Int32
    let started: Date
    let title: String
    let thumbnail: String?
    let isRecording: Bool
    let sourceKey: String?

    static func sourceKey(_ url: String) -> String {
        SHA256.hash(data: Data(url.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static let changed = Notification.Name("local.leo.mediaqueue.recording-preview")
    static func directory(_ support: URL) -> URL { support.appendingPathComponent("live-previews", isDirectory: true) }

    func publish(in support: URL) {
        let folder = Self.directory(support)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(self).write(to: folder.appendingPathComponent(id.uuidString + ".json"), options: .atomic)
            Self.notify(support)
        } catch { /* A preview is optional and independent of recording. */ }
    }

    static func remove(_ id: UUID, in support: URL) {
        try? FileManager.default.removeItem(at: directory(support).appendingPathComponent(id.uuidString + ".json"))
        notify(support)
    }

    static func list(in support: URL) -> [Self] {
        let paths = (try? FileManager.default.contentsOfDirectory(at: directory(support), includingPropertiesForKeys: nil)) ?? []
        return paths.compactMap { url -> Self? in
            guard url.pathExtension == "json", let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  let data = try? Data(contentsOf: url), let entry = try? JSONDecoder().decode(Self.self, from: data),
                  entry.id == id, entry.process > 0 else { return nil }
            if kill(entry.process, 0) != 0 && errno == ESRCH {
                try? FileManager.default.removeItem(at: url)
                return nil
            }
            if let launch = NSRunningApplication(processIdentifier: entry.process)?.launchDate,
               launch > entry.started.addingTimeInterval(1) { return nil }
            return entry
        }.sorted { $0.started < $1.started }
    }

    private static func notify(_ support: URL) {
        DistributedNotificationCenter.default().postNotificationName(changed, object: support.path, userInfo: nil, deliverImmediately: true)
    }
}

/// A worker already running during an upgrade still publishes the original batch ledger.
struct BatchPreview: Identifiable, Equatable {
    let id: String
    let title: String
    let page: URL
    let thumbnail: String?

    static func active(in support: URL) -> [Self] {
        struct Progress: Decodable {
            struct Row: Decodable { let state, code, url: String; let thumbnail: String? }
            let rows: [Row]
        }
        let root = support.appendingPathComponent("batches")
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders.flatMap { folder -> [Self] in
            let fd = open(folder.appendingPathComponent("active.lock").path, O_RDONLY | O_CLOEXEC)
            guard fd >= 0 else { return [] }
            defer { close(fd) }
            // Only trust a ledger whose worker still holds its exclusive lock.
            if flock(fd, LOCK_SH | LOCK_NB) == 0 || errno != EWOULDBLOCK { return [] }
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("progress.json")),
                  let progress = try? JSONDecoder().decode(Progress.self, from: data) else { return [] }
            return progress.rows.compactMap { row in
                guard row.state == "recording", let page = MediaPage.webURL(row.url) else { return nil }
                return Self(id: LiveRecordingPreview.sourceKey(row.url), title: row.code, page: page,
                            thumbnail: SourcePoster.address(row.thumbnail))
            }
        }
    }
}

private struct BatchPreviewRow: View {
    let row: BatchPreview
    @State private var discovered: String?

    var body: some View {
        HStack(spacing: 12) {
            Thumbnail(url: row.thumbnail ?? discovered, width: 82, height: 50)
            Text(row.title).terminalFont(15, weight: .semibold)
            Spacer()
            Text("批次錄製中").terminalFont(12)
        }
        .padding(12)
        .task(id: row.page) {
            if row.thumbnail == nil { discovered = await SourcePoster.fetch(row.page) }
        }
    }
}

struct LiveRecordingPreviews: View {
    @Environment(AppState.self) private var state
    @Environment(\.palette) private var palette
    let filterAllowsActive: Bool

    var body: some View {
        Group {
            if filterAllowsActive {
                let liveKeys = Set(state.livePreviews.compactMap(\.sourceKey))
                ForEach(state.batchPreviews.filter { !liveKeys.contains($0.id) }) { row in
                    BatchPreviewRow(row: row)
                }
                ForEach(state.livePreviews) { entry in
                    HStack(spacing: 12) {
                        Thumbnail(url: entry.thumbnail, width: 82, height: 50)
                        Text(entry.title).terminalFont(15, weight: .semibold).foregroundStyle(palette.text).lineLimit(2)
                        Spacer()
                        Text(entry.isRecording ? "錄製中" : "正在載入播放頁").terminalFont(12).foregroundStyle(palette.text2)
                    }
                    .padding(12)
                    .background(palette.panel)
                }
            }
        }
        .task(id: filterAllowsActive) {
            guard filterAllowsActive else { return }
            let support = state.engine.supportDir
            repeat {
                let rows = await Task.detached(priority: .utility) { BatchPreview.active(in: support) }.value
                guard !Task.isCancelled else { return }
                state.batchPreviews = rows
                try? await Task.sleep(for: .seconds(15))
            } while !Task.isCancelled
        }
    }
}
