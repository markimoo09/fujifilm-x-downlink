import XCTest
@testable import Downlink

/// When to stop waiting for the camera on Wi-Fi and wake it again, from the field logs.
final class WiFiWaitTests: XCTestCase {
    private let autoJoin = WiFiWait(autoJoin: true, watchLink: true)
    private let byHand = WiFiWait(autoJoin: false, watchLink: true)

    func testKeepsWaitingThroughANormalJoin() {
        // Good runs: the camera answered 14 to 25 s after reporting its Wi-Fi on.
        for waited in [0.0, 14, 20.5, 25, 44] {
            XCTAssertNil(autoJoin.check(waited: waited, heard: .init()), "\(waited) s")
        }
    }

    func testStartsOverWhenTheCameraNeverAnswers() {
        XCTAssertEqual(autoJoin.check(waited: 46, heard: .init()), .noAnswer)
        // Also after the app spent minutes in the background.
        XCTAssertEqual(autoJoin.check(waited: 78, heard: .init()), .noAnswer)
    }

    func testStartsOverAtOnceWhenTheCameraTurnsItsWiFiOff() {
        // 21:10:23: state 1, then state 0 90 ms later and Bluetooth gone 0.4 s after that.
        let heard = WiFiWait.Heard(wifiOff: true, linkDropped: true)
        XCTAssertEqual(autoJoin.check(waited: 0.5, heard: heard), .wifiOff)
        XCTAssertEqual(byHand.check(waited: 0.5, heard: heard), .wifiOff)
    }

    func testStartsOverWhenBluetoothDrops() {
        let heard = WiFiWait.Heard(linkDropped: true)
        XCTAssertEqual(autoJoin.check(waited: 3, heard: heard), .linkDropped)
        XCTAssertEqual(byHand.check(waited: 3, heard: heard), .linkDropped)
    }

    func testIgnoresALinkThatWasAlreadyGone() {
        // Some bodies close Bluetooth as their Wi-Fi comes up: that's no reason to start over.
        let closesBluetooth = WiFiWait(autoJoin: true, watchLink: false)
        XCTAssertNil(closesBluetooth.check(waited: 10, heard: .init(linkDropped: true)))
        XCTAssertEqual(closesBluetooth.check(waited: 46, heard: .init(linkDropped: true)), .noAnswer)
    }

    func testJoiningByHandHasNoDeadline() {
        // The person may spend minutes in Settings typing the password.
        for waited in [46.0, 120, 299] {
            XCTAssertNil(byHand.check(waited: waited, heard: .init()), "\(waited) s")
        }
    }

    func testShowsTheNetworkForAFirstJoinOrWhenAutoJoinKeepsFailing() {
        XCTAssertTrue(WiFiWait.expectsAutoJoin(joinPending: false, missedAnswers: 0))
        XCTAssertTrue(WiFiWait.expectsAutoJoin(joinPending: false, missedAnswers: 1))
        XCTAssertFalse(WiFiWait.expectsAutoJoin(joinPending: false, missedAnswers: 2))
        XCTAssertFalse(WiFiWait.expectsAutoJoin(joinPending: true, missedAnswers: 0))
    }

    func testOnlySilenceGetsAFreshBluetoothLink() {
        // A link that just reported the Wi-Fi off is alive; one that dropped is replaced anyway.
        XCTAssertFalse(WakeAgain.wifiOff.needsFreshLink)
        XCTAssertFalse(WakeAgain.linkDropped.needsFreshLink)
        XCTAssertTrue(WakeAgain.noAnswer.needsFreshLink)
        XCTAssertTrue(WakeAgain.joinTimedOut("FUJIFILM-X-M5").needsFreshLink)
    }

    func testReasonsReadPlainly() {
        XCTAssertEqual(WakeAgain.noAnswer.localizedDescription, "The camera didn't answer within 45 seconds.")
        XCTAssertEqual(WakeAgain.wifiOff.localizedDescription, "The camera turned its Wi-Fi off.")
        XCTAssertEqual(WakeAgain.wifiNotStarted.localizedDescription, "The camera didn't turn its Wi-Fi on.")
    }

    // Field log 2026-12-12 23:37: the X-M5 ended a session, and the request to start its Wi-Fi
    // again, sent 4 s later, was ignored. The app showed the network card for a network that
    // wasn't there and waited forever.
    func testSilenceAfterAskingForWiFiAsksAgainThenReplacesTheLink() {
        XCTAssertEqual(WiFiLaunch.afterSilence(launches: 1, hearsState: true), .askAgain)
        XCTAssertEqual(WiFiLaunch.afterSilence(launches: 2, hearsState: true), .askAgain)
        XCTAssertEqual(WiFiLaunch.afterSilence(launches: 3, hearsState: true), .giveUp)
    }

    func testCameraThatCantReportItsWiFiIsJoinedAnyway() {
        // Without notifications on its Wi-Fi state, silence says nothing.
        XCTAssertEqual(WiFiLaunch.afterSilence(launches: 1, hearsState: false), .joinAnyway)
    }

    func testWiFiThatNeverStartedGetsAFreshLink() {
        XCTAssertTrue(WakeAgain.wifiNotStarted.needsFreshLink)
    }

    func testCameraAddressTakesAPortForSimulators() {
        XCTAssertTrue(ConnectionManager.endpoint("192.168.0.1") == ("192.168.0.1", 55740))
        XCTAssertTrue(ConnectionManager.endpoint("127.0.0.1:56740") == ("127.0.0.1", 56740))
        // Not a port: left as typed, on the camera's port.
        XCTAssertTrue(ConnectionManager.endpoint("127.0.0.1:") == ("127.0.0.1:", 55740))
        XCTAssertTrue(ConnectionManager.endpoint(":56740") == (":56740", 55740))
        XCTAssertTrue(ConnectionManager.endpoint("127.0.0.1:99999") == ("127.0.0.1:99999", 55740))
    }
}
