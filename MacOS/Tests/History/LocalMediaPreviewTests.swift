import AVFoundation
import XCTest
@testable import GetTheFile

final class LocalMediaPreviewTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    func testPosterAndThreeStillsComeFromDifferentPartsOfRealVideo() async throws {
        let path = directory.appendingPathComponent("test.mp4")
        try await makeMovie(at: path)
        let store = LocalMediaPreviewStore()
        let poster = await store.load(.init(path: path.path, ffmpegPath: nil, kind: .poster))
        let thumbnail = try XCTUnwrap(poster.poster)
        XCTAssertEqual(dominantChannel(thumbnail.image), 1)
        XCTAssertLessThanOrEqual(max(thumbnail.image.width, thumbnail.image.height), 192)

        let stills = await store.load(.init(path: path.path, ffmpegPath: nil, kind: .stills))
        try verifyStills(stills)
    }

    func testMissingUnsupportedAndCorruptFilesHaveSafeResults() async throws {
        let store = LocalMediaPreviewStore()
        let missing = directory.appendingPathComponent("missing.mp4")
        let audio = directory.appendingPathComponent("source.m4a")
        let corrupt = directory.appendingPathComponent("corrupt.mov")
        try Data("test fixture".utf8).write(to: audio)
        try Data("test fixture".utf8).write(to: corrupt)
        let absent = await store.load(.init(path: missing.path, ffmpegPath: nil, kind: .poster))
        let unsupported = await store.load(.init(path: audio.path, ffmpegPath: nil, kind: .poster))
        let malformed = await store.load(.init(path: corrupt.path, ffmpegPath: nil, kind: .stills))
        guard case .missing = absent, case .unavailable = unsupported, case .unavailable = malformed else {
            return XCTFail("Missing, unsupported and malformed media should not produce preview frames.")
        }
    }

    func testSameFileCoalescesConcurrentRequestsAndReplacementInvalidatesCache() async throws {
        let gauge = DecodeGauge()
        let store = LocalMediaPreviewStore { request in await gauge.decode(request) }
        let paths = try (0..<5).map { index in
            let url = directory.appendingPathComponent("test-\(index).mp4")
            try Data([UInt8(index)]).write(to: url)
            return url
        }
        let requests = paths.map { LocalMediaPreviewRequest(path: $0.path, ffmpegPath: nil, kind: .poster) }
        await withTaskGroup(of: Void.self) { group in
            for request in requests + [requests[0], requests[0]] {
                group.addTask { _ = await store.load(request) }
            }
        }
        let first = await gauge.stats
        XCTAssertEqual(first.maximum, 2)
        XCTAssertEqual(first.byPath[paths[0].path], 1)

        _ = await store.load(requests[0])
        let cached = await gauge.stats
        XCTAssertEqual(cached.byPath[paths[0].path], 1)

        try Data([0, 1, 2]).write(to: paths[0], options: .atomic)
        _ = await store.load(requests[0])
        let replaced = await gauge.stats
        XCTAssertEqual(replaced.byPath[paths[0].path], 2)
    }

    func testFFmpegCanPreviewLocalMatroskaWhenAvailable() async throws {
        let paths = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
        guard let binary = paths.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw XCTSkip("FFmpeg is not installed.")
        }
        let path = directory.appendingPathComponent("test.mp4")
        let mkv = directory.appendingPathComponent("test.mkv")
        try await makeMovie(at: path)
        let remux = Process()
        remux.executableURL = URL(fileURLWithPath: binary)
        remux.arguments = ["-v", "error", "-i", path.path, "-c", "copy", mkv.path]
        remux.standardInput = FileHandle.nullDevice
        try remux.run()
        remux.waitUntilExit()
        XCTAssertEqual(remux.terminationStatus, 0)

        let store = LocalMediaPreviewStore()
        let stills = await store.load(.init(path: mkv.path, ffmpegPath: binary, kind: .stills))
        try verifyStills(stills)
    }

    private func verifyStills(_ preview: LocalMediaPreview, file: StaticString = #filePath, line: UInt = #line) throws {
        guard case .frames(let frames) = preview else { return XCTFail("Expected three frames", file: file, line: line) }
        XCTAssertEqual(frames.count, 3, file: file, line: line)
        for (index, frame) in frames.enumerated() {
            let still = try XCTUnwrap(frame, file: file, line: line)
            XCTAssertEqual(dominantChannel(still.image), index, file: file, line: line)
            XCTAssertGreaterThan(still.seconds, Double(index), file: file, line: line)
            XCTAssertLessThan(still.seconds, Double(index + 1), file: file, line: line)
            XCTAssertLessThanOrEqual(max(still.image.width, still.image.height), 640, file: file, line: line)
        }
    }

    private func makeMovie(at url: URL) async throws {
        let width = 320
        let height = 180
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? FixtureError.writerFailed }
        writer.startSession(atSourceTime: .zero)
        let pool = try XCTUnwrap(adaptor.pixelBufferPool)

        let colors: [UInt32] = [0xFFFF0000, 0xFF00FF00, 0xFF0000FF]
        for index in 0..<36 {
            let deadline = ContinuousClock.now + .seconds(3)
            while !input.isReadyForMoreMediaData, writer.status == .writing, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(2))
            }
            guard input.isReadyForMoreMediaData else { throw writer.error ?? FixtureError.writerFailed }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            if let base = CVPixelBufferGetBaseAddress(pixels) {
                var color = colors[index / 12]
                memset_pattern4(base, &color, CVPixelBufferGetBytesPerRow(pixels) * height)
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            guard adaptor.append(pixels, withPresentationTime: CMTime(value: Int64(index), timescale: 12)) else {
                throw writer.error ?? FixtureError.writerFailed
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? FixtureError.writerFailed }
    }

    private func dominantChannel(_ image: CGImage) -> Int? {
        var pixel = [UInt8](repeating: 0, count: 4)
        return pixel.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                          bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return (0..<3).max { bytes[$0] < bytes[$1] }
        }
    }

    private enum FixtureError: Error { case writerFailed }
}

private actor DecodeGauge {
    private var active = 0
    private(set) var stats = (maximum: 0, byPath: [String: Int]())

    func decode(_ request: LocalMediaPreviewRequest) async -> LocalMediaPreview {
        active += 1
        stats.maximum = max(stats.maximum, active)
        stats.byPath[request.path, default: 0] += 1
        try? await Task.sleep(for: .milliseconds(70))
        active -= 1
        return .unavailable
    }
}
