import Foundation

/// The keys of every setting in UserDefaults, the same as the Android app's
/// preference keys, so `@AppStorage` in the screens and `AppSettings.load`
/// read one thing.
enum SettingKey {
    static let targetFps = "target_fps"
    static let autoResolution = "auto_resolution"
    static let maxLongSide = "max_long_side"
    static let cameraId = "camera_id"
    static let manualFocus = "manual_focus"
    static let focusTenths = "focus_tenths"
    static let manualExposure = "manual_exposure"
    static let exposureUs = "exposure_us"
    static let iso = "iso"
    static let exposureComp = "exposure_comp"
    static let boardSquaresX = "board_squares_x"
    static let boardSquaresY = "board_squares_y"
    static let boardSquareMm = "board_square_mm"
    static let boardMarkerMm = "board_marker_mm"
    static let boardDict = "board_dict"
    static let laserEnabled = "laser_enabled"
    static let laserColor = "laser_color"
    static let laserThresh = "laser_thresh"
    static let laserMinSat = "laser_min_sat"
    static let laserWithoutBoard = "laser_without_board"
    static let volumeHeightMm = "volume_height_mm"
    static let volumeMarginMm = "volume_margin_mm"
    static let calibViews = "calib_views"
    static let planeViews = "plane_views"
    static let aruco3 = "aruco3"
    static let ringMarkers = "ring_markers"
    static let roiTracking = "roi_tracking"
    static let drawGrid = "draw_grid"
    static let drawAxes = "draw_axes"
    static let drawCorners = "draw_corners"
    static let drawVolume = "draw_volume"
    static let drawCloud = "draw_cloud"
    static let photoTrigger = "photo_trigger"
    static let photoIntervalS = "photo_interval_s"
    static let photoMoveMm = "photo_move_mm"
    static let photoTurnDeg = "photo_turn_deg"
    static let photoMaxSpeed = "photo_max_speed"
    static let photoMaxTurn = "photo_max_turn"
    static let photosWithScan = "photos_with_scan"
    static let gateEnabled = "gate_enabled"
    static let gateMinCorners = "gate_min_corners"
    static let gateMaxReprojPx = "gate_max_reproj_px"
    static let gateMinMargin = "gate_min_margin"
    static let gateMaxSpeed = "gate_max_speed"
    static let gateMaxTurn = "gate_max_turn"
    static let gateMaxJumpMm = "gate_max_jump_mm"
    static let gateRecoverFrames = "gate_recover_frames"
    static let gateMinIncidenceDeg = "gate_min_incidence_deg"
    static let gateMinMass = "gate_min_mass"
    static let gateMinRangeMm = "gate_min_range_mm"
    static let gateMaxRangeMm = "gate_max_range_mm"
    static let imuEnabled = "imu_enabled"
    static let imuSmooth = "imu_smooth"
    static let imuRecord = "imu_record"
    static let expertMode = "expert_mode"
    static let keepRaw = "keep_raw"
    static let boardConfirmed = "board_confirmed"
    static let engineOnPc = "engine_on_pc"
    static let enginePc = "engine_pc"
    static let nodePort = "node_port"
    static let nodeStreamPort = "node_stream_port"
    static let nodeCameraId = "node_camera_id"
    static let nodeInterface = "node_interface"
}

/// Everything the Settings screen controls.
struct AppSettings: Equatable {
    struct Board: Equatable, Hashable {
        var squaresX: Int
        var squaresY: Int
        var squareMm: Double
        var markerMm: Double
        var dict: Int

        /// Identifies the board, so changing any number un-confirms it.
        var key: String { "\(squaresX)x\(squaresY)/\(squareMm)/\(markerMm)/\(dict)" }
    }

    /// A printable board from `charuco/boards/boards.json`.
    struct BoardPreset: Identifiable, Equatable {
        let paper: String
        let board: Board

        var id: String { paper }
        var label: String { "\(paper) · \(board.squaresX)×\(board.squaresY) · \(AppSettings.shownNumber(board.squareMm)) mm" }
    }

    struct Draw: Equatable {
        var grid: Bool
        var axes: Bool
        var corners: Bool
        var volume: Bool
        var cloud: Bool
    }

    /// The motion sensors: `enabled` uses the gyroscope (calibration, checks,
    /// branch choice), `smooth` also fuses it into the triangulation pose
    /// (experimental), `record` writes them into scan sessions.
    struct Imu: Equatable {
        var enabled: Bool
        var smooth: Bool
        var record: Bool

        /// Whether the sensors need to run at all.
        var wanted: Bool { enabled || record }
    }

    /// Photo keyframes: `trigger` is "both", "interval" or "motion".
    struct Photos: Equatable {
        var trigger: String
        var intervalS: Double
        var moveMm: Double
        var turnDeg: Double
        var maxSpeedMmS: Double
        var maxTurnDegS: Double
        /// Take photo keyframes during every scan.
        var withScan: Bool
    }

    /// What may enter the scan cloud (`core/algo/src/gate.rs`, whose doc
    /// comments give the reasons for the defaults, mirrored here).
    struct Gate: Equatable {
        var enabled: Bool
        var minCorners: Int
        var maxReprojPx: Double
        var minMargin: Double
        var maxSpeedMmS: Double
        var maxTurnDegS: Double
        var maxJumpMm: Double
        var recoverFrames: Int
        var minIncidenceDeg: Double
        var minMass: Double
        var minRangeMm: Double
        var maxRangeMm: Double
    }

    var targetFps: Int
    var autoResolution: Bool
    /// Longest side of the analysis stream; 0 = the largest the camera offers.
    var maxLongSide: Int
    var cameraId: String
    var manualFocus: Bool
    var focusDiopters: Float
    var manualExposure: Bool
    var exposureUs: Int
    var iso: Int
    /// Tenths of an EV.
    var exposureComp: Int
    var board: Board
    var laserEnabled: Bool
    var laserColor: String
    var laserThresh: Int
    var laserMinSat: Int
    var laserWithoutBoard: Bool
    var volumeHeightMm: Double
    var volumeMarginMm: Double
    var calibViews: Int
    var planeViews: Int
    var aruco3: Bool
    /// Map ring markers and take the pose from them where the board is hidden.
    var ringMarkers: Bool
    var roiTracking: Bool
    var draw: Draw
    var photos: Photos
    var gate: Gate
    var imu: Imu
    /// The four tool modes instead of the guided steps.
    var expertMode: Bool
    /// Beside every scan session, a device capture of what the sensors gave
    /// (`docs/CAPTURE.md`), to replay the scan on a computer.
    var keepRaw: Bool
    /// `board` as last confirmed in the guided Board step, or nil.
    var boardConfirmed: String?
    /// The scan screen's engine runs on a PC at `enginePc`
    /// (`docs/STREAM.md` "Phone-led"), not on this iPhone.
    var engineOnPc = false
    /// The PC's address as typed, `<ip>[:<port>]`; empty when none was given.
    var enginePc = ""

    /// Where the engine runs: nil on this iPhone, else the PC's host and port;
    /// a PC with no good address is ("", 0).
    var engineAt: (host: String, port: Int)? {
        guard engineOnPc else { return nil }
        if let at = StreamClient.parse(enginePc) { return at }
        return (host: "", port: 0)
    }

    var cameraSetup: CameraSetup {
        CameraSetup(fps: targetFps, manualFocus: manualFocus, focusDiopters: focusDiopters,
                    manualExposure: manualExposure, exposureUs: exposureUs, iso: iso, exposureComp: exposureComp)
    }

    static let boardPresets: [BoardPreset] = [
        BoardPreset(paper: "A4", board: Board(squaresX: 4, squaresY: 6, squareMm: 45.0, markerMm: 33.3, dict: 5)),
        BoardPreset(paper: "A3", board: Board(squaresX: 6, squaresY: 8, squareMm: 45.0, markerMm: 33.3, dict: 5)),
        BoardPreset(paper: "A2", board: Board(squaresX: 8, squaresY: 10, squareMm: 45.0, markerMm: 33.3, dict: 5)),
        BoardPreset(paper: "A1", board: Board(squaresX: 9, squaresY: 13, squareMm: 60.0, markerMm: 44.4, dict: 5)),
        BoardPreset(paper: "A0", board: Board(squaresX: 10, squaresY: 14, squareMm: 80.0, markerMm: 59.2, dict: 5)),
    ]

    /// 45.0 → "45", 33.3 → "33.3": the way the board sheets print the numbers.
    static func plain(_ d: Double) -> String {
        d == d.rounded() && abs(d) < 1e15 ? String(Int64(d)) : "\(d)"
    }

    /// `plain` for the screen, with the reader's decimal separator; `plain` stays for files and the wire.
    static func shownNumber(_ d: Double) -> String {
        plain(d).replacingOccurrences(of: ".", with: Locale.current.decimalSeparator ?? ".")
    }

    // MARK: Defaults

    /// The value of every setting that has one before anything was chosen.
    /// `board_confirmed` has none.
    static let defaults: [String: Any] = makeDefaults()

    private static func makeDefaults() -> [String: Any] {
        var d: [String: Any] = [:]
        d[SettingKey.targetFps] = 30
        d[SettingKey.autoResolution] = true
        d[SettingKey.maxLongSide] = 1920
        d[SettingKey.cameraId] = ""
        d[SettingKey.manualFocus] = false
        d[SettingKey.focusTenths] = 30
        d[SettingKey.manualExposure] = false
        d[SettingKey.exposureUs] = 8000
        d[SettingKey.iso] = 400
        d[SettingKey.exposureComp] = 0
        d[SettingKey.boardSquaresX] = 8
        d[SettingKey.boardSquaresY] = 8
        d[SettingKey.boardSquareMm] = 45.0
        d[SettingKey.boardMarkerMm] = 33.3
        d[SettingKey.boardDict] = 5
        d[SettingKey.laserEnabled] = true
        d[SettingKey.laserColor] = "red"
        d[SettingKey.laserThresh] = 12
        d[SettingKey.laserMinSat] = 40
        d[SettingKey.laserWithoutBoard] = true
        d[SettingKey.volumeHeightMm] = 0.0
        d[SettingKey.volumeMarginMm] = 20.0
        d[SettingKey.calibViews] = 64
        d[SettingKey.planeViews] = 10
        d[SettingKey.aruco3] = false
        d[SettingKey.ringMarkers] = false
        d[SettingKey.roiTracking] = true
        d[SettingKey.drawGrid] = true
        d[SettingKey.drawAxes] = true
        d[SettingKey.drawCorners] = true
        d[SettingKey.drawVolume] = true
        d[SettingKey.drawCloud] = true
        d[SettingKey.photoTrigger] = "both"
        d[SettingKey.photoIntervalS] = 5.0
        d[SettingKey.photoMoveMm] = 50.0
        d[SettingKey.photoTurnDeg] = 10.0
        d[SettingKey.photoMaxSpeed] = 40.0
        d[SettingKey.photoMaxTurn] = 8.0
        d[SettingKey.photosWithScan] = true
        d[SettingKey.gateEnabled] = true
        d[SettingKey.gateMinCorners] = 12
        d[SettingKey.gateMaxReprojPx] = 1.2
        d[SettingKey.gateMinMargin] = 3.0
        d[SettingKey.gateMaxSpeed] = 50.0
        d[SettingKey.gateMaxTurn] = 10.0
        d[SettingKey.gateMaxJumpMm] = 3.0
        d[SettingKey.gateRecoverFrames] = 5
        d[SettingKey.gateMinIncidenceDeg] = 15.0
        d[SettingKey.gateMinMass] = 100.0
        d[SettingKey.gateMinRangeMm] = 120.0
        d[SettingKey.gateMaxRangeMm] = 600.0
        d[SettingKey.imuEnabled] = true
        d[SettingKey.imuSmooth] = false
        d[SettingKey.imuRecord] = true
        d[SettingKey.expertMode] = false
        d[SettingKey.keepRaw] = false
        d[SettingKey.engineOnPc] = false
        d[SettingKey.enginePc] = ""
        d[SettingKey.nodePort] = 8080
        d[SettingKey.nodeStreamPort] = 8081
        d[SettingKey.nodeCameraId] = ""
        d[SettingKey.nodeInterface] = ""
        return d
    }

    /// Call once at launch, before any `@AppStorage` reads.
    static func registerDefaults(_ store: UserDefaults = .standard) {
        store.register(defaults: defaults)
    }

    // MARK: Loading and saving

    static func load(from store: UserDefaults = .standard) -> AppSettings {
        func fallback<T>(_ k: String, _ d: T) -> T { defaults[k] as? T ?? d }
        func str(_ k: String) -> String {
            store.string(forKey: k) ?? fallback(k, "")
        }
        func flag(_ k: String) -> Bool {
            (store.object(forKey: k) as? NSNumber)?.boolValue ?? fallback(k, false)
        }
        // numbers may be stored as numbers or as typed text
        func int(_ k: String) -> Int {
            let d: Int = fallback(k, 0)
            if let n = store.object(forKey: k) as? NSNumber { return n.intValue }
            if let s = store.object(forKey: k) as? String { return Int(s.trimmingCharacters(in: .whitespaces)) ?? d }
            return d
        }
        func dbl(_ k: String) -> Double {
            let d: Double = fallback(k, 0)
            if let n = store.object(forKey: k) as? NSNumber { return n.doubleValue }
            if let s = store.object(forKey: k) as? String {
                return Double(s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")) ?? d
            }
            return d
        }

        let board = Board(
            squaresX: int(SettingKey.boardSquaresX),
            squaresY: int(SettingKey.boardSquaresY),
            squareMm: dbl(SettingKey.boardSquareMm),
            markerMm: dbl(SettingKey.boardMarkerMm),
            dict: int(SettingKey.boardDict))
        let draw = Draw(
            grid: flag(SettingKey.drawGrid),
            axes: flag(SettingKey.drawAxes),
            corners: flag(SettingKey.drawCorners),
            volume: flag(SettingKey.drawVolume),
            cloud: flag(SettingKey.drawCloud))
        let photos = Photos(
            trigger: str(SettingKey.photoTrigger),
            intervalS: dbl(SettingKey.photoIntervalS),
            moveMm: dbl(SettingKey.photoMoveMm),
            turnDeg: dbl(SettingKey.photoTurnDeg),
            maxSpeedMmS: dbl(SettingKey.photoMaxSpeed),
            maxTurnDegS: dbl(SettingKey.photoMaxTurn),
            withScan: flag(SettingKey.photosWithScan))
        let gate = Gate(
            enabled: flag(SettingKey.gateEnabled),
            minCorners: max(4, int(SettingKey.gateMinCorners)),
            maxReprojPx: dbl(SettingKey.gateMaxReprojPx),
            minMargin: dbl(SettingKey.gateMinMargin),
            maxSpeedMmS: dbl(SettingKey.gateMaxSpeed),
            maxTurnDegS: dbl(SettingKey.gateMaxTurn),
            maxJumpMm: dbl(SettingKey.gateMaxJumpMm),
            recoverFrames: max(0, int(SettingKey.gateRecoverFrames)),
            minIncidenceDeg: dbl(SettingKey.gateMinIncidenceDeg),
            minMass: dbl(SettingKey.gateMinMass),
            minRangeMm: dbl(SettingKey.gateMinRangeMm),
            maxRangeMm: dbl(SettingKey.gateMaxRangeMm))
        let imu = Imu(
            enabled: flag(SettingKey.imuEnabled),
            smooth: flag(SettingKey.imuSmooth),
            record: flag(SettingKey.imuRecord))

        return AppSettings(
            targetFps: min(120, max(5, int(SettingKey.targetFps))),
            autoResolution: flag(SettingKey.autoResolution),
            maxLongSide: int(SettingKey.maxLongSide),
            cameraId: str(SettingKey.cameraId),
            manualFocus: flag(SettingKey.manualFocus),
            focusDiopters: Float(int(SettingKey.focusTenths)) / 10,
            manualExposure: flag(SettingKey.manualExposure),
            exposureUs: int(SettingKey.exposureUs),
            iso: int(SettingKey.iso),
            exposureComp: int(SettingKey.exposureComp),
            board: board,
            laserEnabled: flag(SettingKey.laserEnabled),
            laserColor: str(SettingKey.laserColor),
            laserThresh: int(SettingKey.laserThresh),
            laserMinSat: int(SettingKey.laserMinSat),
            laserWithoutBoard: flag(SettingKey.laserWithoutBoard),
            volumeHeightMm: dbl(SettingKey.volumeHeightMm),
            volumeMarginMm: dbl(SettingKey.volumeMarginMm),
            calibViews: int(SettingKey.calibViews),
            planeViews: int(SettingKey.planeViews),
            aruco3: flag(SettingKey.aruco3),
            ringMarkers: flag(SettingKey.ringMarkers),
            roiTracking: flag(SettingKey.roiTracking),
            draw: draw,
            photos: photos,
            gate: gate,
            imu: imu,
            expertMode: flag(SettingKey.expertMode),
            keepRaw: flag(SettingKey.keepRaw),
            boardConfirmed: store.string(forKey: SettingKey.boardConfirmed),
            engineOnPc: flag(SettingKey.engineOnPc),
            enginePc: str(SettingKey.enginePc).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Make `b` the board in the settings.
    static func saveBoard(_ b: Board, to store: UserDefaults = .standard) {
        store.set(b.squaresX, forKey: SettingKey.boardSquaresX)
        store.set(b.squaresY, forKey: SettingKey.boardSquaresY)
        store.set(b.squareMm, forKey: SettingKey.boardSquareMm)
        store.set(b.markerMm, forKey: SettingKey.boardMarkerMm)
        store.set(b.dict, forKey: SettingKey.boardDict)
    }

    static func saveBoard(_ b: Board) { saveBoard(b, to: .standard) }

    // MARK: The core's configuration

    /// The core's `Config` JSON (`core/algo/src/config.rs`). `guess` takes
    /// the place of the camera's own estimate of its matrix.
    func nativeConfig(camera: CameraInfo?, guess: IntrinsicsGuess?) -> JSON {
        var o = JSON.obj([:])
        o.put("board", JSON.obj([
            "squares_x": board.squaresX,
            "squares_y": board.squaresY,
            "square_mm": board.squareMm,
            "marker_mm": board.markerMm,
            "dict": board.dict,
        ]))
        o.put("laser", JSON.obj([
            "enabled": laserEnabled,
            "color": laserColor,
            "thresh": laserThresh,
            "min_sat": laserMinSat,
            "without_board": laserWithoutBoard,
        ]))
        o.put("volume", JSON.obj(["height_mm": volumeHeightMm, "margin_mm": volumeMarginMm]))
        o.put("detector", JSON.obj(["aruco3": aruco3, "roi_tracking": roiTracking]))
        o.put("markers", JSON.obj(["enabled": ringMarkers]))
        o.put("draw", JSON.obj([
            "grid": draw.grid,
            "axes": draw.axes,
            "corners": draw.corners,
            "volume": draw.volume,
            "cloud": draw.cloud,
        ]))

        var cam = JSON.obj(["id": camera?.id ?? cameraId])
        if let g = guess ?? camera?.guess { cam.put("guess", g.json) }
        if manualFocus, camera?.manualFocus == true { cam.put("focus_diopters", Double(focusDiopters)) }
        if camera != nil { cam.put("timestamp_source", HostClock.timestampSource) }
        o.put("camera", cam)

        var motion = JSON.obj([
            "enabled": imu.enabled,
            "smooth": imu.smooth,
            "record": imu.record,
            // every timestamp is host time: there is no second clock to guess
            "boot_minus_mono_ns": 0,
            "requested_hz": MotionSource.requestedHz,
        ])
        let sensors = MotionSource.shared.sensors
        if !sensors.isEmpty { motion.put("sensors", JSON.array(sensors.map(\.json))) }
        o.put("imu", motion)

        // a trigger that is not selected is sent as 0 = off
        let interval = photos.trigger != "motion"
        let moving = photos.trigger != "interval"
        o.put("keyframes", JSON.obj([
            "interval_s": interval ? photos.intervalS : 0.0,
            "move_mm": moving ? photos.moveMm : 0.0,
            "turn_deg": moving ? photos.turnDeg : 0.0,
            "max_speed_mm_s": photos.maxSpeedMmS,
            "max_turn_deg_s": photos.maxTurnDegS,
        ]))

        var g = JSON.obj([
            "enabled": gate.enabled,
            "min_corners": gate.minCorners,
            "max_reproj_px": gate.maxReprojPx,
            "min_margin": gate.minMargin,
            "max_speed_mm_s": gate.maxSpeedMmS,
            "max_turn_deg_s": gate.maxTurnDegS,
        ])
        g.put("max_jump_mm", gate.maxJumpMm)
        g.put("recover_frames", gate.recoverFrames)
        g.put("min_incidence_deg", gate.minIncidenceDeg)
        g.put("min_mass", gate.minMass)
        g.put("min_range_mm", gate.minRangeMm)
        g.put("max_range_mm", gate.maxRangeMm)
        o.put("gate", g)

        o.put("calib_views", calibViews)
        o.put("plane_views", planeViews)
        return o
    }
}
