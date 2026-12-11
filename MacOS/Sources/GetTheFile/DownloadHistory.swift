import Darwin
import Foundation

/// Desktop and windowless recorders share this file. Lock a separate inode because
/// each write atomically replaces history.json.
struct DownloadHistory {
    let directory: URL
    private var file: URL { directory.appendingPathComponent("history.json") }

    func read() throws -> [HistoryEntry] {
        do {
            return try JSONDecoder().decode([HistoryEntry].self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    func record(_ items: [DownloadItem], matchPublishedFile: Bool = false) throws -> [HistoryEntry] {
        try update { entries in
            for item in items where item.status == .done {
                let entry = HistoryEntry(completed: item)
                let exists = entries.contains { old in
                    if old.id == entry.id { return true }
                    guard let path = entry.filePath, old.filePath == path, old.url == entry.url else { return false }
                    if matchPublishedFile { return true }
                    // Older history rows used independent UUIDs and sampled Date() again.
                    return item.historyRecorded == nil && abs(old.date.timeIntervalSince(entry.date)) < 1
                }
                if !exists { entries.append(entry) }
            }
            entries.sort { $0.date > $1.date }
            if entries.count > 1000 { entries.removeLast(entries.count - 1000) }
        }
    }

    func remove(_ ids: Set<UUID>) throws -> [HistoryEntry] {
        try update { $0.removeAll { ids.contains($0.id) } }
    }

    private func update(_ mutate: (inout [HistoryEntry]) -> Void) throws -> [HistoryEntry] {
        let fd = open(directory.appendingPathComponent("history.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            if errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        var entries = try read()
        let before = entries
        mutate(&entries)
        if entries != before {
            try JSONEncoder().encode(entries).write(to: file, options: .atomic)
        }
        return entries
    }
}
