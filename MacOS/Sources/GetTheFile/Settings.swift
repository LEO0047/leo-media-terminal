import Foundation
import Observation

enum ThemeMode: String, CaseIterable, Identifiable {
    case dark, light, system
    var id: String { rawValue }
    var title: String {
        switch self {
        case .dark: return "深色"
        case .light: return "淺色"
        case .system: return "跟隨系統"
        }
    }
}

enum InterfaceTextSize: String, CaseIterable, Identifiable {
    case standard, large, extraLarge
    var id: Self { self }

    var title: String {
        switch self {
        case .standard: return "標準"
        case .large: return "大"
        case .extraLarge: return "特大"
        }
    }

    var extraPoints: CGFloat {
        switch self {
        case .standard: return 0
        case .large: return 4
        case .extraLarge: return 7
        }
    }
}

/// Настройки приложения — в UserDefaults, без Связки ключей (секретов здесь нет).
@MainActor
@Observable
final class AppSettings {
    private let d = UserDefaults.standard

    static let defaultDownloadDirectory = "/Volumes/Transcend/下載"
    var downloadDirectory: String { didSet { d.set(downloadDirectory, forKey: "downloadDirectory") } }
    var playlistSubfolder: Bool { didSet { d.set(playlistSubfolder, forKey: "playlistSubfolder") } }
    /// Высота по умолчанию; 0 — максимальная.
    var defaultHeight: Int { didSet { d.set(defaultHeight, forKey: "defaultHeight") } }
    var defaultFormat: OutputFormat { didSet { d.set(defaultFormat.rawValue, forKey: "defaultFormat") } }
    var audioBitrate: Int { didSet { d.set(audioBitrate, forKey: "audioBitrate") } }
    var quickTimeCompatible: Bool { didSet { d.set(quickTimeCompatible, forKey: "quickTimeCompatible") } }
    var maxConcurrent: Int { didSet { d.set(maxConcurrent, forKey: "maxConcurrent") } }
    /// Потоков на одну загрузку: куски файла по HTTP Range, сегменты HLS, фрагменты DASH у yt-dlp.
    var threadsPerDownload: Int { didSet { d.set(threadsPerDownload, forKey: "threadsPerDownload") } }
    var notifyOnFinish: Bool { didSet { d.set(notifyOnFinish, forKey: "notifyOnFinish") } }
    var autoUpdateEngine: Bool { didSet { d.set(autoUpdateEngine, forKey: "autoUpdateEngine") } }
    var interfaceTextSize: InterfaceTextSize { didSet { d.set(interfaceTextSize.rawValue, forKey: "interfaceTextSize") } }
    var theme: ThemeMode { didSet { d.set(theme.rawValue, forKey: "theme") } }

    init() {
        downloadDirectory = d.string(forKey: "downloadDirectory") ?? Self.defaultDownloadDirectory
        playlistSubfolder = d.object(forKey: "playlistSubfolder") as? Bool ?? false
        defaultHeight = d.object(forKey: "defaultHeight") as? Int ?? 0
        defaultFormat = OutputFormat(rawValue: d.string(forKey: "defaultFormat") ?? "") ?? .mp4
        audioBitrate = d.object(forKey: "audioBitrate") as? Int ?? 192
        quickTimeCompatible = d.object(forKey: "quickTimeCompatible") as? Bool ?? true
        maxConcurrent = d.object(forKey: "maxConcurrent") as? Int ?? 1
        threadsPerDownload = d.object(forKey: "threadsPerDownload") as? Int ?? 4
        notifyOnFinish = d.object(forKey: "notifyOnFinish") as? Bool ?? true
        autoUpdateEngine = d.object(forKey: "autoUpdateEngine") as? Bool ?? false
        interfaceTextSize = InterfaceTextSize(rawValue: d.string(forKey: "interfaceTextSize") ?? "") ?? .large
        theme = ThemeMode(rawValue: d.string(forKey: "theme") ?? "") ?? .dark
    }

    var downloadFolderName: String {
        let name = (downloadDirectory as NSString).lastPathComponent
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path
        return downloadDirectory == downloads ? "下載" : name
    }

    static let heightOptions: [(Int, String)] = [
        (0, "最高可用畫質"), (2160, "4K (2160p)"), (1440, "2K (1440p)"),
        (1080, "Full HD (1080p)"), (720, "HD (720p)"), (480, "SD (480p)"), (360, "360p"),
    ]
}
