import Foundation

/// Во что сохраняем: два видеоконтейнера и два аудио.
enum OutputFormat: String, Codable, CaseIterable, Identifiable {
    case mp4, webm, mp3, m4a

    var id: String { rawValue }
    var title: String { rawValue.uppercased() }
    var isAudio: Bool { self == .mp3 || self == .m4a }

    var symbol: String {
        switch self {
        case .mp4: return "play.rectangle.fill"
        case .webm: return "play.square.stack.fill"
        case .mp3: return "music.note"
        case .m4a: return "waveform"
        }
    }

    var caption: String {
        switch self {
        case .mp4: return "影片"
        case .webm: return "影片"
        case .mp3: return "音訊"
        case .m4a: return "音訊"
        }
    }
}

struct Quality: Codable, Hashable, Identifiable {
    let height: Int
    let label: String
    let badge: String
    let size: Int64?
    let fps: Double?
    /// Номер варианта в master-плейлисте HLS (у YouTube нет — там выбор по высоте).
    var variant: Int? = nil
    var id: Int { variant.map { 100_000 + $0 } ?? height }
}

/// Заголовки для HLS-серверов, которые без них отвечают 403.
struct HLSHeaders: Codable, Equatable {
    var referer = ""
    var cookies = ""
    var baseURL = ""

    var isEmpty: Bool { referer.isEmpty && cookies.isEmpty && baseURL.isEmpty }

    var arguments: [String] {
        var args: [String] = []
        let r = referer.trimmingCharacters(in: .whitespaces)
        let c = cookies.trimmingCharacters(in: .whitespaces)
        let b = baseURL.trimmingCharacters(in: .whitespaces)
        if !r.isEmpty { args += ["--referer", r] }
        if !c.isEmpty { args += ["--cookies", c] }
        if !b.isEmpty { args += ["--base-url", b] }
        return args
    }
}

/// Сведения об одиночном видео (ответ `engine.py inspect`).
struct VideoInfo: Codable, Equatable {
    let id: String?
    let title: String
    let uploader: String
    let extractor: String
    let duration: Double?
    let views: Int64?
    let thumbnail: String?
    let url: String
    let qualities: [Quality]
    let audioSize: Int64?
    let hasAudio: Bool
    let isLive: Bool
    var hls: Bool? = nil
    var encrypted: Bool? = nil
    /// Прямая ссылка на файл (не страница с видео): размер, тип, умеет ли сервер докачку и сколько потоков.
    var file: Bool? = nil
    var size: Int64? = nil
    var mime: String? = nil
    var resumable: Bool? = nil
    var threads: Int? = nil

    var isHLS: Bool { hls == true }
    var isFile: Bool { file == true }

    var bestBadge: String? {
        qualities.first.map { $0.badge.isEmpty ? "\($0.height)p" : $0.badge }
    }
}

struct PlaylistEntry: Codable, Identifiable, Hashable {
    let id: String
    let title: String
    let url: String
    let duration: Double?
    let uploader: String?
    let thumbnail: String?
}

/// Плейлист или список ссылок из файла — выбор элементов и пакетное скачивание.
struct Batch: Identifiable, Equatable {
    enum Source: Equatable { case playlist, file(String), pasted }

    let id = UUID()
    let title: String
    let uploader: String
    let url: String?
    let thumbnail: String?
    let source: Source
    var entries: [PlaylistEntry]

    var isPlaylist: Bool { source == .playlist }
}

enum InspectResult {
    case video(VideoInfo)
    case playlist(Batch)
}

/// Ответ движка при разведке: тип определяется полем kind.
struct InspectPayload: Decodable {
    let kind: String
    let id: String?
    let title: String?
    let uploader: String?
    let url: String?
    let thumbnail: String?
    let entries: [PlaylistEntry]?
}

// MARK: - Загрузки

enum DownloadStatus: String, Codable {
    case queued, running, paused, done, failed

    var isActive: Bool { self == .queued || self == .running }
}

struct DownloadItem: Identifiable, Codable, Equatable {
    var id = UUID()
    var url: String
    var title: String
    var thumbnail: String?
    var uploader: String = ""
    var extractor: String = ""
    var duration: Double?
    var format: OutputFormat
    /// Потолок высоты кадра; 0 — максимальное качество.
    var height: Int
    var directory: String
    var playlistTitle: String?
    var variant: Int?
    var isHLS = false
    /// Любой файл по прямой ссылке — качается движком direct.py. Optional: старые downloads.json без этого поля.
    var file: Bool?
    var customName: String?
    var headers: HLSHeaders?

    var status: DownloadStatus = .queued
    var downloadedBytes: Int64 = 0
    var totalBytes: Int64 = 0
    var expectedSize: Int64?
    var speed: Double?
    var eta: Double?
    var stage: String?
    var note: String?
    var filePath: String?
    var fileSize: Int64?
    var error: String?
    var tempFiles: [String] = []
    var createdAt = Date()
    var finishedAt: Date?
    var historyRecorded: Bool?

    var needsHistory: Bool {
        status == .done && (historyRecorded == false || (historyRecorded == nil && extractor == "播放器錄製"))
    }

    var progress: Double {
        if status == .done { return 1 }
        guard totalBytes > 0 else { return 0 }
        return min(Double(downloadedBytes) / Double(totalBytes), 1)
    }

    var isFile: Bool { file == true }

    var qualityLabel: String {
        if isFile { return "檔案" }
        if format.isAudio { return format.title }
        if isHLS, height == 0 { return "HLS" }
        return height > 0 ? "\(height)p" : "最高"
    }

    var sizeLabel: String? {
        if let fileSize { return Fmt.bytes(fileSize) }
        if totalBytes > 0 { return Fmt.bytes(totalBytes) }
        if let expectedSize, expectedSize > 0 { return "~" + Fmt.bytes(expectedSize) }
        return nil
    }
}

/// Запись истории — остаётся, даже когда загрузку убрали из списка.
struct HistoryEntry: Identifiable, Codable, Equatable {
    var id = UUID()
    var title: String
    var url: String
    var thumbnail: String?
    var uploader: String
    var duration: Double?
    var format: OutputFormat
    var qualityLabel: String
    var filePath: String?
    var fileSize: Int64?
    var date: Date
}

extension HistoryEntry {
    init(completed item: DownloadItem) {
        self.init(id: item.id, title: item.title, url: item.url, thumbnail: item.thumbnail,
                  uploader: item.uploader, duration: item.duration, format: item.format,
                  qualityLabel: item.qualityLabel, filePath: item.filePath,
                  fileSize: item.fileSize, date: item.finishedAt ?? item.createdAt)
    }
}

// MARK: - Форматирование

enum Fmt {
    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useKB, .useMB, .useGB]
        return f
    }()

    static func bytes(_ value: Int64) -> String {
        byteFormatter.string(fromByteCount: value)
    }

    static func speed(_ bytesPerSecond: Double) -> String {
        byteFormatter.string(fromByteCount: Int64(bytesPerSecond)) + "/秒"
    }

    static func duration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    static func threads(_ n: Int) -> String {
        "\(n) 個連線"
    }

    static func eta(_ seconds: Double) -> String {
        " 剩餘 " + duration(seconds)
    }

    static func day(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) { return "今天" }
        if cal.isDateInYesterday(date) { return "昨天" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_Hant_TW")
        f.dateFormat = cal.isDate(date, equalTo: Date(), toGranularity: .year) ? "M月d日" : "yyyy年M月d日"
        return f.string(from: date)
    }

    static func time(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }

    /// Имя площадки для строки метаданных.
    static func site(_ extractor: String, url: String) -> String {
        let e = extractor.lowercased()
        if e == "hls" || LinkParser.isHLS(url) { return "HLS 串流" }
        if e == "file" { return URL(string: url)?.host?.replacingOccurrences(of: "www.", with: "") ?? "檔案" }
        if e.contains("youtube") || url.contains("youtu") { return "YouTube" }
        if e.contains("tiktok") { return "TikTok" }
        if e.contains("instagram") { return "Instagram" }
        if e.contains("facebook") { return "Facebook" }
        if e.contains("vimeo") { return "Vimeo" }
        if !extractor.isEmpty && e != "generic" { return extractor }
        return URL(string: url)?.host?.replacingOccurrences(of: "www.", with: "") ?? "網址"
    }
}

// MARK: - Разбор ввода (как в getfile.py)

enum LinkParser {
    /// Ссылка или файл HLS-плейлиста (.m3u8).
    static func isHLS(_ source: String) -> Bool {
        let s = source.lowercased()
        return s.contains(".m3u8") || s.hasSuffix(".m3u")
    }

    private static let urlRegex = try! NSRegularExpression(pattern: #"https?://[^\s<>"'\)\]]+"#, options: .caseInsensitive)

    /// Все http(s)-ссылки из текста, без дублей, в исходном порядке.
    static func urls(in text: String) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        let range = NSRange(text.startIndex..., in: text)
        for match in urlRegex.matches(in: text, range: range) {
            guard let r = Range(match.range, in: text) else { continue }
            var url = String(text[r])
            while let last = url.last, ").,;'\"".contains(last) { url.removeLast() }
            if seen.insert(url).inserted { result.append(url) }
        }
        return result
    }

    /// Ссылки из текстового файла: по одной в строке, строки с # и пустые — мимо.
    static func links(fromFile path: String) -> [String] {
        guard let data = FileManager.default.contents(atPath: path) else { return [] }
        let text = String(decoding: data, as: UTF8.self)
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        var seen = Set<String>()
        var result: [String] = []
        for line in lines {
            guard let url = urls(in: line).first, seen.insert(url).inserted else { continue }
            result.append(url)
        }
        return result
    }

    /// Похоже ли на путь к существующему файлу (снимаем кавычки и экранирование drag&drop).
    static func filePath(from raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.lowercased().hasPrefix("http") else { return nil }
        if text.hasPrefix("file://"), let url = URL(string: text) { text = url.path }
        if text.count >= 2, let f = text.first, f == text.last, f == "'" || f == "\"" {
            text = String(text.dropFirst().dropLast())
        } else {
            text = text.replacingOccurrences(of: #"\\(.)"#, with: "$1", options: .regularExpression)
        }
        text = (text as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: text, isDirectory: &isDir) && !isDir.boolValue ? text : nil
    }

    /// '' / 'all' → все; '1,3,5-7' → [0,2,4,5,6] (0-based), как parse_selection в CLI.
    static func selection(_ text: String, count n: Int) -> [Int] {
        let t = text.trimmingCharacters(in: .whitespaces).lowercased()
        if ["", "all", "全部", "*", "a"].contains(t) { return Array(0..<n) }
        var picked = Set<Int>()
        for part in t.split(whereSeparator: { $0 == "," || $0 == " " }) {
            let bits = part.split(separator: "-", maxSplits: 1).map(String.init)
            if bits.count == 2, let a = Int(bits[0]), let b = Int(bits[1]), a <= b {
                for i in a...b where (1...n).contains(i) { picked.insert(i - 1) }
            } else if let i = Int(part), (1...max(n, 1)).contains(i), i <= n {
                picked.insert(i - 1)
            }
        }
        return picked.sorted()
    }

    /// Безопасное имя папки для плейлиста.
    static func folderName(_ title: String) -> String {
        let bad = CharacterSet(charactersIn: "/:\\?%*|\"<>").union(.newlines).union(.controlCharacters)
        let cleaned = title.components(separatedBy: bad).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return cleaned.isEmpty ? "播放清單" : String(cleaned.prefix(80))
    }
}
