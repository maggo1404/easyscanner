import UIKit
import XCTest

/// Opens every screen in the app's demo mode (`-ui-demo -ui-screen <name>`,
/// no camera and no engine) and keeps a full-screen picture of it, light,
/// dark and with accessibility-size text. CI exports the pictures from the
/// result bundle.
final class ScreenshotTests: XCTestCase {
    private struct Look {
        let name: String
        var dark = false
        var largeText = false
    }

    private let looks = [Look(name: "light"), Look(name: "dark", dark: true), Look(name: "xxl", largeText: true)]

    @MainActor func testScanBoard() { shoot("scan-board") }
    @MainActor func testScanFocus() { shoot("scan-focus") }
    @MainActor func testScanCamera() { shoot("scan-camera") }
    @MainActor func testScanLaser() { shoot("scan-laser") }
    @MainActor func testScanSetup() { shoot("scan-setup") }
    @MainActor func testScanScanning() { shoot("scan-scanning") }
    @MainActor func testScanDone() { shoot("scan-done") }
    @MainActor func testExpert() { shoot("expert") }
    @MainActor func testLibrary() { shoot("library", portraitToo: true) }
    @MainActor func testViewer() { shoot("viewer") }
    @MainActor func testSettings() { shoot("settings", portraitToo: true) }
    @MainActor func testHosted() { shoot("hosted") }

    @MainActor private func shoot(_ screen: String, portraitToo: Bool = false) {
        continueAfterFailure = true
        let device = XCUIDevice.shared
        let orientations: [(String, UIDeviceOrientation)] = portraitToo
            ? [("landscape", .landscapeLeft), ("portrait", .portrait)]
            : [("landscape", .landscapeLeft)]
        for look in looks {
            for (orientationName, orientation) in orientations {
                device.appearance = look.dark ? .dark : .light
                device.orientation = orientation
                let app = XCUIApplication()
                app.launchArguments = ["-ui-demo", "-ui-screen", screen]
                if look.largeText {
                    app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXL"]
                }
                app.launch()
                let marker = app.descendants(matching: .any).matching(identifier: "screen-\(screen)").firstMatch
                XCTAssertTrue(marker.waitForExistence(timeout: 30), "screen-\(screen) did not appear")
                // the rotation and the first frames of the demo settle
                Thread.sleep(forTimeInterval: 1.5)
                let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                picture.name = "\(screen)-\(look.name)-\(orientationName)"
                picture.lifetime = .keepAlways
                add(picture)
                app.terminate()
            }
        }
        device.appearance = .light
        device.orientation = .portrait
    }
}
