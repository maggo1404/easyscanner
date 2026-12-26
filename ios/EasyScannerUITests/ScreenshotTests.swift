import UIKit
import XCTest

/// Opens every screen in the app's demo mode (`-ui-demo -ui-screen <name>`,
/// no camera and no engine) and keeps a full-screen picture of it, light,
/// dark and with accessibility-size text, the main screens also in German. CI exports the pictures from the
/// result bundle.
final class ScreenshotTests: XCTestCase {
    private struct Look {
        let name: String
        var dark = false
        var largeText = false
        var german = false
    }

    private let looks = [Look(name: "light"), Look(name: "dark", dark: true), Look(name: "xxl", largeText: true)]
    /// Light only; its pictures' names end in "-de".
    private let germanLook = Look(name: "light", german: true)
    private let germanScreens: Set<String> = ["scan-board", "scan-camera", "scan-setup", "scan-scanning", "scan-done", "settings", "hosted", "library"]

    @MainActor func testScanBoard() { shoot("scan-board", portraitToo: true) }
    @MainActor func testScanFocus() { shoot("scan-focus") }
    @MainActor func testScanCamera() { shoot("scan-camera") }
    @MainActor func testScanLaser() { shoot("scan-laser") }
    @MainActor func testScanSetup() { shoot("scan-setup") }
    @MainActor func testScanScanning() { shoot("scan-scanning", portraitToo: true) }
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
        var light: [String: Double] = [:]
        for look in germanScreens.contains(screen) ? looks + [germanLook] : looks {
            for (orientationName, orientation) in orientations {
                device.orientation = orientation
                let app = XCUIApplication()
                app.launchArguments = ["-ui-demo", "-ui-screen", screen]
                // XCUIDevice.appearance did nothing on the CI simulator
                if look.dark { app.launchArguments.append("-ui-dark") }
                if look.largeText {
                    app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXL"]
                }
                if look.german {
                    app.launchArguments += ["-AppleLanguages", "(de)", "-AppleLocale", "de_DE"]
                }
                app.launch()
                let marker = app.descendants(matching: .any).matching(identifier: "screen-\(screen)").firstMatch
                // the scan screens walk through the whole calibration, and the CI machine stalls at times
                XCTAssertTrue(marker.waitForExistence(timeout: 90), "screen-\(screen) did not appear")
                // the rotation and the first frames of the demo settle
                Thread.sleep(forTimeInterval: 1.5)
                let shot = XCUIScreen.main.screenshot()
                if look.name == "light", !look.german { light[orientationName] = brightness(shot.image) }
                if look.dark, let day = light[orientationName] {
                    XCTAssertLessThan(brightness(shot.image), day - 0.1, "\(screen): the dark picture is not dark")
                }
                let picture = XCTAttachment(screenshot: shot)
                picture.name = "\(screen)-\(look.name)-\(orientationName)" + (look.german ? "-de" : "")
                picture.lifetime = .keepAlways
                add(picture)
                app.terminate()
            }
        }
        device.orientation = .portrait
    }

    /// The mean of the picture, 0 black to 1 white.
    private func brightness(_ image: UIImage) -> Double {
        let side = 32
        var pixels = [UInt8](repeating: 0, count: side * side)
        pixels.withUnsafeMutableBytes { bytes in
            guard let picture = image.cgImage,
                  let context = CGContext(data: bytes.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            context.interpolationQuality = .medium
            context.draw(picture, in: CGRect(x: 0, y: 0, width: side, height: side))
        }
        return Double(pixels.reduce(0) { $0 + Int($1) }) / Double(pixels.count * 255)
    }
}
