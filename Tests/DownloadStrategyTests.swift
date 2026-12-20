import XCTest
@testable import Downlink

final class DownloadStrategyTests: XCTestCase {
    func testSettingsRoundTrip() {
        for s in [DownloadStrategy.partial(mib: 4), .whole, .getObject, .cameraWindow(fallback: 8), .standard] {
            XCTAssertEqual(DownloadStrategy(setting: s.setting), s, s.setting)
        }
        XCTAssertNil(DownloadStrategy(setting: "partial"))
        XCTAssertNil(DownloadStrategy(setting: "pipelined:1"))
        XCTAssertEqual(DownloadStrategy(setting: "camera"), .cameraWindow(fallback: 8))
    }

    func testOnlyOneMebibyteRequestsAreSmall() {
        XCTAssertFalse(DownloadStrategy.standard.isBigWindow)
        XCTAssertFalse(DownloadStrategy.partial(mib: 1).isBigWindow)
        XCTAssertTrue(DownloadStrategy.partial(mib: 2).isBigWindow)
        XCTAssertTrue(DownloadStrategy.whole.isBigWindow)
        XCTAssertTrue(DownloadStrategy.cameraWindow().isBigWindow)
    }

    /// The default stays libfuji's 1 MiB until a real camera shows something faster.
    func testTransfersDefaultToOneMebibyte() {
        XCTAssertEqual(DownloadStrategy.transferDefault, .standard)
    }
}
