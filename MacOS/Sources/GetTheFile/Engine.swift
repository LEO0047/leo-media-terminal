import Foundation
import Observation

/// Запуск процесса движка с потоковым чтением JSON-событий из stdout.
final class EngineJob {
    private let process = Process()
    private let lock = NSLock()
    private var buffer = Data()
    private var errTail = Data()
    private var gotEOF = false
    private var exited = false
    private var reported = false

    var onEvent: ([String: Any]) -> Void = { _ in }
    var onExit: (Int32, String) -> Void = { _, _ in }

    init(executable: URL, arguments: [String], environment: [String: String]) {
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
    }

    func start() throws {
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err

        out.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self else { return }
            if data.isEmpty {
                handle.readabilityHandler = nil
                self.lock.lock(); self.gotEOF = true; self.lock.unlock()
                self.finishIfReady()
                return
            }
            self.consume(data)
        }
        err.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self else { return }
            if data.isEmpty { handle.readabilityHandler = nil; return }
            self.lock.lock()
            self.errTail.append(data)
            if self.errTail.count > 8192 { self.errTail = self.errTail.suffix(4096) }
            self.lock.unlock()
        }
        process.terminationHandler = { [weak self] _ in
            guard let self else { return }
            self.lock.lock(); self.exited = true; self.lock.unlock()
            self.finishIfReady()
        }
        try process.run()
    }

    func terminate() {
        if process.isRunning { process.terminate() }
    }

    private func consume(_ data: Data) {
        var lines: [Data] = []
        lock.lock()
        buffer.append(data)
        while let nl = buffer.firstIndex(of: 0x0A) {
            lines.append(buffer[buffer.startIndex..<nl])
            buffer.removeSubrange(buffer.startIndex...nl)
        }
        lock.unlock()
        for line in lines {
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            DispatchQueue.main.async { self.onEvent(obj) }
        }
    }

    /// Выход сообщаем только после того, как дочитан stdout — иначе событие done могло бы прийти позже.
    private func finishIfReady() {
        lock.lock()
        guard gotEOF, exited, !reported else { lock.unlock(); return }
        reported = true
        let status = process.terminationStatus
        let tail = String(decoding: errTail, as: UTF8.self)
        lock.unlock()
        DispatchQueue.main.async { self.onExit(status, tail) }
    }
}

enum EngineError: LocalizedError {
    case notReady
    case message(String)

    var errorDescription: String? {
        switch self {
        case .notReady: return "下載引擎還沒就緒。"
        case .message(let text): return text
        }
    }
}

/// Компонент окружения: что нужно приложению и нашлось ли оно на этом Mac.
struct EnvComponent: Identifiable, Equatable {
    enum Kind: String, CaseIterable { case python, ffmpeg, js, engine }
    enum State: Equatable {
        case checking
        case ok(String)                  // где нашлось / версия
        case missing
        case installing(String, Double?) // что делаем, доля 0…1 (nil — неопределённо)
        case failed(String)
    }

    let kind: Kind
    var state: State = .checking
    var id: String { kind.rawValue }

    var title: String {
        switch kind {
        case .python: return "Python 3"
        case .ffmpeg: return "ffmpeg 和 ffprobe"
        case .js: return "JavaScript 引擎（Deno）"
        case .engine: return "yt-dlp 下載引擎"
        }
    }

    var purpose: String {
        switch kind {
        case .python: return "執行下載引擎所需的環境"
        case .ffmpeg: return "合併影音、轉換 MP3/M4A、組合 HLS 串流"
        case .js: return "部分 YouTube 格式需要 JavaScript 引擎"
        case .engine: return "App 專用的 yt-dlp 與 HLS 模組"
        }
    }

    /// Без обязательных компонентов приложение не качает; JS-движок желателен, но не обязателен.
    var required: Bool { kind != .js }

    /// Примерный объём загрузки при установке (МБ).
    var downloadMB: Int {
        switch kind {
        case .python: return 25
        case .ffmpeg: return 60
        case .js: return 45
        case .engine: return 20
        }
    }

    var isOK: Bool { if case .ok = state { return true } else { return false } }
    var isMissing: Bool {
        switch state {
        case .missing, .failed: return true
        default: return false
        }
    }
}

/// Движок загрузок: собственное Python-окружение с yt-dlp в Application Support.
/// При первом запуске проверяет окружение (Python, ffmpeg, JS-движок, yt-dlp) и одной кнопкой
/// ставит недостающее в папку приложения — без пароля администратора и без Терминала.
/// Уже установленное в системе (Homebrew) используется как есть.
@MainActor
@Observable
final class EngineManager {
    enum Status: Equatable {
        case checking
        case needsSetup
        case installing(String)
        case ready
        case failed(String)
    }

    var status: Status = .checking
    var components: [EnvComponent] = EnvComponent.Kind.allCases.map { EnvComponent(kind: $0) }
    private(set) var ytdlpVersion: String?
    private(set) var pythonVersion: String?
    private(set) var pythonPath: String?
    private(set) var ffmpegPath: String?
    private(set) var denoPath: String?
    private(set) var isUpdating = false
    private(set) var isInstalling = false
    private(set) var updateMessage: String?

    let supportDir: URL
    private var venvDir: URL { supportDir.appendingPathComponent("venv", isDirectory: true) }
    var venvPython: URL { venvDir.appendingPathComponent("bin/python3") }
    /// Инструменты, которые приложение поставило само: tools/bin (ffmpeg, ffprobe, deno), tools/python.
    var toolsDir: URL { supportDir.appendingPathComponent("tools", isDirectory: true) }
    private var toolsBin: URL { toolsDir.appendingPathComponent("bin", isDirectory: true) }
    private var bundledPython: URL { toolsDir.appendingPathComponent("python/bin/python3") }

    private static let systemPath = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
    // requests и pycryptodomex — для HLS-модуля (сегменты и AES-128), они же входят в yt-dlp[default]
    private static let packages = ["yt-dlp[default]", "yt-dlp-ejs", "requests", "pycryptodomex"]

    convenience init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let isolated = Bundle.main.object(forInfoDictionaryKey: "SeparateRecordingQueue") as? Bool == true
        let domain = isolated ? (Bundle.main.bundleIdentifier ?? "local.leo.mediaqueue") : "local.leo.mediaqueue"
        var dir = base.appendingPathComponent(domain, isDirectory: true)
        #if DEBUG
        // Самотест: своя папка данных, чтобы не трогать список загрузок рабочего приложения
        if let custom = ProcessInfo.processInfo.environment["GTF_SUPPORT_DIR"] {
            dir = URL(fileURLWithPath: custom, isDirectory: true)
        }
        #endif
        self.init(supportDir: dir)
    }

    init(supportDir: URL) {
        self.supportDir = supportDir
        try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    var isReady: Bool { status == .ready }
    var missingComponents: [EnvComponent] { components.filter(\.isMissing) }
    var missingRequired: Bool { components.contains { $0.required && $0.isMissing } }
    var missingDownloadMB: Int { missingComponents.map(\.downloadMB).reduce(0, +) }

    /// engine.py: в собранном приложении — Contents/Resources/Engine, при `swift run` — рядом с исходниками.
    var scriptURL: URL {
        if let url = Bundle.main.url(forResource: "engine", withExtension: "py", subdirectory: "Engine") {
            return url
        }
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Engine/engine.py")
    }

    private var searchPath: [String] {
        var path = Self.systemPath
        #if DEBUG
        // Самотест установки: делаем вид, что в системе ничего нет
        if ProcessInfo.processInfo.environment["GTF_IGNORE_SYSTEM_TOOLS"] != nil { path = ["/usr/bin", "/bin"] }
        #endif
        return path + [toolsBin.path]
    }

    var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = searchPath.joined(separator: ":")
        env["PYTHONIOENCODING"] = "utf-8"
        env["PYTHONUNBUFFERED"] = "1"
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        env["LC_ALL"] = "en_US.UTF-8"
        env.removeValue(forKey: "PYTHONPATH")
        env.removeValue(forKey: "PYTHONHOME")
        if let ffmpegPath { env["YTDL_FFMPEG"] = ffmpegPath }
        return env
    }

    private func which(_ name: String) -> String? {
        searchPath.map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func setState(_ kind: EnvComponent.Kind, _ state: EnvComponent.State) {
        if let i = components.firstIndex(where: { $0.kind == kind }) { components[i].state = state }
    }

    private func sourceLabel(_ path: String) -> String {
        path.hasPrefix(toolsDir.path) ? "由 App 安裝" : path
    }

    // MARK: Проверка окружения

    /// Проверка при запуске: всё на месте — работаем; чего-то нет — экран «Проверка окружения».
    func bootstrap(allowUpdate: Bool) async {
        status = .checking
        await checkEnvironment()
        if missingRequired {
            status = .needsSetup
            return
        }
        status = .ready
        if allowUpdate, shouldAutoUpdate { await update(silent: true) }
    }

    func checkEnvironment() async {
        for kind in EnvComponent.Kind.allCases { setState(kind, .checking) }

        if let python = await findBasePython() {
            pythonPath = python.path
            setState(.python, .ok("\(python.version) · \(sourceLabel(python.path))"))
        } else {
            pythonPath = nil
            setState(.python, .missing)
        }

        if let ff = which("ffmpeg"), which("ffprobe") != nil {
            ffmpegPath = ff
            setState(.ffmpeg, .ok(sourceLabel(ff)))
        } else {
            ffmpegPath = nil
            setState(.ffmpeg, .missing)
        }

        if let js = which("deno") ?? which("node") ?? which("bun") {
            denoPath = js
            setState(.js, .ok(sourceLabel(js)))
        } else {
            denoPath = nil
            setState(.js, .missing)
        }

        if await readVersion() {
            setState(.engine, .ok("yt-dlp \(ytdlpVersion ?? "")"))
        } else {
            setState(.engine, .missing)
        }
    }

    /// Одна кнопка: ставим всё недостающее по порядку. Python нужен до движка, остальное независимо.
    func installMissing() async {
        guard !isInstalling else { return }
        isInstalling = true
        defer { isInstalling = false }
        status = .installing("正在安裝缺少的元件…")
        try? FileManager.default.createDirectory(at: toolsBin, withIntermediateDirectories: true)

        for c in missingComponents where c.kind != .engine {
            do {
                switch c.kind {
                case .python: try await installPython()
                case .ffmpeg: try await installFFmpeg()
                case .js: try await installDeno()
                case .engine: break
                }
            } catch {
                setState(c.kind, .failed(error.localizedDescription))
            }
        }
        await checkEnvironment()
        if components.first(where: { $0.kind == .engine })?.isMissing == true, pythonPath != nil {
            await installEngine()
        }
        await checkEnvironment()
        status = missingRequired ? .needsSetup : .ready
    }

    /// Пересоздать окружение yt-dlp с нуля (кнопка в настройках или сломанный venv после обновления Python).
    func install() async {
        status = .installing("正在重新安裝引擎…")
        await checkEnvironment()
        await installEngine()
        await checkEnvironment()
        status = missingRequired ? .needsSetup : .ready
    }

    private func installEngine() async {
        guard let python = pythonPath else {
            setState(.engine, .failed("請先安裝 Python"))
            return
        }
        // Удаляем только собственное окружение приложения — пользовательских файлов тут нет.
        try? FileManager.default.removeItem(at: venvDir)

        setState(.engine, .installing("正在建立 Python 環境…", nil))
        let venv = await Self.collect(URL(fileURLWithPath: python), ["-m", "venv", venvDir.path], env: environment)
        guard venv.status == 0 else {
            setState(.engine, .failed("無法建立環境。" + venv.errorLine))
            return
        }
        setState(.engine, .installing("正在安裝 yt-dlp 和模組…", nil))
        let pip = await Self.collect(venvPython, ["-m", "pip", "install", "-q", "--disable-pip-version-check",
                                                  "--upgrade"] + Self.packages, env: environment)
        guard pip.status == 0 else {
            setState(.engine, .failed("無法安裝 yt-dlp，請檢查網路。" + pip.errorLine))
            return
        }
        UserDefaults.standard.set(Date(), forKey: "engineUpdatedAt")
    }

    // MARK: Установщики (в папку приложения, без прав администратора)

    private var arch: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }

    /// Python: официальные сборки python-build-standalone (Astral) — распаковал и работает.
    private func installPython() async throws {
        setState(.python, .installing("正在查找最新安裝檔…", nil))
        let api = URL(string: "https://api.github.com/repos/astral-sh/python-build-standalone/releases/latest")!
        let (data, _) = try await URLSession.shared.data(from: api)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let assets = json?["assets"] as? [[String: Any]] ?? []
        let target = arch == "arm64" ? "aarch64" : "x86_64"
        let pattern = #"^cpython-3\.13\.\d+\+\d+-"# + target + #"-apple-darwin-install_only(_stripped)?\.tar\.gz$"#
        guard let asset = assets.first(where: { ($0["name"] as? String)?.range(of: pattern, options: .regularExpression) != nil }),
              let link = asset["browser_download_url"] as? String, let url = URL(string: link) else {
            throw EngineError.message("找不到適用於這台 Mac 的 Python")
        }
        let archive = try await download(url, kind: .python, label: "正在下載 Python")
        setState(.python, .installing("正在解壓縮…", nil))
        try? FileManager.default.removeItem(at: toolsDir.appendingPathComponent("python"))
        let r = await Self.collect(URL(fileURLWithPath: "/usr/bin/tar"), ["-xzf", archive.path, "-C", toolsDir.path], env: environment)
        try? FileManager.default.removeItem(at: archive)
        guard r.status == 0, FileManager.default.isExecutableFile(atPath: bundledPython.path) else {
            throw EngineError.message("無法解壓縮 Python。" + r.errorLine)
        }
    }

    /// ffmpeg + ffprobe: подписанные статические сборки ffmpeg.martin-riedl.de (официальных для macOS нет).
    private func installFFmpeg() async throws {
        let platform = arch == "arm64" ? "arm64" : "amd64"
        for (i, tool) in ["ffmpeg", "ffprobe"].enumerated() {
            let url = URL(string: "https://ffmpeg.martin-riedl.de/redirect/latest/macos/\(platform)/release/\(tool).zip")!
            let zip = try await download(url, kind: .ffmpeg, label: "正在下載 \(tool)（\(i + 1)/2）")
            try await unzip(zip, kind: .ffmpeg)
            try? FileManager.default.removeItem(at: zip)
        }
        try verifyExecutable("ffmpeg")
        try verifyExecutable("ffprobe")
    }

    /// deno: официальный релиз с GitHub.
    private func installDeno() async throws {
        let target = arch == "arm64" ? "aarch64" : "x86_64"
        let url = URL(string: "https://github.com/denoland/deno/releases/latest/download/deno-\(target)-apple-darwin.zip")!
        let zip = try await download(url, kind: .js, label: "正在下載 Deno")
        try await unzip(zip, kind: .js)
        try? FileManager.default.removeItem(at: zip)
        try verifyExecutable("deno")
    }

    private func unzip(_ zip: URL, kind: EnvComponent.Kind) async throws {
        setState(kind, .installing("正在解壓縮…", nil))
        let r = await Self.collect(URL(fileURLWithPath: "/usr/bin/ditto"), ["-x", "-k", zip.path, toolsBin.path], env: environment)
        guard r.status == 0 else { throw EngineError.message("無法解壓縮。" + r.errorLine) }
    }

    private func verifyExecutable(_ name: String) throws {
        let path = toolsBin.appendingPathComponent(name).path
        guard FileManager.default.fileExists(atPath: path) else { throw EngineError.message("壓縮檔內沒有 \(name)") }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    private func download(_ url: URL, kind: EnvComponent.Kind, label: String) async throws -> URL {
        setState(kind, .installing(label + "…", 0))
        let file = try await FileDownloader.fetch(url) { [weak self] done, total in
            Task { @MainActor in
                guard let self else { return }
                let mb = String(format: "%.0f", Double(done) / 1_048_576)
                if total > 0 {
                    let all = String(format: "%.0f", Double(total) / 1_048_576)
                    self.setState(kind, .installing("\(label) · \(mb) / \(all) MB", Double(done) / Double(total)))
                } else {
                    self.setState(kind, .installing("\(label) · \(mb) MB", nil))
                }
            }
        }
        return file
    }

    private var shouldAutoUpdate: Bool {
        guard let last = UserDefaults.standard.object(forKey: "engineUpdatedAt") as? Date else { return true }
        return Date().timeIntervalSince(last) > 12 * 3600
    }

    /// Обновить yt-dlp и JS-солвер: сайты часто меняются, старый yt-dlp перестаёт качать.
    func update(silent: Bool = false) async {
        guard isReady, !isUpdating else { return }
        isUpdating = true
        updateMessage = silent ? nil : "正在檢查更新…"
        let before = ytdlpVersion
        let pip = await Self.collect(venvPython, ["-m", "pip", "install", "-q", "--disable-pip-version-check",
                                                  "--upgrade"] + Self.packages, env: environment)
        _ = await readVersion()
        isUpdating = false
        if pip.status == 0 {
            UserDefaults.standard.set(Date(), forKey: "engineUpdatedAt")
            setState(.engine, .ok("yt-dlp \(ytdlpVersion ?? "")"))
            if before != ytdlpVersion, let v = ytdlpVersion {
                updateMessage = "yt-dlp 已更新至 \(v)"
            } else {
                updateMessage = silent ? nil : "已是最新版本"
            }
        } else if !silent {
            updateMessage = "更新失敗，請檢查網路。"
        }
    }

    private func readVersion() async -> Bool {
        guard FileManager.default.isExecutableFile(atPath: venvPython.path) else { return false }
        let r = await Self.collect(venvPython, ["-I", scriptURL.path, "version"], env: environment)
        guard r.status == 0,
              let obj = try? JSONSerialization.jsonObject(with: r.out) as? [String: Any],
              let v = obj["yt_dlp"] as? String else { return false }
        ytdlpVersion = v
        pythonVersion = obj["python"] as? String
        return true
    }

    private func findBasePython() async -> (path: String, version: String)? {
        var candidates: [String] = []
        for dir in searchPath where dir != "/usr/bin" {
            candidates.append("\(dir)/python3")
            for minor in stride(from: 15, through: 10, by: -1) { candidates.append("\(dir)/python3.\(minor)") }
        }
        candidates.append(bundledPython.path)
        // /usr/bin/python3 без Command Line Tools вызывает окно установки — трогаем, только если они есть
        if searchPath.contains("/usr/bin"),
           FileManager.default.fileExists(atPath: "/Library/Developer/CommandLineTools/usr/bin/python3") {
            candidates.append("/usr/bin/python3")
        }
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            let r = await Self.collect(URL(fileURLWithPath: path),
                                       ["-c", "import sys; print(sys.version_info >= (3, 10), sys.version.split()[0])"],
                                       env: environment)
            let out = String(decoding: r.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
            if r.status == 0, out.count == 2, out[0] == "True" {
                return (path, String(out[1]))
            }
        }
        return nil
    }

    // MARK: Разведка ссылки

    func inspect(_ url: String, headers: HLSHeaders? = nil) async throws -> InspectResult {
        guard isReady else { throw EngineError.notReady }
        var args = ["-I", scriptURL.path, "inspect", url]
        if let headers { args += headers.arguments }
        let r = await Self.collect(venvPython, args, env: environment)
        let line = r.out.split(separator: 0x0A).last.map { Data($0) } ?? Data()
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            throw EngineError.message(r.status == 0 ? "下載引擎未回傳結果。" : r.errorLine)
        }
        if (obj["event"] as? String) == "error" {
            throw EngineError.message(obj["message"] as? String ?? "無法讀取網址")
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let payload = try decoder.decode(InspectPayload.self, from: line)
        if payload.kind == "playlist" {
            return .playlist(Batch(title: payload.title ?? "播放清單", uploader: payload.uploader ?? "",
                                   url: payload.url ?? url, thumbnail: payload.thumbnail,
                                   source: .playlist, entries: payload.entries ?? []))
        }
        return .video(try decoder.decode(VideoInfo.self, from: line))
    }

    // MARK: Процессы

    struct Collected {
        let status: Int32
        let out: Data
        let err: Data
        var errorLine: String {
            let text = String(decoding: err, as: UTF8.self)
            let lines = text.split(separator: "\n").map(String.init).filter { !$0.hasPrefix("WARNING") }
            return lines.last ?? "結束代碼 \(status)"
        }
    }

    nonisolated static func collect(_ exe: URL, _ args: [String], env: [String: String]) async -> Collected {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = exe
                p.arguments = args
                p.environment = env
                p.standardInput = FileHandle.nullDevice
                let o = Pipe(), e = Pipe()
                p.standardOutput = o
                p.standardError = e
                do { try p.run() } catch {
                    cont.resume(returning: Collected(status: -1, out: Data(), err: Data(error.localizedDescription.utf8)))
                    return
                }
                let box = DataBox()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global().async {
                    box.data = e.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                let out = o.fileHandleForReading.readDataToEndOfFile()
                group.wait()
                p.waitUntilExit()
                cont.resume(returning: Collected(status: p.terminationStatus, out: out, err: box.data))
            }
        }
    }
}

private final class DataBox: @unchecked Sendable {
    var data = Data()
}

/// Загрузка файла с прогрессом (URLSessionDownloadDelegate) во временную папку.
final class FileDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private var continuation: CheckedContinuation<URL, Error>?
    private let progress: (Int64, Int64) -> Void
    private var lastReport = Date.distantPast

    private init(progress: @escaping (Int64, Int64) -> Void) {
        self.progress = progress
    }

    static func fetch(_ url: URL, progress: @escaping (Int64, Int64) -> Void) async throws -> URL {
        let loader = FileDownloader(progress: progress)
        let session = URLSession(configuration: .ephemeral, delegate: loader, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await withCheckedThrowingContinuation { cont in
            loader.continuation = cont
            session.downloadTask(with: url).resume()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard Date().timeIntervalSince(lastReport) > 0.2 else { return }
        lastReport = Date()
        progress(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // Временный файл URLSession исчезает после возврата — переносим к себе
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 200
        guard (200..<300).contains(status) else {
            continuation?.resume(throwing: EngineError.message("伺服器回應 \(status)"))
            continuation = nil
            return
        }
        let name = downloadTask.response?.suggestedFilename ?? location.lastPathComponent
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-" + name)
        do {
            try FileManager.default.moveItem(at: location, to: dest)
            continuation?.resume(returning: dest)
        } catch {
            continuation?.resume(throwing: error)
        }
        continuation = nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        continuation?.resume(throwing: EngineError.message("下載未完成。\(error.localizedDescription)"))
        continuation = nil
    }
}
