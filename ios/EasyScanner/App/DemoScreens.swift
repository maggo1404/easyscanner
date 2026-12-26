#if targetEnvironment(simulator)
import SwiftUI
import UIKit

/// `-ui-demo -ui-screen <name>` (UI tests and reviews, simulator only): each
/// screen in a realistic state. The scan screens are reached by pressing the
/// real model's buttons against the simulator's synthetic camera and engine;
/// the library and the viewer show sample scans written for the occasion.
enum DemoScreens {
    /// The sample session the viewer opens.
    private static let sample = "20261224-153012"

    /// `-ui-dark`: the dark appearance, whatever the simulator has.
    static var dark: Bool { ProcessInfo.processInfo.arguments.contains("-ui-dark") }

    static var requested: String? {
        let args = ProcessInfo.processInfo.arguments
        guard args.contains("-ui-demo"), let i = args.firstIndex(of: "-ui-screen"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    /// A clean state, so that every launch shows the same. Before the model is made.
    static func prepare() {
        guard let screen = requested else { return }
        if let id = Bundle.main.bundleIdentifier { UserDefaults.standard.removePersistentDomain(forName: id) }
        AppSettings.registerDefaults()
        if screen == "expert" { UserDefaults.standard.set(true, forKey: SettingKey.expertMode) }
        for folder in [AppFiles.sessions, AppFiles.scans, AppFiles.engine] {
            for entry in folder.entries { entry.delete() }
        }
        if screen == "library" || screen == "viewer" { writeSamples() }
    }

    static var sampleItem: ScanLibrary.Item? {
        ScanLibrary.session(AppFiles.sessions.appending(path: sample))
    }

    // MARK: The scan screen

    /// Walk the guided flow up to the state `screen` names; true once there.
    @MainActor static func drive(_ model: ScanModel, to screen: String) async -> Bool {
        if screen == "expert" {
            guard await until({ model.latest != nil }) else { return false }
            model.selectStep(ScanModel.Mode.scan.rawValue)
            return true
        }
        guard await until({ model.panel.primary?.id == .confirmBoard && model.panel.primary?.enabled == true }) else { return false }
        if screen == "scan-board" { return true }

        press(model, .confirmBoard)
        guard await until({ model.step == .focus && model.panel.primary?.enabled == true }) else { return false }
        if screen == "scan-focus" { return true }

        press(model, .lockFocus)
        guard await until({ model.step == .camera }) else { return false }
        press(model, .cameraCheck)
        guard await until({ model.latest?.flag(H.calibActive) == true }) else { return false }
        if screen == "scan-camera" {
            for _ in 0..<4 {
                press(model, .calibCapture)
                await pause(100)
            }
            return await until({ (model.panel.progress?.current ?? 0) >= 4 })
        }
        // hand every view in at once instead of waiting for the board to move
        for _ in 0..<100 where model.step == .camera {
            press(model, .calibCapture)
            await pause(100)
        }

        guard await until({ model.step == .laser }) else { return false }
        press(model, .laserToggle)
        if screen == "scan-laser" {
            return await until({ (model.panel.progress?.current ?? 0) >= 1 })
        }
        // on a slow machine the plane may be found by itself before this looks
        guard await until({ model.step == .setup || (model.panel.progress?.current ?? 0) >= 3 }) else { return false }
        if model.step == .laser { press(model, .planeForce) }
        guard await until({ model.step == .setup }) else { return false }
        if screen == "scan-setup" { return true }

        press(model, .startScanning)
        guard await until({ model.step == .scan }) else { return false }
        press(model, .toggleScan)
        guard await until({ model.scanOn && (model.latest?[H.cloudPoints] ?? 0) > 4000 }) else { return false }
        if screen == "scan-scanning" { return true }

        press(model, .finish)
        return await until({ model.step == .done && model.lastSaved != nil })
    }

    @MainActor private static func press(_ model: ScanModel, _ id: ScanModel.ActionID) {
        model.perform(PanelAction(id: id, title: ""))
    }

    private static func pause(_ ms: Int) async {
        try? await Task.sleep(for: .milliseconds(ms))
    }

    @MainActor private static func until(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<250 {
            if condition() { return true }
            await pause(100)
        }
        return false
    }

    // MARK: Sample scans

    private static func writeSamples() {
        writeSession(sample, points: 9000, photos: 8)
        writeSession("20261220-101500", points: 4000, photos: 0)
        let export = AppFiles.scans.appending(path: "scan_20261218_174503.ply")
        try? ply(2500).write(to: export)
    }

    private static func writeSession(_ name: String, points: Int, photos: Int) {
        let dir = AppFiles.made(AppFiles.sessions.appending(path: name, directoryHint: .isDirectory))
        let data = ply(points)
        try? data.write(to: dir.appending(path: SessionStore.scanPly))
        try? data.write(to: dir.appending(path: SessionStore.laserPly))
        try? Data("{\"session_id\":\"\(name)\"}\n".utf8).write(to: dir.appending(path: "session.json"))
        try? Data("{}\n".utf8).write(to: dir.appending(path: SessionStore.marker))
        guard photos > 0 else { return }
        let folder = AppFiles.made(dir.appending(path: "photos", directoryHint: .isDirectory))
        for i in 1...photos {
            try? photo(i).write(to: folder.appending(path: fmt("left_%04d.jpg", i)))
        }
    }

    /// A dome standing on a flat ring, millimetres, Z up, coloured by height.
    private static func ply(_ count: Int) -> Data {
        var data = Data(("ply\nformat binary_little_endian 1.0\nelement vertex \(count)\n"
            + "property float x\nproperty float y\nproperty float z\n"
            + "property uchar red\nproperty uchar green\nproperty uchar blue\nend_header\n").utf8)
        var w = ByteWriter(capacity: 15 * count)
        for i in 0..<count {
            let t = Double(i) / Double(count)
            let phi = Double(i) * 2.399963
            let ring = i % 5 == 0
            let r = ring ? 90 + 20 * t : 70 * (1 - t * t).squareRoot()
            let z = ring ? 0 : 80 * t
            w.f32(Float(r * cos(phi)))
            w.f32(Float(r * sin(phi)))
            w.f32(Float(z))
            w.u8(UInt8(90 + Int(z * 2)))
            w.u8(UInt8(150))
            w.u8(UInt8(220 - Int(z * 2)))
        }
        data.append(w.data)
        return data
    }

    private static func photo(_ index: Int) -> Data {
        let size = CGSize(width: 640, height: 480)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.jpegData(withCompressionQuality: 0.8) { context in
            UIColor(white: 0.55, alpha: 1).setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor(white: 0.9, alpha: 1).setFill()
            context.fill(CGRect(x: 140, y: 60, width: 360, height: 360))
            UIColor(white: 0.15, alpha: 1).setFill()
            for j in 0..<8 {
                for i in 0..<8 where (i + j) % 2 == 0 {
                    context.fill(CGRect(x: 140 + 45 * i, y: 60 + 45 * j, width: 45, height: 45))
                }
            }
            UIColor.systemTeal.setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 220 + 10 * index, y: 150, width: 160, height: 160))
        }
    }
}

/// The screen a demo launch asked for. The scan screen's identifier
/// `screen-<name>` appears once the state it names is reached; the other
/// screens carry their own.
struct DemoRoot: View {
    let model: ScanModel
    let screen: String

    @State private var ready = false

    init(model: ScanModel, screen: String) {
        self.model = model
        self.screen = screen
    }

    var body: some View {
        switch screen {
        case "library":
            PresentedScreen(destination: .library)
        case "settings":
            PresentedScreen(destination: .settings)
        case "hosted":
            PresentedScreen(destination: .hosted)
        case "viewer":
            if let item = DemoScreens.sampleItem {
                NavigationStack { ScanDetailView(item: item) }
            }
        default:
            RootView(model: model, marker: ready ? "screen-\(screen)" : "screen-preparing")
                .task { ready = await DemoScreens.drive(model, to: screen) }
        }
    }
}
#endif
