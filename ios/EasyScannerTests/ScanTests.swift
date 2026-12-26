import XCTest
@testable import EasyScanner

private func result(_ slots: [Int: Float] = [:]) -> FrameResult {
    var data = [Float](repeating: 0, count: H.count)
    for (slot, value) in slots { data[slot] = value }
    return FrameResult(data: data, timestampNs: 1, procMs: 1)
}

final class WizardTests: XCTestCase {
    private var all: Readiness {
        Readiness(boardConfirmed: true, focusLocked: true, cameraReady: true, planeReady: true, setupDone: true)
    }

    func testStepIsTheFirstOneNotDone() {
        var wizard = Wizard()
        XCTAssertEqual(wizard.step, .board)
        var ready = Readiness.nothing
        ready.boardConfirmed = true
        XCTAssertEqual(wizard.update(ready), .focus)
        ready.focusLocked = true
        ready.cameraReady = true
        XCTAssertEqual(wizard.update(ready), .laser)
        ready.planeReady = true
        XCTAssertTrue(ready.calibrated)
        XCTAssertEqual(wizard.update(ready), .setup)
        ready.setupDone = true
        XCTAssertEqual(wizard.update(ready), .scan)
    }

    func testBrokenPrerequisiteBringsTheStepBack() {
        var wizard = Wizard()
        XCTAssertEqual(wizard.update(all), .scan)
        var ready = all
        ready.cameraReady = false
        XCTAssertEqual(wizard.update(ready), .camera)
    }

    func testResultStaysUntilANewScan() {
        var wizard = Wizard()
        wizard.update(all)
        wizard.finished()
        XCTAssertEqual(wizard.update(Readiness.nothing), .done)
        var ready = all
        ready.setupDone = false
        wizard.newScan(ready)
        XCTAssertEqual(wizard.step, .setup)
    }
}

final class AppSettingsTests: XCTestCase {
    private var suite = ""
    private var store = UserDefaults.standard

    override func setUpWithError() throws {
        suite = "scan-tests-\(UUID().uuidString)"
        store = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() {
        store.removePersistentDomain(forName: suite)
    }

    private func keys(_ json: JSON?) -> Set<String> { Set(json?.objectValue?.keys ?? []) }

    private var camera: CameraInfo {
        let size = FrameSize(width: 1440, height: 1080)
        return CameraInfo(
            id: "wide", lens: .wide, analysisSizes: [size], stillSizes: [size],
            guess: IntrinsicsGuess(fx: 1000, fy: 1000, cx: 720, cy: 540, width: 1440, height: 1080),
            manualFocus: true, manualSensor: true, exposureRangeNs: nil, isoRange: nil, evRange: -2...2,
            equivalentFocalMm: nil, activeArray: size)
    }

    /// The keys `AppSettings.nativeConfig` writes on Android.
    func testNativeConfigHasTheCoreKeys() {
        store.set(true, forKey: SettingKey.manualFocus)
        let json = AppSettings.load(from: store).nativeConfig(camera: camera, guess: nil)
        XCTAssertEqual(keys(json), ["board", "laser", "volume", "detector", "markers", "draw", "camera", "imu",
                                    "keyframes", "gate", "calib_views", "plane_views"])
        XCTAssertEqual(keys(json["board"]), ["squares_x", "squares_y", "square_mm", "marker_mm", "dict"])
        XCTAssertEqual(keys(json["laser"]), ["enabled", "color", "thresh", "min_sat", "without_board"])
        XCTAssertEqual(keys(json["volume"]), ["height_mm", "margin_mm"])
        XCTAssertEqual(keys(json["detector"]), ["aruco3", "roi_tracking"])
        XCTAssertEqual(keys(json["markers"]), ["enabled"])
        XCTAssertEqual(keys(json["draw"]), ["grid", "axes", "corners", "volume", "cloud"])
        XCTAssertEqual(keys(json["camera"]), ["id", "guess", "focus_diopters", "timestamp_source"])
        XCTAssertTrue(keys(json["imu"]).isSuperset(of: ["enabled", "smooth", "record", "boot_minus_mono_ns", "requested_hz"]))
        XCTAssertEqual(keys(json["keyframes"]), ["interval_s", "move_mm", "turn_deg", "max_speed_mm_s", "max_turn_deg_s"])
        XCTAssertEqual(keys(json["gate"]), ["enabled", "min_corners", "max_reproj_px", "min_margin", "max_speed_mm_s",
                                            "max_turn_deg_s", "max_jump_mm", "recover_frames", "min_incidence_deg",
                                            "min_mass", "min_range_mm", "max_range_mm"])
    }

    func testUnselectedTriggerIsSentAsOff() {
        store.set("motion", forKey: SettingKey.photoTrigger)
        let json = AppSettings.load(from: store).nativeConfig(camera: nil, guess: nil)
        XCTAssertEqual(json["keyframes"]?["interval_s"]?.doubleValue, 0)
        XCTAssertEqual(json["keyframes"]?["move_mm"]?.doubleValue, 50)
    }

    func testTypedNumbersAndClamps() {
        store.set("12,5", forKey: SettingKey.boardSquareMm)
        store.set(1, forKey: SettingKey.gateMinCorners)
        store.set(1000, forKey: SettingKey.targetFps)
        let s = AppSettings.load(from: store)
        XCTAssertEqual(s.board.squareMm, 12.5)
        XCTAssertEqual(s.gate.minCorners, 4)
        XCTAssertEqual(s.targetFps, 120)
    }

    func testEngineAt() {
        var s = AppSettings.load(from: store)
        XCTAssertNil(s.engineAt)
        s.engineOnPc = true
        XCTAssertEqual(s.engineAt?.host, "")
        XCTAssertEqual(s.engineAt?.port, 0)
    }
}

final class HudTests: XCTestCase {
    func testBoardStates() {
        XCTAssertEqual(Hud.board(result(), maxRmsPx: 1.2), .missing)
        XCTAssertEqual(Hud.board(result([H.nMarkers: 6]), maxRmsPx: 1.2), .wrong(markers: 6))
        let seen = result([H.detected: 1, H.nCorners: 30, H.reprojRms: 2])
        XCTAssertEqual(Hud.board(seen, maxRmsPx: 1.2), .seen(corners: 30, goodFit: false))
    }

    func testCloudAndHold() {
        XCTAssertNil(Hud.cloud(result()))
        XCTAssertEqual(Hud.cloud(result([H.cloudRaw: 10, H.cloudPoints: 4])), 4)
        let held = result([H.gateReason: Float(GateReason.moving.rawValue)])
        XCTAssertEqual(Hud.hold(held, gateOn: true, scanning: true), GateReason.moving.rawValue)
        XCTAssertNil(Hud.hold(held, gateOn: true, scanning: false))
        XCTAssertNil(Hud.hold(held, gateOn: false, scanning: true))
    }

    func testGyroAndPoints() {
        XCTAssertNil(Hud.gyro(result()))
        let collecting = result([H.imuState: Float(ImuState.collecting.rawValue), H.imuProgress: 0.5])
        XCTAssertEqual(Hud.gyro(collecting), .calibrating(percent: 50, lastFitRejected: false))
        XCTAssertEqual(Hud.pointsText(950), "950")
        XCTAssertEqual(Hud.pointsText(12_000), "12 k")
        XCTAssertEqual(Hud.pointsText(2_500_000), "2.5 M")
        XCTAssertEqual(Hud.pointsText(.nan), "0")
    }
}

final class ScanStorageTests: XCTestCase {
    private var root = FileManager.default.temporaryDirectory

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "scan-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        root.delete()
    }

    private func write(_ path: String, _ text: String) throws {
        let file = root.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    func testSecondSessionOfASecondGetsASuffix() throws {
        let sessions = root.appending(path: "sessions", directoryHint: .isDirectory)
        let now = Date()
        let first = SessionStore.newSession(root: sessions, now: now)
        try FileManager.default.createDirectory(at: first.dir, withIntermediateDirectories: true)
        let second = SessionStore.newSession(root: sessions, now: now)
        XCTAssertEqual(second.id, "\(first.id)-2")
    }

    func testLibraryListsSessionsAndExportsNewestFirst() throws {
        let header = "ply\nformat binary_little_endian 1.0\nelement vertex 42\nend_header\n"
        try write("sessions/20260101-120000/scan.ply", header)
        try write("sessions/20260101-120000/photos/0001.jpg", "x")
        try write("sessions/20260101-120000/photos/.pending_1.jpg", "x")
        try write("scans/scan_20260201_120000.ply", header)

        let items = ScanLibrary.list(files: root)
        XCTAssertEqual(items.map(\.name), ["scan_20260201_120000", "20260101-120000"])
        XCTAssertEqual(items.map(\.isSession), [false, true])
        XCTAssertEqual(items.last?.points, 42)
        XCTAssertEqual(items.last?.photos.count, 1)
        XCTAssertEqual(items.last?.saved, false)
    }

    func testPendingUntilSavedAndOpenSessionsAreKept() throws {
        try write("sessions/20260101-120000/scan.ply", "ply")
        try write("sessions/20260101-120001/frames.jsonl", "{}")
        let sessions = root.appending(path: "sessions", directoryHint: .isDirectory)
        XCTAssertEqual(SessionStore.pending(root: sessions).map(\.lastPathComponent), ["20260101-120000"])

        let dir = sessions.appending(path: "20260101-120000", directoryHint: .isDirectory)
        OpenSessions.opened(dir)
        defer { OpenSessions.closed(dir) }
        let item = try XCTUnwrap(ScanLibrary.session(dir))
        XCTAssertThrowsError(try ScanLibrary.delete(item))
        XCTAssertTrue(dir.isFolder)
    }

    func testCapturedAt() {
        XCTAssertNotNil(ScanLibrary.capturedAt("20260101-120000"))
        XCTAssertNotNil(ScanLibrary.capturedAt("scan_20260101_120000"))
        XCTAssertNil(ScanLibrary.capturedAt("my cloud"))
    }
}

final class SettingsCatalogTests: XCTestCase {
    func testEveryValueRowHasADefaultOfItsKind() {
        for item in SettingsCatalog.items {
            switch item.kind {
            case .link, .info:
                continue
            case .toggle:
                XCTAssertTrue(AppSettings.defaults[item.key] is Bool, item.key)
            case .slider(let range, _, _):
                let value = AppSettings.defaults[item.key] as? Int
                XCTAssertTrue(value.map { range.contains($0) } ?? false, item.key)
            case .choice(let options):
                XCTAssertTrue(options.contains { $0.value == item.defaultValue }, item.key)
            case .number(let spec):
                if spec.integer {
                    XCTAssertTrue(AppSettings.defaults[item.key] is Int, item.key)
                } else {
                    XCTAssertTrue(AppSettings.defaults[item.key] is Double, item.key)
                }
            case .camera, .text:
                XCTAssertTrue(AppSettings.defaults[item.key] is String, item.key)
            }
        }
    }

    func testKeysAreUniqueAndLinksLeadSomewhere() {
        let keys = SettingsCatalog.items.map(\.key)
        XCTAssertEqual(keys.count, Set(keys).count)
        for item in SettingsCatalog.items {
            if case .link(.screen(let id)) = item.kind {
                XCTAssertNotNil(SettingsCatalog.screen(id), item.key)
            }
        }
    }
}
