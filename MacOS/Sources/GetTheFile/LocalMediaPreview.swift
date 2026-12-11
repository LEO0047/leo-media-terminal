import AVFoundation
import Darwin
import ImageIO
import UniformTypeIdentifiers

struct LocalMediaPreviewRequest: Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case poster, stills

        var maximumSize: Int { self == .poster ? 192 : 640 }
        var samples: [Double] { self == .poster ? [0.5] : [0.1, 0.5, 0.9] }
    }

    let path: String
    let ffmpegPath: String?
    let kind: Kind

    static func isVideoCandidate(_ path: String) -> Bool {
        let suffix = URL(fileURLWithPath: path).pathExtension.lowercased()
        // Some of these containers need FFmpeg even on recent macOS versions.
        let containers = ["mkv", "webm", "ts", "mts", "m2ts", "avi", "flv", "wmv", "ogv"]
        return containers.contains(suffix) || UTType(filenameExtension: suffix)?.conforms(to: .movie) == true
    }
}

struct LocalMediaFrame: Sendable {
    let image: CGImage
    let seconds: Double
}

enum LocalMediaPreview: Sendable {
    case frames([LocalMediaFrame?])
    case missing
    case unavailable

    var poster: LocalMediaFrame? {
        guard case .frames(let frames) = self else { return nil }
        return frames.compactMap { $0 }.first
    }
}

actor LocalMediaPreviewStore {
    static let shared = LocalMediaPreviewStore()

    typealias Decoder = @Sendable (LocalMediaPreviewRequest) async -> LocalMediaPreview

    private struct FileStamp: Hashable {
        let device: Int32
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanos: Int

        init?(path: String) {
            var info = stat()
            guard fstatat(AT_FDCWD, path, &info, 0) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else { return nil }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanos = info.st_mtimespec.tv_nsec
        }
    }

    private struct Key: Hashable {
        let file: FileStamp
        let kind: LocalMediaPreviewRequest.Kind
        let ffmpegPath: String?
    }

    private final class CacheKey: NSObject {
        let value: Key
        init(_ value: Key) { self.value = value }
        override var hash: Int { value.hashValue }
        override func isEqual(_ object: Any?) -> Bool { (object as? CacheKey)?.value == value }
    }

    private final class CachedPreview {
        let value: LocalMediaPreview
        init(_ value: LocalMediaPreview) { self.value = value }
    }

    private struct Job {
        let request: LocalMediaPreviewRequest
        var waiters: [UUID: CheckedContinuation<LocalMediaPreview, Never>] = [:]
    }

    private let parallelism: Int
    private let decoder: Decoder
    private let cache = NSCache<CacheKey, CachedPreview>()
    private var jobs: [Key: Job] = [:]
    private var pending: [Key] = []
    private var running: Set<Key> = []

    init(parallelism: Int = 2, decoder: @escaping Decoder = { await LocalMediaFrameExtractor.preview($0) }) {
        self.parallelism = max(1, parallelism)
        self.decoder = decoder
        cache.countLimit = 120
        cache.totalCostLimit = 24 * 1024 * 1024
    }

    func load(_ request: LocalMediaPreviewRequest) async -> LocalMediaPreview {
        guard LocalMediaPreviewRequest.isVideoCandidate(request.path), !Task.isCancelled else { return .unavailable }
        guard let file = FileStamp(path: request.path) else { return .missing }
        let key = Key(file: file, kind: request.kind, ffmpegPath: request.ffmpegPath)
        if let existing = cache.object(forKey: CacheKey(key)) { return existing.value }

        let waiter = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if jobs[key] == nil {
                    jobs[key] = Job(request: request)
                    pending.append(key)
                }
                jobs[key]?.waiters[waiter] = continuation
                schedule()
            }
        } onCancel: {
            Task { await self.cancel(waiter: waiter, key: key) }
        }
    }

    private func cancel(waiter: UUID, key: Key) {
        jobs[key]?.waiters.removeValue(forKey: waiter)?.resume(returning: .unavailable)
        // An already running decode fills the cache so a row scrolled back into view can reuse it.
        if jobs[key]?.waiters.isEmpty == true, !running.contains(key) {
            jobs.removeValue(forKey: key)
            pending.removeAll { $0 == key }
        }
    }

    private func schedule() {
        while running.count < parallelism,
              let index = pending.firstIndex(where: { $0.kind == .stills }) ?? pending.indices.first {
            let key = pending.remove(at: index)
            guard let job = jobs[key] else { continue }
            running.insert(key)
            let decoder = decoder
            Task.detached(priority: .utility) {
                let preview = await decoder(job.request)
                await self.finished(key: key, preview: preview)
            }
        }
    }

    private func finished(key: Key, preview: LocalMediaPreview) {
        running.remove(key)
        guard let job = jobs.removeValue(forKey: key) else {
            schedule()
            return
        }
        let currentFile = FileStamp(path: job.request.path)
        let delivered: LocalMediaPreview
        if currentFile == key.file {
            delivered = preview
            let cost: Int
            switch preview {
            case .frames(let frames):
                cost = frames.compactMap { $0 }.reduce(0) { $0 + $1.image.bytesPerRow * $1.image.height }
            case .missing, .unavailable:
                cost = 0
            }
            cache.setObject(CachedPreview(preview), forKey: CacheKey(key), cost: cost)
        } else {
            delivered = currentFile == nil ? .missing : .unavailable
        }
        for waiter in job.waiters.values { waiter.resume(returning: delivered) }
        schedule()
    }
}

private enum LocalMediaFrameExtractor {
    static func preview(_ request: LocalMediaPreviewRequest) async -> LocalMediaPreview {
        let native = await avFoundation(request)
        if native.allSatisfy({ $0 != nil }) || request.ffmpegPath == nil {
            return result(native)
        }
        let fallback = tools(request, missing: native.map { $0 == nil })
        return result(zip(native, fallback).map { $0 ?? $1 })
    }

    private static func result(_ frames: [LocalMediaFrame?]) -> LocalMediaPreview {
        frames.contains { $0 != nil } ? .frames(frames) : .unavailable
    }

    private static func avFoundation(_ request: LocalMediaPreviewRequest) async -> [LocalMediaFrame?] {
        let asset = AVURLAsset(url: URL(fileURLWithPath: request.path))
        let fractions = request.kind.samples
        guard let duration = try? await asset.load(.duration),
              duration.seconds.isFinite, duration.seconds > 0,
              let tracks = try? await asset.loadTracks(withMediaType: .video), !tracks.isEmpty else {
            return fractions.map { _ in nil }
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        let max = request.kind.maximumSize
        generator.maximumSize = CGSize(width: max, height: max)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero

        var frames: [LocalMediaFrame?] = []
        for fraction in fractions {
            let target = CMTime(seconds: fraction * duration.seconds, preferredTimescale: 600)
            let still = try? await generator.image(at: target)
            frames.append(still.map { LocalMediaFrame(image: $0.image, seconds: $0.actualTime.seconds) })
        }
        return frames
    }

    private struct Probe: Decodable {
        struct FileFormat: Decodable { let duration: String? }
        let format: FileFormat?
    }

    private static func tools(_ request: LocalMediaPreviewRequest, missing: [Bool]) -> [LocalMediaFrame?] {
        let fractions = request.kind.samples
        guard let ffmpegPath = request.ffmpegPath else { return fractions.map { _ in nil } }
        let ffmpeg = URL(fileURLWithPath: ffmpegPath)
        let ffprobe = ffmpeg.deletingLastPathComponent().appendingPathComponent("ffprobe")
        let probeArguments = ["-v", "error", "-protocol_whitelist", "file,pipe", "-of", "json",
                              "-show_entries", "format=duration", request.path]
        guard let metadata = PreviewCommand.output(ffprobe, probeArguments),
              let probe = try? JSONDecoder().decode(Probe.self, from: metadata),
              let rawDuration = probe.format?.duration, let duration = Double(rawDuration),
              duration.isFinite, duration > 0 else { return fractions.map { _ in nil } }

        let max = request.kind.maximumSize
        return zip(fractions, missing).map { fraction, required in
            guard required else { return nil }
            let seconds = fraction * duration
            let seek = String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), seconds)
            let scale = "scale=\(max):\(max):force_original_aspect_ratio=decrease"
            let args = ["-v", "error", "-nostdin", "-protocol_whitelist", "file,pipe",
                        "-threads", "2", "-ss", seek, "-i", request.path, "-map", "0:V:0",
                        "-frames:v", "1", "-an", "-sn", "-filter_threads", "1", "-vf", scale,
                        "-c:v", "mjpeg", "-threads", "1", "-f", "image2pipe", "pipe:1"]
            guard let data = PreviewCommand.output(ffmpeg, args),
                  let imageSource = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) else { return nil }
            return LocalMediaFrame(image: image, seconds: seconds)
        }
    }
}

/// Runs the existing local decode tools without invoking a shell or writing temporary images.
private final class PreviewCommand: @unchecked Sendable {
    private let process = Process()
    private let lock = NSLock()
    private var finished = false

    static func output(_ binary: URL, _ arguments: [String]) -> Data? {
        PreviewCommand().read(binary, arguments)
    }

    private func read(_ binary: URL, _ arguments: [String]) -> Data? {
        let pipe = Pipe()
        process.executableURL = binary
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }

        let timeout = DispatchWorkItem { self.expire() }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 8, execute: timeout)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        lock.withLock { finished = true }
        timeout.cancel()

        return process.terminationStatus == 0 && !data.isEmpty ? data : nil
    }

    private func expire() {
        lock.withLock {
            if !finished && process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
        }
    }
}
