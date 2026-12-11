import Foundation
import XCTest
@testable import GetTheFile

final class DownloadHistoryTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func recording(_ name: String) -> DownloadItem {
        DownloadItem(url: "https://example.invalid/" + name, title: name, extractor: "播放器錄製",
                     format: .mp4, height: 1080, directory: directory.path, status: .done,
                     filePath: directory.appendingPathComponent(name + ".mp4").path,
                     fileSize: 123, finishedAt: Date(timeIntervalSince1970: 1_800_000_000))
    }

    @MainActor
    func testBackfillOnlyMissedRecordingsAndRespectHistoryRemoval() throws {
        let recording = recording("recording")
        var ordinary = self.recording("ordinary")
        ordinary.extractor = "file"
        var failed = self.recording("failed")
        failed.status = .failed
        let queueURL = directory.appendingPathComponent("downloads.json")
        try JSONEncoder().encode([recording, ordinary, failed]).write(to: queueURL)
        let engine = EngineManager(supportDir: directory)
        func reopen() -> DownloadManager { DownloadManager(engine: engine, settings: AppSettings()) }

        let desktop = reopen()
        XCTAssertTrue(desktop.reconcileHistory())
        XCTAssertEqual(desktop.history, [HistoryEntry(completed: recording)])
        XCTAssertEqual(desktop.items.map(\.historyRecorded), [true, nil, nil])
        XCTAssertTrue(reopen().reconcileHistory())

        desktop.removeHistory(recording.id)
        let restarted = reopen()
        XCTAssertTrue(restarted.reconcileHistory())
        XCTAssertTrue(restarted.history.isEmpty)
        let new = self.recording("new")
        restarted.enqueue([new])
        XCTAssertEqual(restarted.history.map(\.id), [new.id])
        restarted.clearHistory()
        let cleared = reopen()
        XCTAssertTrue(cleared.reconcileHistory())
        XCTAssertTrue(cleared.history.isEmpty)

        ordinary.historyRecorded = false
        XCTAssertTrue(ordinary.needsHistory)
        let before = try Data(contentsOf: queueURL)
        cleared.recordBackgroundCompletion(new)
        cleared.recordBackgroundCompletion(new)
        XCTAssertEqual(try Data(contentsOf: queueURL), before)
        desktop.refreshHistory()
        XCTAssertEqual(desktop.history, [HistoryEntry(completed: new)])
    }

    func testLegacyReceiptAndSameFilePublishedTwice() throws {
        let item = recording("previous")
        var oldReceipt = HistoryEntry(completed: item)
        oldReceipt.id = UUID()
        oldReceipt.date = oldReceipt.date.addingTimeInterval(0.05)
        try JSONEncoder().encode([oldReceipt]).write(to: directory.appendingPathComponent("history.json"))
        let store = DownloadHistory(directory: directory)
        XCTAssertEqual(try store.record([item]), [oldReceipt])
        var next = item
        next.id = UUID()
        next.historyRecorded = false
        next.finishedAt = oldReceipt.date.addingTimeInterval(600)
        XCTAssertEqual(try store.record([next]).map(\.id), [next.id, oldReceipt.id])
        var replay = next
        replay.id = UUID()
        XCTAssertEqual(try store.record([replay], matchPublishedFile: true).count, 2)
    }

    func testConcurrentAppendAndRemoveOnlyVisibleEntries() throws {
        let store = DownloadHistory(directory: directory)
        let old = recording("old")
        let visible = Set(try store.record([old]).map(\.id))
        let entries = (0..<12).map { recording("worker-\($0)") }
        DispatchQueue.concurrentPerform(iterations: entries.count) { i in
            do {
                _ = try store.record([entries[i]])
            } catch {
                XCTFail("Concurrent history write failed: \(error)")
            }
        }
        XCTAssertEqual(Set(try store.remove(visible).map(\.id)), Set(entries.map(\.id)))
    }

    @MainActor
    func testDamagedHistoryPreservesPendingQueueAndOriginalData() throws {
        let url = directory.appendingPathComponent("history.json")
        let broken = Data("broken".utf8)
        try broken.write(to: url)
        let item = recording("pending")
        let manager = DownloadManager(engine: EngineManager(supportDir: directory), settings: AppSettings())
        manager.enqueue([item])
        manager.clearFinished()
        XCTAssertNotNil(manager.historyError)
        XCTAssertTrue(try XCTUnwrap(manager.items.first).needsHistory)
        XCTAssertEqual(try Data(contentsOf: url), broken)
        try JSONEncoder().encode([HistoryEntry]()).write(to: url)
        XCTAssertTrue(manager.reconcileHistory())
        XCTAssertEqual(manager.history, [HistoryEntry(completed: item)])
    }
}
