import UIKit

/// Keeps the screen on while something long runs (a transfer, the speed test): a phone that
/// locks itself mid-transfer leaves the app with about 30 seconds before iOS suspends it.
/// Holds nest; the screen may sleep again once the last one is released.
@MainActor
enum ScreenAwake {
    private static var holds = 0

    static func hold() {
        holds += 1
        UIApplication.shared.isIdleTimerDisabled = true
    }

    static func release() {
        holds = max(0, holds - 1)
        if holds == 0 { UIApplication.shared.isIdleTimerDisabled = false }
    }
}
