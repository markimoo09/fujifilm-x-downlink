import XCTest
@testable import Downlink

@MainActor
final class SaveQueueTests: XCTestCase {
    func testSavesRunOneAtATimeInOrder() async {
        let queue = SaveQueue()
        var log: [String] = []
        for i in 0..<4 {
            queue.enqueue {
                log.append("start \(i)")
                // Later ones are quicker: order must still hold.
                try? await Task.sleep(nanoseconds: UInt64(40 - i * 10) * 1_000_000)
                log.append("end \(i)")
            }
        }
        await queue.finish()
        XCTAssertEqual(log, (0..<4).flatMap { ["start \($0)", "end \($0)"] })
        XCTAssertEqual(queue.pending, 0)
    }

    func testWaitLeavesAtMostTheLimitPending() async {
        let queue = SaveQueue()
        var finished = 0
        for _ in 0..<3 {
            queue.enqueue {
                try? await Task.sleep(nanoseconds: 20_000_000)
                finished += 1
            }
        }
        XCTAssertEqual(queue.pending, 3)
        await queue.wait(untilAtMost: 1)
        XCTAssertLessThanOrEqual(queue.pending, 1)
        XCTAssertGreaterThanOrEqual(finished, 2)
        await queue.finish()
        XCTAssertEqual(finished, 3)
    }

    func testWaitReturnsAtOnceWhenAlreadyWithinTheLimit() async {
        let queue = SaveQueue()
        await queue.wait(untilAtMost: 1)
        queue.enqueue { try? await Task.sleep(nanoseconds: 50_000_000) }
        let start = Date()
        await queue.wait(untilAtMost: 1)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.04)
        await queue.finish()
    }

    /// A stopped transfer still saves what it downloaded: saves aren't children of the run.
    func testSavesFinishEvenIfTheRunIsCancelled() async {
        let queue = SaveQueue()
        var saved = false
        let run = Task { @MainActor in
            queue.enqueue {
                try? await Task.sleep(nanoseconds: 30_000_000)
                saved = true
            }
        }
        run.cancel()
        await run.value
        await queue.finish()
        XCTAssertTrue(saved)
    }
}

final class TransferMeterTests: XCTestCase {
    func testIdleTimeIsTheGapBetweenDownloads() {
        let t0 = Date(timeIntervalSince1970: 1000)
        func download(_ from: TimeInterval, _ to: TimeInterval) -> DownloadStats {
            var s = DownloadStats(ds_download_stats())
            s.started = t0 + from
            s.ended = t0 + to
            return s
        }
        var meter = TransferMeter(now: t0)
        XCTAssertEqual(meter.downloaded(download(0, 2)), 0, "nothing before the first file")
        XCTAssertEqual(meter.downloaded(download(2.3, 4.3)), 0.3, accuracy: 1e-6)
        meter.fileSaved(bytes: 8_000_000)
        meter.fileSaved(bytes: 8_000_000)
        XCTAssertEqual(meter.downloading, 4, accuracy: 1e-6)
        XCTAssertEqual(meter.idle, 0.3, accuracy: 1e-6)
        let line = meter.runLine(now: t0 + 5)
        XCTAssertTrue(line.hasPrefix("Transfer: 2 files, 16.0 MB in 5.0 s: 3.20 MB/s, 24.0 photos/min"), line)
    }
}

final class ResumePointTests: XCTestCase {
    private func stats(start: UInt32, received: UInt32, size: UInt32) -> DownloadStats {
        var s = ds_download_stats()
        s.size = size
        s.start_offset = start
        s.received = received
        return DownloadStats(s)
    }

    private let jpeg = CameraObject(handle: 1, format: 0x3801, size: 8_000_000, filename: "DSCF0001.JPG", dateString: "20261212T095418")
    private let raw = CameraObject(handle: 2, format: 0xB103, size: 30_000_000, filename: "DSCF0001.RAF", dateString: "20261212T095418")

    func testCarriesOnFromWhatAlreadyArrived() {
        let r = TransferQueue.resumePoint(after: stats(start: 1 << 20, received: 3 << 20, size: 8_000_000), of: jpeg, fullSize: true)
        XCTAssertEqual(r, DownloadResume(offset: 4 << 20, size: 8_000_000))
    }

    func testStartsOverWhenNothingArrivedOrItAllDid() {
        XCTAssertNil(TransferQueue.resumePoint(after: stats(start: 0, received: 0, size: 8_000_000), of: jpeg, fullSize: true))
        XCTAssertNil(TransferQueue.resumePoint(after: stats(start: 0, received: 8_000_000, size: 8_000_000), of: jpeg, fullSize: true))
        XCTAssertNil(TransferQueue.resumePoint(after: nil, of: jpeg, fullSize: true))
    }

    /// The camera makes a resized JPEG afresh each time; two halves might not match.
    func testResizedJPEGsStartOver() {
        XCTAssertNil(TransferQueue.resumePoint(after: stats(start: 0, received: 1 << 20, size: 3_000_000), of: jpeg, fullSize: false))
        XCTAssertNotNil(TransferQueue.resumePoint(after: stats(start: 0, received: 1 << 20, size: 30_000_000), of: raw, fullSize: false))
    }
}
