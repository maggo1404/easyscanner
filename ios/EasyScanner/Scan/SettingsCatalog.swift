import Foundation

/// A setting's value as UserDefaults holds it.
enum SettingValue: Hashable {
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)

    /// What `UserDefaults.set` and `@AppStorage` take.
    var any: Any {
        switch self {
        case .bool(let v): v
        case .int(let v): v
        case .double(let v): v
        case .string(let v): v
        }
    }
}

struct SettingOption: Identifiable {
    let value: SettingValue
    let label: LocalizedStringResource

    var id: SettingValue { value }
}

/// Where a row without a value of its own leads.
enum SettingDestination: Hashable {
    /// Another screen of `SettingsCatalog`, by its id.
    case screen(String)
    /// The hosted mode's screen, where a PC controls the iPhone.
    case hostedMode
}

/// A number typed into a field.
struct NumberSpec {
    var unit: LocalizedStringResource?
    /// "≥" for a floor, "≤" for a ceiling, "" for neither.
    var bound: String = ""
    var integer = false
    var range: ClosedRange<Double>?
}

enum SettingKind {
    case toggle
    /// Whole numbers in steps.
    case slider(range: ClosedRange<Int>, step: Int, unit: LocalizedStringResource?)
    case choice([SettingOption])
    /// A choice whose options are the device's cameras (`SettingsCatalog.cameraOptions`).
    case camera
    case number(NumberSpec)
    /// Free text; `message` explains what to type.
    case text(message: LocalizedStringResource)
    case link(SettingDestination)
    /// Only words: a note, or the version.
    case info
}

/// When a row can be changed (or, for a note, is shown).
enum SettingCondition {
    case isOn(String)
    case isOff(String)
    case textIsNot(String, String)

    func holds(in store: UserDefaults = .standard) -> Bool {
        func on(_ key: String) -> Bool {
            (store.object(forKey: key) as? NSNumber)?.boolValue ?? (AppSettings.defaults[key] as? Bool ?? false)
        }
        switch self {
        case .isOn(let key): return on(key)
        case .isOff(let key): return !on(key)
        case .textIsNot(let key, let text):
            return (store.string(forKey: key) ?? (AppSettings.defaults[key] as? String ?? "")) != text
        }
    }
}

struct SettingItem: Identifiable {
    /// The UserDefaults key; for a link or a note only the row's name.
    let key: String
    let title: LocalizedStringResource
    var explanation: LocalizedStringResource? = nil
    let kind: SettingKind
    /// The row is greyed while this does not hold.
    var enabledWhen: SettingCondition? = nil
    /// The row is left out while this does not hold.
    var visibleWhen: SettingCondition? = nil

    var id: String { key }

    var defaultValue: SettingValue? { SettingsCatalog.value(of: AppSettings.defaults[key]) }
}

struct SettingsSection: Identifiable {
    let id: String
    var title: LocalizedStringResource? = nil
    var footer: LocalizedStringResource? = nil
    let items: [SettingItem]
}

struct SettingsScreen: Identifiable {
    let id: String
    let title: LocalizedStringResource
    /// The line under the row that opens the screen.
    var note: LocalizedStringResource? = nil
    let sections: [SettingsSection]
}

/// A font that ships inside the app, with its licence file.
struct FontLicence: Identifiable {
    let name: String
    let note: LocalizedStringResource
    let asset: String

    var id: String { asset }
}

/// Every setting of the app as data: what the settings screens show.
enum SettingsCatalog {
    static let mainId = "main"
    static let boardId = "board"
    static let photosId = "photos"
    static let cameraId = "camera"
    static let detectorId = "detector"
    static let gatesId = "gates"
    static let motionId = "motion"
    static let calibrationId = "calibration"
    static let performanceId = "performance"
    static let engineId = "engine"
    static let hostedId = "hosted"
    static let aboutId = "about"

    static var screens: [SettingsScreen] {
        [main, board, photoTiming, camera, detector, gates, motion, calibration, performance, engine, hostedConnection, about]
    }

    static func screen(_ id: String) -> SettingsScreen? { screens.first { $0.id == id } }

    static var items: [SettingItem] { screens.flatMap { $0.sections.flatMap(\.items) } }

    static func item(_ key: String) -> SettingItem? { items.first { $0.key == key } }

    /// OpenCV's `PredefinedDictionaryType`, by id.
    static let arucoDictionaries = [
        "DICT_4X4_50", "DICT_4X4_100", "DICT_4X4_250", "DICT_4X4_1000",
        "DICT_5X5_50", "DICT_5X5_100", "DICT_5X5_250", "DICT_5X5_1000",
        "DICT_6X6_50", "DICT_6X6_100", "DICT_6X6_250", "DICT_6X6_1000",
        "DICT_7X7_50", "DICT_7X7_100", "DICT_7X7_250", "DICT_7X7_1000",
        "DICT_ARUCO_ORIGINAL", "DICT_APRILTAG_16h5", "DICT_APRILTAG_25h9",
        "DICT_APRILTAG_36h10", "DICT_APRILTAG_36h11", "DICT_ARUCO_MIP_36h12",
    ]

    static func dictName(_ id: Int) -> String {
        arucoDictionaries.indices.contains(id) ? arucoDictionaries[id] : String(id)
    }

    static let fontLicences: [FontLicence] = [
        FontLicence(name: "Rajdhani", note: "Display type · SIL Open Font License 1.1", asset: "OFL-Rajdhani"),
        FontLicence(name: "Geist", note: "Text · SIL Open Font License 1.1", asset: "OFL-Geist"),
        FontLicence(name: "Geist Mono", note: "Data · SIL Open Font License 1.1", asset: "OFL-GeistMono"),
    ]

    /// The back cameras of this device for the `.camera` row.
    static func cameraOptions(_ settings: AppSettings = AppSettings.load()) -> [SettingOption] {
        CameraInfo.all(fps: settings.targetFps, maxLongSide: 0).map { info in
            let name: String
            switch info.lens {
            case .wide: name = String(localized: "Main camera")
            case .ultraWide: name = String(localized: "Ultra-wide camera")
            case .tele: name = String(localized: "Tele camera")
            }
            let focal = info.equivalentFocalMm.map { fmt(" · %.0f mm", $0) } ?? ""
            return SettingOption(value: .string(info.id), label: "\(name + focal)")
        }
    }

    // MARK: Screens

    private static func toggle(_ key: String, _ title: LocalizedStringResource, _ explanation: LocalizedStringResource? = nil,
                               enabledWhen: SettingCondition? = nil) -> SettingItem {
        SettingItem(key: key, title: title, explanation: explanation, kind: .toggle, enabledWhen: enabledWhen)
    }

    private static func link(_ key: String, _ title: LocalizedStringResource, _ explanation: LocalizedStringResource?,
                             _ to: SettingDestination) -> SettingItem {
        SettingItem(key: key, title: title, explanation: explanation, kind: .link(to))
    }

    private static func number(_ key: String, _ title: LocalizedStringResource, _ explanation: LocalizedStringResource?,
                               _ spec: NumberSpec, enabledWhen: SettingCondition? = nil) -> SettingItem {
        SettingItem(key: key, title: title, explanation: explanation, kind: .number(spec), enabledWhen: enabledWhen)
    }

    private static func slider(_ key: String, _ title: LocalizedStringResource, _ explanation: LocalizedStringResource?,
                               _ range: ClosedRange<Int>, step: Int = 1, unit: LocalizedStringResource? = nil,
                               enabledWhen: SettingCondition? = nil) -> SettingItem {
        SettingItem(key: key, title: title, explanation: explanation,
                    kind: .slider(range: range, step: step, unit: unit), enabledWhen: enabledWhen)
    }

    private static func choice(_ key: String, _ title: LocalizedStringResource, _ explanation: LocalizedStringResource?,
                               _ options: [SettingOption]) -> SettingItem {
        SettingItem(key: key, title: title, explanation: explanation, kind: .choice(options))
    }

    private static func option(_ value: String, _ label: LocalizedStringResource) -> SettingOption {
        SettingOption(value: .string(value), label: label)
    }

    private static func option(_ value: Int, _ label: LocalizedStringResource) -> SettingOption {
        SettingOption(value: .int(value), label: label)
    }

    static var main: SettingsScreen {
        let laserColours = [
            option("red", "Red / Pink / Magenta"),
            option("green", "Green"),
            option("auto", "Auto (Both)"),
        ]
        let boardItems = [link("screen_board", "Printed Board", nil, .screen(boardId))]
        let laserItems = [
            toggle(SettingKey.laserEnabled, "Detect the laser stripe", "Off, the scanner only tracks the board"),
            choice(SettingKey.laserColor, "Laser colour", nil, laserColours),
        ]
        let photoItems = [
            toggle(SettingKey.photosWithScan, "Take photos during every scan",
                   "Posed full-resolution photos beside the laser cloud, for a textured mesh"),
            link("screen_photos", "Photo Timing", nil, .screen(photosId)),
        ]
        let general = [
            toggle(SettingKey.imuEnabled, "Use the gyroscope",
                   "Calibrates itself against the board while you turn the \(DeviceName.current), then checks every board pose against the gyroscope and gravity and settles ambiguous ones"),
            toggle(SettingKey.ringMarkers, "Ring markers",
                   "Stick them on and around the object. The app maps them while the board is in view, then keeps scanning by them where the object hides the board"),
            toggle(SettingKey.expertMode, "Expert mode",
                   "The four tool modes (View, Camera, Laser, Scan) instead of the guided steps; unlocks the scan gates"),
            toggle(SettingKey.keepRaw, "Keep raw data",
                   "Every scan also keeps what the sensors gave (film, motion sensors, photos, the engine's inputs) in a capture beside it (captures), to replay it on a computer. A few hundred MB a minute"),
        ]
        let hosted = [
            link("node_open", "Let a PC control this \(DeviceName.current)",
                 "A program on a PC takes over the camera and the motion sensors. You choose the network it connects over: Wi-Fi, hotspot, cable or VPN",
                 .hostedMode),
            link("screen_hosted", "Connection", "The port the \(DeviceName.current) listens on", .screen(hostedId)),
        ]
        let advanced = [
            link("screen_camera", "Camera & Exposure", "Back camera, focus lock, exposure", .screen(cameraId)),
            link("screen_detector", "Detector & Overlay", "Board and laser detection, the working volume, what the picture shows", .screen(detectorId)),
            link("screen_gates", "Scan Gates", "Which frames and points may enter the cloud; changed in expert mode", .screen(gatesId)),
            link("screen_motion", "Motion Sensors", "Gyroscope smoothing and sensor recording", .screen(motionId)),
            link("screen_calibration", "Calibration", "How much the camera and laser calibrations collect", .screen(calibrationId)),
            link("screen_performance", "Performance", "Frame rate and analysis resolution", .screen(performanceId)),
            link("screen_engine", "Engine", "Where the scan's engine runs: this \(DeviceName.current), or a PC on this network", .screen(engineId)),
        ]
        let aboutItems = [link("screen_about", "About Easy Scanner", nil, .screen(aboutId))]
        return SettingsScreen(id: mainId, title: "Settings", sections: [
            SettingsSection(id: "board", title: "Board", items: boardItems),
            SettingsSection(id: "laser", title: "Laser", items: laserItems),
            SettingsSection(id: "photos", title: "Photos", items: photoItems),
            SettingsSection(id: "general", title: "General", items: general),
            SettingsSection(id: "hosted", title: "Hosted Mode", items: hosted),
            SettingsSection(id: "advanced", title: "Advanced", items: advanced),
            SettingsSection(id: "about", title: "About", items: aboutItems),
        ])
    }

    static var board: SettingsScreen {
        let grid = [
            number(SettingKey.boardSquaresX, "Squares along X", nil, NumberSpec(integer: true, range: 2...200)),
            number(SettingKey.boardSquaresY, "Squares along Y", nil, NumberSpec(integer: true, range: 2...200)),
        ]
        let size = [
            number(SettingKey.boardSquareMm, "Square size", nil, NumberSpec(unit: "mm", range: 1...10_000)),
            number(SettingKey.boardMarkerMm, "Marker size", "The black marker inside a white square", NumberSpec(unit: "mm", range: 1...10_000)),
        ]
        let markers = [
            number(SettingKey.boardDict, "Marker dictionary", "OpenCV's predefined ArUco dictionary", NumberSpec(integer: true, range: 0...21)),
        ]
        return SettingsScreen(id: boardId, title: "Printed Board", sections: [
            SettingsSection(id: "grid", title: "Grid", items: grid),
            SettingsSection(id: "size", title: "Size", items: size),
            SettingsSection(id: "markers", title: "Markers",
                            footer: "The numbers printed on the sheet. Changing any of them asks the Board step to confirm the board again.",
                            items: markers),
        ])
    }

    static var photoTiming: SettingsScreen {
        let triggers = [
            option("both", "Interval or Movement, Whichever First"),
            option("interval", "Every N Seconds"),
            option("motion", "On Movement"),
        ]
        // only the chosen trigger's numbers count: the other one is sent as 0 = off
        let timed = SettingCondition.textIsNot(SettingKey.photoTrigger, "motion")
        let moved = SettingCondition.textIsNot(SettingKey.photoTrigger, "interval")
        let trigger = [
            choice(SettingKey.photoTrigger, "When to take a photo", nil, triggers),
            number(SettingKey.photoIntervalS, "Time between photos", nil, NumberSpec(unit: "s", range: 0...3600), enabledWhen: timed),
            number(SettingKey.photoMoveMm, "Distance moved", "Since the last photo", NumberSpec(unit: "mm", range: 0...10_000), enabledWhen: moved),
            number(SettingKey.photoTurnDeg, "Angle turned", "Since the last photo", NumberSpec(unit: "°", range: 0...360), enabledWhen: moved),
        ]
        let steady = [
            number(SettingKey.photoMaxSpeed, "Wait while moving faster than",
                   "Motion blurs a photo: it waits until the \(DeviceName.current) is this steady", NumberSpec(unit: "mm/s", range: 0...100_000)),
            number(SettingKey.photoMaxTurn, "Wait while turning faster than", nil, NumberSpec(unit: "°/s", range: 0...10_000)),
        ]
        return SettingsScreen(id: photosId, title: "Photo Timing", sections: [
            SettingsSection(id: "trigger", title: "Trigger", items: trigger),
            SettingsSection(id: "steadiness", title: "Steadiness", items: steady),
        ])
    }

    static var camera: SettingsScreen {
        let cameraItems = [SettingItem(key: SettingKey.cameraId, title: "Back camera", kind: .camera)]
        let focus = [
            toggle(SettingKey.manualFocus, "Manual focus", "Lock the lens: a calibration only holds at the focus it was taken at"),
            slider(SettingKey.focusTenths, "Focus distance",
                   "Tenths of a lens step: 0 is farthest, 10.0 nearest. The \(DeviceName.current) gives no distance for them",
                   0...100, enabledWhen: .isOn(SettingKey.manualFocus)),
        ]
        let manual = SettingCondition.isOn(SettingKey.manualExposure)
        let exposure = [
            toggle(SettingKey.manualExposure, "Manual exposure", "A short exposure makes the laser stand out"),
            slider(SettingKey.exposureUs, "Exposure time", "The slider is in microseconds", 100...33_000, step: 100, unit: "µs", enabledWhen: manual),
            slider(SettingKey.iso, "Sensitivity (ISO)", "Higher is brighter, and noisier", 50...3200, step: 50, enabledWhen: manual),
            slider(SettingKey.exposureComp, "Auto-exposure compensation", "In tenths of an EV; below 0 is darker", -40...40),
        ]
        return SettingsScreen(id: cameraId, title: "Camera & Exposure", note: "Back camera, focus lock, exposure", sections: [
            SettingsSection(id: "camera", title: "Camera", items: cameraItems),
            SettingsSection(id: "focus", title: "Focus", items: focus),
            SettingsSection(id: "exposure", title: "Exposure", items: exposure),
        ])
    }

    static var detector: SettingsScreen {
        let boardItems = [
            toggle(SettingKey.aruco3, "Fast board detection (ArUco3)",
                   "Faster on large boards, but loses small or distant ones, and the auto resolution makes boards small"),
            toggle(SettingKey.roiTracking, "Track the board", "Search near its last position first, the whole picture on a miss"),
        ]
        let laser = [
            slider(SettingKey.laserThresh, "Stripe response floor", "Lower finds fainter stripes, and more false ones", 1...80),
            slider(SettingKey.laserMinSat, "Minimum colour saturation", "How colourful a pixel must be to count as laser light", 0...200),
            toggle(SettingKey.laserWithoutBoard, "Search without the board",
                   "Look for the stripe in the whole picture when no board pose is known: shown, not measured"),
        ]
        let volume = [
            number(SettingKey.volumeHeightMm, "Volume height", "Above the board; 0 = the board's longer side",
                   NumberSpec(unit: "mm", range: 0...10_000)),
            number(SettingKey.volumeMarginMm, "Volume margin", "How far the volume reaches past the board's edges",
                   NumberSpec(unit: "mm", range: 0...10_000)),
        ]
        let overlay = [
            toggle(SettingKey.drawGrid, "Board grid"),
            toggle(SettingKey.drawAxes, "Board axes"),
            toggle(SettingKey.drawCorners, "Detected corners"),
            toggle(SettingKey.drawVolume, "Working volume"),
            toggle(SettingKey.drawCloud, "Scan cloud"),
        ]
        return SettingsScreen(id: detectorId, title: "Detector & Overlay", sections: [
            SettingsSection(id: "boardDetector", title: "Board Detector", items: boardItems),
            SettingsSection(id: "laserDetector", title: "Laser Detector", items: laser),
            SettingsSection(id: "volume", title: "Working Volume", items: volume),
            SettingsSection(id: "overlay", title: "Overlay", items: overlay),
        ])
    }

    static var gates: SettingsScreen {
        let expert = SettingCondition.isOn(SettingKey.expertMode)
        func gate(_ key: String, _ title: LocalizedStringResource, _ explanation: LocalizedStringResource?, _ spec: NumberSpec) -> SettingItem {
            number(key, title, explanation, spec, enabledWhen: expert)
        }
        var locked = SettingItem(key: "gates_locked", title: "Turn on expert mode to change these. They keep wrong points out of the cloud.", kind: .info)
        locked.visibleWhen = .isOff(SettingKey.expertMode)
        let main = [
            toggle(SettingKey.gateEnabled, "Filter the scan cloud",
                   "Keep a frame's points only when its board pose is trustworthy, and only points that measure well", enabledWhen: expert),
        ]
        let pose = [
            gate(SettingKey.gateMinCorners, "Board corners seen", "A pose from a few corners has a weak tilt",
                 NumberSpec(unit: "corners", bound: "≥", integer: true, range: 0...10_000)),
            gate(SettingKey.gateMaxReprojPx, "Board fit error", "How far the detected corners may sit from the fitted pose",
                 NumberSpec(unit: "px RMS", bound: "≤", range: 0...1000)),
            gate(SettingKey.gateMinMargin, "Lead over the flipped pose",
                 "How many times better the pose must fit than its mirror image; below 3 the view is ambiguous: tilt the \(DeviceName.current)",
                 NumberSpec(unit: "×", bound: "≥", range: 0...1000)),
            gate(SettingKey.gateMaxJumpMm, "Pose jump", "Against the motion predicted from the last quarter second",
                 NumberSpec(unit: "mm", bound: "≤", range: 0...10_000)),
            gate(SettingKey.gateMaxSpeed, "Moving speed", "The rolling shutter skews the picture while the \(DeviceName.current) moves",
                 NumberSpec(unit: "mm/s", bound: "≤", range: 0...100_000)),
            gate(SettingKey.gateMaxTurn, "Turning speed", nil, NumberSpec(unit: "°/s", bound: "≤", range: 0...10_000)),
            gate(SettingKey.gateRecoverFrames, "Steady frames after a rejected one", "A pose coming back from a flip wobbles for a few frames",
                 NumberSpec(unit: "frames", integer: true, range: 0...10_000)),
        ]
        let points = [
            gate(SettingKey.gateMinRangeMm, "Nearest point", "Closer, the stripe is out of focus",
                 NumberSpec(unit: "mm", bound: "≥", range: 0...100_000)),
            gate(SettingKey.gateMaxRangeMm, "Farthest point", "The depth error grows with the square of the range",
                 NumberSpec(unit: "mm", bound: "≤", range: 0...100_000)),
            gate(SettingKey.gateMinIncidenceDeg, "Ray angle to the laser plane", "The depth error grows as 1/sin of it",
                 NumberSpec(unit: "°", bound: "≥", range: 0...90)),
            gate(SettingKey.gateMinMass, "Faintest stripe peak", "The peak's response mass, in the detector's 1920-px units",
                 NumberSpec(bound: "≥", range: 0...1_000_000)),
        ]
        return SettingsScreen(id: gatesId, title: "Scan Gates", sections: [
            SettingsSection(id: "locked", items: [locked]),
            SettingsSection(id: "gate", title: "Gate", items: main),
            SettingsSection(id: "pose", title: "Board Pose", items: pose),
            SettingsSection(id: "points", title: "Points", items: points),
        ])
    }

    static var motion: SettingsScreen {
        let gyroscope = [
            toggle(SettingKey.imuSmooth, "Smooth the rotation with the gyroscope",
                   "Experimental: steadier scan points, but a gyro calibration error then reaches the cloud. Needs the gyroscope on.",
                   enabledWhen: .isOn(SettingKey.imuEnabled)),
        ]
        let recording = [
            toggle(SettingKey.imuRecord, "Record the motion sensors",
                   "Gyroscope and accelerometer into each scan session (imu.bin), for the reconstruction"),
        ]
        return SettingsScreen(id: motionId, title: "Motion Sensors", sections: [
            SettingsSection(id: "gyroscope", title: "Gyroscope", items: gyroscope),
            SettingsSection(id: "recording", title: "Recording", items: recording),
        ])
    }

    static var calibration: SettingsScreen {
        let views = [
            slider(SettingKey.calibViews, "Camera calibration views", "Board views collected before each solve", 8...128),
            slider(SettingKey.planeViews, "Laser plane lines", "Distinct stripe lines collected before the plane fit; two more check it", 3...32),
        ]
        return SettingsScreen(id: calibrationId, title: "Calibration", sections: [
            SettingsSection(id: "views", title: "Views", items: views),
        ])
    }

    static var performance: SettingsScreen {
        let rates = [option(15, "15 fps"), option(24, "24 fps"), option(30, "30 fps"), option(60, "60 fps")]
        let sides = [
            option(0, "Camera Maximum"),
            option(4000, "4000 px"),
            option(3264, "3264 px"),
            option(2560, "2560 px"),
            option(1920, "1920 px"),
            option(1600, "1600 px"),
            option(1280, "1280 px"),
            option(960, "960 px"),
            option(640, "640 px"),
        ]
        let rate = [choice(SettingKey.targetFps, "Target frame rate", nil, rates)]
        let resolution = [
            toggle(SettingKey.autoResolution, "Auto resolution",
                   "Lower the analysis resolution until processing keeps up with the frame rate, and raise it again when there is headroom"),
            choice(SettingKey.maxLongSide, "Maximum resolution", "Where auto starts; the fixed size when auto is off", sides),
        ]
        return SettingsScreen(id: performanceId, title: "Performance", sections: [
            SettingsSection(id: "frameRate", title: "Frame Rate", items: rate),
            SettingsSection(id: "resolution", title: "Resolution", items: resolution),
        ])
    }

    static var engine: SettingsScreen {
        let message: LocalizedStringResource = "The PC's address on this network: an IP address, or a name ending in .local, then a colon and the port, which is 8090 when it is left out. For example 192.168.0.215:8090."
        var address = SettingItem(key: SettingKey.enginePc, title: "The PC's address",
                                  explanation: "The address easyscanner-host shows, on this network", kind: .text(message: message))
        address.enabledWhen = .isOn(SettingKey.engineOnPc)
        let items = [
            toggle(SettingKey.engineOnPc, "Run the engine on a PC",
                   "Off: this \(DeviceName.current) runs the engine. On: the scan screen streams the camera and the motion sensors to easyscanner-host on a PC on this network, which runs the engine and writes the capture; the \(DeviceName.current) shows its results and keeps the calibrations it saves"),
            address,
        ]
        return SettingsScreen(id: engineId, title: "Engine", sections: [SettingsSection(id: "engine", title: "Engine", items: items)])
    }

    static var hostedConnection: SettingsScreen {
        let ports = NumberSpec(integer: true, range: 1024...65535)
        let items = [
            number(SettingKey.nodePort, "Port",
                   "The port the \(DeviceName.current) listens on while a PC controls it, 1024 to 65535. The PC reaches the \(DeviceName.current) at http://, the \(DeviceName.current)'s address, a colon and this port.",
                   ports),
            number(SettingKey.nodeStreamPort, "Stream port",
                   "The port a PC connects to for a live stream of the camera, 1024 to 65535. Never the port above: when they are the same, the next one is used.",
                   ports),
        ]
        return SettingsScreen(id: hostedId, title: "Connection", sections: [SettingsSection(id: "listening", title: "Listening", items: items)])
    }

    static var about: SettingsScreen {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        let items = [
            SettingItem(key: "about_version", title: "Version", explanation: "\(version) · build \(build)", kind: .info),
            SettingItem(key: "about_maker", title: "Made by", explanation: "RawMechatronics", kind: .info),
        ]
        return SettingsScreen(id: aboutId, title: "About Easy Scanner", sections: [SettingsSection(id: "app", title: "Easy Scanner", items: items)])
    }

    // MARK: Values

    static func value(of any: Any?) -> SettingValue? {
        if let v = any as? Bool { return .bool(v) }
        if let v = any as? Int { return .int(v) }
        if let v = any as? Double { return .double(v) }
        if let v = any as? String { return .string(v) }
        return nil
    }

    /// The stored value in the type of the key's default.
    static func stored(_ key: String, in store: UserDefaults = .standard) -> SettingValue? {
        let fallback = value(of: AppSettings.defaults[key])
        guard let object = store.object(forKey: key) else { return fallback }
        let number = object as? NSNumber
        switch fallback {
        case .bool?: return number.map { SettingValue.bool($0.boolValue) } ?? fallback
        case .int?: return number.map { SettingValue.int($0.intValue) } ?? fallback
        case .double?: return number.map { SettingValue.double($0.doubleValue) } ?? fallback
        default: return (object as? String).map { SettingValue.string($0) } ?? fallback
        }
    }

    /// The row's value as its second line says it.
    static func valueText(_ item: SettingItem, in store: UserDefaults = .standard) -> String {
        let now = stored(item.key, in: store)
        switch item.kind {
        case .choice(let options):
            return options.first { $0.value == now }.map { String(localized: $0.label) } ?? ""
        case .slider(_, _, let unit):
            guard case .int(let v) = now else { return "" }
            return sliderText(item.key, v, unit: unit)
        case .number(let spec):
            let text: String
            switch now {
            case .int(let v): text = String(v)
            case .double(let v): text = AppSettings.shownNumber(v)
            default: return ""
            }
            if item.key == SettingKey.boardDict, let id = Int(text) { return "\(text) · \(dictName(id))" }
            return withUnit(text, spec.unit.map { String(localized: $0) } ?? "", spec.bound)
        case .text:
            if case .string(let s) = now { return s }
            return ""
        case .camera:
            if case .string(let s) = now { return cameraOptions().first { $0.value == .string(s) }.map { String(localized: $0.label) } ?? "" }
            return ""
        case .toggle, .link, .info:
            return ""
        }
    }

    /// What a slider's raw number means.
    static func sliderText(_ key: String, _ value: Int, unit: LocalizedStringResource?) -> String {
        switch key {
        case SettingKey.focusTenths:
            return shown("%.1f D", Double(value) / 10)
        case SettingKey.exposureUs:
            let time = value < 1000 ? "\(value) µs" : "\(AppSettings.shownNumber(Double(value) / 1000)) ms"
            return "\(time) · 1/\(shutterDenominator(value)) s"
        case SettingKey.exposureComp:
            return value == 0 ? "0 EV" : shown("%+.1f EV", Double(value) / 10)
        default:
            return withUnit(String(value), unit.map { String(localized: $0) } ?? "")
        }
    }

    /// An exposure time as the shutter-speed denominator photographers read: 8000 µs → 1/125 s.
    static func shutterDenominator(_ us: Int) -> Int { Int((1e6 / Double(max(1, us))).rounded()) }

    /// "≥ 12 corners", "1.2 px RMS", "10°": a space before a unit that starts
    /// with a letter (µ included), none before ° or ×.
    static func withUnit(_ value: String, _ unit: String, _ bound: String = "") -> String {
        var out = bound.isEmpty ? value : "\(bound) \(value)"
        if let first = unit.first {
            if first.isLetter { out += " " }
            out += unit
        }
        return out
    }

    /// Store what was typed into a number or text row; the reason when it is refused.
    static func store(_ text: String, for item: SettingItem, in store: UserDefaults = .standard) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch item.kind {
        case .number(let spec):
            let refusal = String(localized: "Not a valid number for this setting")
            if spec.integer {
                guard let v = Int(trimmed), spec.range.map({ $0.contains(Double(v)) }) ?? true else { return refusal }
                store.set(v, forKey: item.key)
            } else {
                guard let v = Double(trimmed.replacingOccurrences(of: ",", with: ".")), v.isFinite,
                      spec.range.map({ $0.contains(v) }) ?? true else { return refusal }
                store.set(v, forKey: item.key)
            }
            return nil
        case .text:
            if item.key == SettingKey.enginePc, StreamClient.parse(trimmed) == nil {
                return String(localized: "Not a PC on this network: an address such as 192.168.0.215:8090")
            }
            store.set(trimmed, forKey: item.key)
            return nil
        default:
            return nil
        }
    }

    /// A note to show after a switch was flipped.
    static func warning(afterSetting key: String, to on: Bool, in store: UserDefaults = .standard) -> String? {
        guard key == SettingKey.engineOnPc, on, StreamClient.parse(store.string(forKey: SettingKey.enginePc) ?? "") == nil else { return nil }
        return String(localized: "Now give the PC's address below: without it the scan screen has no PC to connect to")
    }

    // MARK: Summaries of the main screen's links

    /// "A2 · 8 × 10 · 45 mm squares · DICT_5X5_100": the preset's paper when it is one.
    static func boardSummary(_ s: AppSettings) -> String {
        let b = s.board
        let size = "\(b.squaresX) × \(b.squaresY)"
        let text = String(localized: "\(size) · \(AppSettings.shownNumber(b.squareMm)) mm squares · \(dictName(b.dict))")
        guard let paper = AppSettings.boardPresets.first(where: { $0.board == b })?.paper else { return text }
        return "\(paper) · \(text)"
    }

    static func photoSummary(_ s: AppSettings) -> String {
        let p = s.photos
        let interval = AppSettings.shownNumber(p.intervalS), move = AppSettings.shownNumber(p.moveMm), turn = AppSettings.shownNumber(p.turnDeg)
        switch p.trigger {
        case "interval": return String(localized: "Every \(interval) s")
        case "motion": return String(localized: "After \(move) mm / \(turn)°")
        default: return String(localized: "Every \(interval) s, or after \(move) mm / \(turn)°")
        }
    }
}
