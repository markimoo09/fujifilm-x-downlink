import XCTest
@testable import Downlink

final class TransferQueueTests: XCTestCase {
    private func entry(_ handle: UInt32, _ state: TransferQueue.ItemState) -> TransferQueue.Entry {
        let photo = CameraObject(handle: handle, format: 0x3801, size: 167_936,
                                 filename: String(format: "DSCF%04d.JPG", handle), dateString: "20261213T073500")
        return TransferQueue.Entry(item: CameraItem(object: photo), state: state)
    }

    /// The run of 13 December 2026: 108 photos, stopped after 38. The 70 it never reached have to
    /// get their selection circle back, or they can't be picked to carry on.
    func testAStoppedRunLeavesThePhotosItNeverReachedPickable() {
        let entries = (1...38).map { entry(UInt32($0), .done) } + (39...108).map { entry(UInt32($0), .waiting) }
        let states = TransferQueue.cellStates(entries, running: false)
        XCTAssertEqual(states.count, 38)
        XCTAssertTrue(entries[38...].allSatisfy { states[$0.id] == nil }, "unreached photos must show their circle")
        XCTAssertTrue(entries[..<38].allSatisfy { states[$0.id] == .done }, "what was sent keeps its tick")
    }

    func testAFinishedRunKeepsItsTicksAndFailures() {
        let entries = [entry(1, .done), entry(2, .failed("Photos couldn't save it")), entry(3, .done)]
        let states = TransferQueue.cellStates(entries, running: false)
        XCTAssertEqual(states[entries[0].id], .done)
        XCTAssertEqual(states[entries[1].id], .failed("Photos couldn't save it"))
        XCTAssertEqual(states[entries[2].id], .done)
    }

    func testARunningTransferShowsEveryPhotoInIt() {
        let entries = [entry(1, .done), entry(2, .downloading(0.4)), entry(3, .waiting)]
        let states = TransferQueue.cellStates(entries, running: true)
        XCTAssertEqual(states[entries[0].id], .done)
        XCTAssertEqual(states[entries[1].id], .downloading(0.4))
        XCTAssertEqual(states[entries[2].id], .waiting)
    }
}
