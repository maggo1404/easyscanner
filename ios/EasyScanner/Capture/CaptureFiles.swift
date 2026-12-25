import Foundation

// A capture as the phone writes it on its own (docs/CAPTURE.md,
// `easyscanner.capture.v1`, mode `device`): `capture.json`, `run.json`, the
// folder's name, the calibration snapshot, and the camera block that a device
// capture and a phone-led stream's HELLO share. `DeviceCapture` drives it.

/// How a capture was recorded: `capture.json`'s `record`.
struct CaptureRecord {
    var writerVersion: String
    var chunkS: Double
    var fps: Int
    /// 0 without IMU files.
    var imuHz: Int
    var film: Bool
    var stills: Bool
    var engineLog: Bool
    /// The frames the engine got at the open.
    var analysisSize: FrameSize?
    /// The scan session made beside it.
    var sessionId: String?
    /// What the writer had to give up, for a person.
    var notes: [String]

    var json: JSON {
        var o = JSON.obj(["mode": "device", "writer": JSON.obj(["app": "easyscanner", "version": writerVersion])])
        if chunkS == chunkS.rounded() { o.put("chunk_s", Int(chunkS)) } else { o.put("chunk_s", chunkS) }
        o.put("fps", fps)
        o.put("imu_hz", imuHz)
        o.put("film", film)
        o.put("stills", stills)
        o.put("engine_log", engineLog)
        o.put("yuv", false)
        o.put("analysis_size", analysisSize.map { [$0.width, $0.height] })
        o.put("rec_id", nil)
        o.put("stream_id", nil)
        o.put("address", nil)
        o.put("session_id", sessionId)
        o.put("notes", notes)
        return o
    }
}

enum CaptureFiles {
    static let schema = "easyscanner.capture.v1"
    static let captureJSON = "capture.json"
    static let stillsFile = "stills.jsonl"
    static let engineLog = "engine.jsonl"
    static let calibrationFolder = "calibration"
    /// In the calibration folder: the files whose contents differ at the close.
    static let closeFolder = "close"
    /// The calibration files the engine loads at its start, from its folder.
    static let calibrationFiles = ["live_intrinsics.json", "laser_plane.json", "imu_calib.json"]

    // MARK: The phone

    /// The hardware's name, such as "iPhone17,1".
    static var model: String {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return simulated }
        var u = utsname()
        uname(&u)
        return withUnsafeBytes(of: u.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    static var osVersion: Int { ProcessInfo.processInfo.operatingSystemVersion.majorVersion }

    /// `device` of a capture and of a stream's HELLO.
    static func device(appVersion: String) -> JSON {
        JSON.obj(["platform": "ios", "manufacturer": "Apple", "model": model, "sdk": osVersion, "app_version": appVersion])
    }

    /// What `/status`'s `device` says of what the phone is.
    static func statusDevice() -> JSON {
        JSON.obj(["platform": "ios", "manufacturer": "Apple", "model": model, "sdk_int": osVersion])
    }

    // MARK: The files

    /// A new capture's folder under `root`: `stamp`, or `stamp-2`, `-3`, …
    /// when that is taken; a folder that exists is never written into.
    static func folder(_ root: URL, _ stamp: String) -> URL {
        var n = 1
        while true {
            let f = root.appending(path: n == 1 ? stamp : "\(stamp)-\(n)", directoryHint: .isDirectory)
            if !f.exists { return f }
            n += 1
        }
    }

    /// `capture.json`, one key a line, each value compact, in the
    /// specification's order. `camera` is nil without a film, `imu` without
    /// IMU files.
    static func captureJson(id: String, startedUtc: String, record: CaptureRecord, videoTimebase: String?,
                            camera: JSON?, imu: JSON?, calibration: [String]) -> String {
        var clocks = JSON.obj(["timestamp_source": HostClock.timestampSource])
        clocks.put("video_timebase", videoTimebase)
        clocks.put("boot_minus_mono_ns", 0)
        clocks.put("reference", nil)
        let lines: [(String, JSON)] = [
            ("schema", .string(schema)),
            ("capture_id", .string(id)),
            ("started_utc", .string(startedUtc)),
            ("record", record.json),
            ("device", device(appVersion: record.writerVersion)),
            ("clocks", clocks),
            ("camera", camera ?? .null),
            ("imu", imu ?? .null),
            ("calibration", JSON.obj(["files": calibration, "complete": true])),
        ]
        return "{\n" + lines.map { "  \(JSON.quote($0.0)): \($0.1.text)" }.joined(separator: ",\n") + "\n}\n"
    }

    /// The hosted camera block with what a capture or a stream may hold beside
    /// it: `exposure_ns` and `iso` null on auto exposure, `focus_diopters`
    /// null while autofocus runs, `video_color` as the encoder says it.
    static func camera(_ spec: FilmSpec, intrinsics: JSON?, autoExposure: Bool, focusLocked: Bool, videoColor: JSON?) -> JSON {
        var c = spec.json(intrinsics: focusLocked ? intrinsics : nil, color: videoColor)
        if autoExposure {
            c.put("exposure_ns", nil)
            c.put("iso", nil)
        }
        if !focusLocked {
            c.put("focus_diopters", nil)
            c.put("lens_position", nil)
        }
        return c
    }

    /// The camera block of the scan camera's film, as the settings and the
    /// encoder's `setup` make it; `chunkS` nil for a stream.
    static func scanCamera(info: CameraInfo, settings: AppSettings, setup: FilmEncoder.Setup, keyFrameS: Int,
                           chunkS: Double?, intrinsics: JSON?, videoColor: JSON?) -> JSON {
        let autoExposure = !(settings.manualExposure && info.manualSensor)
        var focus: Double?
        if !info.manualFocus {
            focus = 0
        } else if settings.manualFocus {
            focus = Double(min(max(Float(settings.focusDiopters), 0), info.maxDiopters))
        }
        var exposureNs = Int64(settings.exposureUs) * 1000
        if let r = info.exposureRangeNs { exposureNs = min(max(exposureNs, r.lowerBound), r.upperBound) }
        var iso = Int(settings.iso)
        if let r = info.isoRange { iso = min(max(iso, r.lowerBound), r.upperBound) }
        var spec = FilmSpec(
            cameraId: info.id, activeArray: (info.activeArray.width, info.activeArray.height),
            size: (setup.size.width, setup.size.height), fps: Int(settings.targetFps), codec: setup.codec, encoder: setup.encoder,
            bitrate: setup.bitrate, bitrateMode: setup.bitrateMode, quality: setup.quality, keyFrameIntervalS: keyFrameS,
            chunkS: chunkS
        )
        spec.exposureNs = autoExposure ? 0 : exposureNs
        spec.iso = autoExposure ? 0 : iso
        spec.focusDiopters = focus
        if info.manualFocus, let focus { spec.lensPosition = FocusScale.lensPosition(diopters: Float(focus)) }
        return camera(spec, intrinsics: intrinsics, autoExposure: autoExposure, focusLocked: focus != nil, videoColor: videoColor)
    }

    /// `run.json`: a hosted recording's and what a capture adds: the stills,
    /// the frame lines of `engine.jsonl` (absent without a log) and the notes.
    static func runJson(hosted: JSON, stills: Int, engineFrames: Int?, notes: [String]) -> String {
        var o = hosted
        o.put("stills", stills)
        if let engineFrames { o.put("engine_frames", engineFrames) }
        o.put("boot_minus_mono_ns_end", 0)
        if !notes.isEmpty { o.put("notes", notes) }
        return o.prettyText
    }

    /// The calibration files in `files`, copied byte for byte into the
    /// capture's `calibration/`; the names copied.
    static func snapshot(files: URL, capture: URL) throws -> [String] {
        let present = calibrationFiles.filter { files.appending(path: $0).isFile }
        if present.isEmpty { return present }
        let dir = capture.appending(path: calibrationFolder, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var copied: [String] = []
        for name in present {
            if try copy(files.appending(path: name), dir, name) { copied.append(name) }
        }
        return copied
    }

    /// At the close: the calibration files whose contents differ from the
    /// open's snapshot (or that appeared since), copied into
    /// `calibration/close/`; the names copied.
    @discardableResult
    static func changedAtClose(files: URL, capture: URL) throws -> [String] {
        let snap = capture.appending(path: calibrationFolder, directoryHint: .isDirectory)
        let changed = calibrationFiles.filter { name in
            guard let now = try? Data(contentsOf: files.appending(path: name)) else { return false }
            return (try? Data(contentsOf: snap.appending(path: name))) != now
        }
        if changed.isEmpty { return changed }
        let dir = snap.appending(path: closeFolder, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var copied: [String] = []
        for name in changed {
            if try copy(files.appending(path: name), dir, name) { copied.append(name) }
        }
        return copied
    }

    /// Through a temporary name; false when the file went while being read.
    private static func copy(_ from: URL, _ dir: URL, _ name: String) throws -> Bool {
        guard let data = try? Data(contentsOf: from) else { return false }
        try FilmFiles.writeAtomically(dir, name, data)
        return true
    }

    /// The `frame` lines of an engine log, complete lines only; nil without the
    /// file. Read as a stream: an hour's log is tens of MB.
    static func engineFrames(_ log: URL) -> Int? {
        guard log.isFile, let h = try? FileHandle(forReadingFrom: log) else { return nil }
        defer { try? h.close() }
        // a string argument is escaped (\"k\"), so only a line's own key matches
        let needle = Data("\"k\":\"frame\"".utf8)
        var count = 0
        var rest = Data()
        while let chunk = try? h.read(upToCount: 1 << 16), !chunk.isEmpty {
            rest.append(chunk)
            var from = rest.startIndex
            while let end = rest[from...].firstIndex(of: 10) {
                if rest.range(of: needle, options: [], in: from..<end) != nil { count += 1 }
                from = rest.index(after: end)
            }
            rest = Data(rest[from...])
        }
        return count
    }

    /// Where the captures beside a scan session's folder are:
    /// `…/sessions/<id>` → `…/captures`.
    static func root(for session: URL) -> URL {
        session.deletingLastPathComponent().deletingLastPathComponent().appending(path: "captures", directoryHint: .isDirectory)
    }

    /// The captures made beside the scan session in this folder.
    static func of(session: URL) -> [URL] { forSession(root: root(for: session), sessionId: session.lastPathComponent) }

    /// The captures under `root` whose `capture.json` names the session, and a
    /// folder of the session's own name that never got its `capture.json`.
    static func forSession(root: URL, sessionId: String) -> [URL] {
        root.entries.filter { dir in
            guard dir.isFolder else { return false }
            let json = dir.appending(path: captureJSON)
            if !json.isFile { return dir.lastPathComponent == sessionId }
            return json.readJSON()?["record"]?["session_id"]?.stringValue == sessionId
        }
    }
}
