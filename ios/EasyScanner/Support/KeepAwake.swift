import UIKit

/// The screen stays on while the scan screen shows or hosted mode runs: the
/// idle timer is the app's one switch, so both say what they need here. Main
/// thread only.
enum KeepAwake {
    private static var scanShown = false
    private static var hostedRunning = false

    static func scanScreen(_ on: Bool) {
        scanShown = on
        apply()
    }

    static func hostedMode(_ on: Bool) {
        hostedRunning = on
        apply()
    }

    private static func apply() {
        let on = scanShown || hostedRunning
        MainActor.assumeIsolated { UIApplication.shared.isIdleTimerDisabled = on }
    }
}
