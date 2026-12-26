import CoreVideo
import Foundation
#if !targetEnvironment(simulator)
import EasyScannerCore
#endif

/// The engine as `LocalEngine` drives it: every call from the engine's queue.
private protocol EngineCore: AnyObject {
    func configure(_ json: String) throws
    func command(_ code: Int32, _ arg: String) throws -> String
    func messages() throws -> String
    func imu(_ b: MotionBatch)
    /// The result's floats; empty when there is none.
    func process(_ f: CameraFrame) throws -> [Float]
}

private struct EngineCoreError: Error, CustomStringConvertible { let description: String }

/// The engine on this phone. It runs on a queue of its own: frames,
/// configuration and commands go to it there, in order, so it needs no locks.
/// The IMU's samples are handed over right before each frame.
final class LocalEngine: ScanEngine, @unchecked Sendable {
    private let queue = DispatchQueue(label: "es-proc", qos: .userInteractive)
    private weak var listener: (any ScanEngineListener)?
    private let motion: MotionCursor?
    private let newest = Locked<FrameResult?>(nil)
    /// Whether the cursor listens, and what it dropped before it last began.
    private let listening = Locked<(on: Bool, dropped: Int64)>((false, 0))
    private let busy = Locked(false)

    // on `queue`
    private var core: (any EngineCore)?
    /// Gets a copy of every IMU batch while a capture is open.
    private var tap: ((MotionBatch?) -> Void)?
    /// The engine was told LOG_OPEN, knows it, and has not been told LOG_CLOSE.
    private var logOpen = false

    init(dir: URL, listener: any ScanEngineListener, motion: MotionSource?) {
        self.listener = listener
        self.motion = motion?.cursor(kinds: [MotionSource.kindGyro, MotionSource.kindAccel])
        resumeMotion()
        queue.async {
            do {
#if targetEnvironment(simulator)
                self.core = DemoCore(dir: dir)
#else
                self.core = try NativeCore(dir: dir)
#endif
            } catch {
                self.report("native core failed to start: \(error)")
            }
        }
    }

    var latest: FrameResult? { newest.value }

    /// The IMU samples lost to the engine so far.
    var motionDropped: Int64 {
        listening.with { $0.dropped + (motion?.dropped ?? 0) }
    }

    /// The screen is hidden, or the settings want no IMU: the sensors are let
    /// go (Android's `ImuSource.stop`).
    func pauseMotion() {
        listening.with { l in
            guard l.on else { return }
            l.on = false
            motion?.stop()
        }
    }

    /// Listens again, from now on. The engine is made listening.
    func resumeMotion(hz: Int = MotionSource.requestedHz) {
        listening.with { l in
            guard !l.on else { return }
            l.on = true
            // listen counts from zero again
            l.dropped += motion?.dropped ?? 0
            motion?.listen(hz: hz)
        }
    }

    func configure(_ json: String) {
        queue.async {
            guard let core = self.core else { return }
            do {
                try core.configure(json)
                self.pullMessages()
            } catch {
                self.report("\(error)")
            }
        }
    }

    func command(_ cmd: Cmd, _ arg: String?, _ done: @escaping (String) -> Void) {
        queue.async {
            guard let core = self.core else {
                DispatchQueue.main.async { done("refused: the engine is not running") }
                return
            }
            let answer: String
            do {
                answer = try core.command(cmd.rawValue, arg ?? "")
            } catch {
                answer = "\(error)"
            }
            self.pullMessages()
            DispatchQueue.main.async { done(answer) }
        }
    }

    /// Drops the frame when the last one is still being worked on.
    func frame(_ f: CameraFrame) {
        let taken = busy.with { b -> Bool in
            if b { return false }
            b = true
            return true
        }
        guard taken else { return }
        queue.async {
            self.process(f)
            self.busy.value = false
        }
    }

    private func process(_ f: CameraFrame) {
        guard let core else { return }
        // the gyro up to now: the frame's rotation is checked against it
        if let motion {
            for batch in motion.drain() {
                core.imu(batch)
                tap?(batch)
            }
            tap?(nil)
        }
        let start = HostClock.ns()
        let data: [Float]
        do {
            data = try core.process(f)
        } catch {
            report("\(error)")
            return
        }
        guard data.count >= H.count else { return }
        let r = FrameResult(data: data, timestampNs: f.tsNs, procMs: Double(HostClock.ns() - start) / 1e6)
        newest.value = r
        let events = r.events
        if events.contains(.photoDue) { listener?.photoDue() }
        listener?.engineResult(r)
        if events.contains(.messages) { pullMessages() }
    }

    /// LOG_OPEN on the engine's queue; from then on every IMU batch also goes
    /// to `tap` (tap(nil): one drain is over), whatever the engine answered.
    func openLog(_ arg: String, tap: ((MotionBatch?) -> Void)?, _ done: @escaping (String) -> Void) {
        queue.async {
            guard let core = self.core else {
                done("the engine is not running")
                return
            }
            let answer: String
            do {
                answer = try core.command(Cmd.logOpen.rawValue, arg)
            } catch {
                answer = "\(error)"
            }
            // an engine that knows the command is told LOG_CLOSE in the end, whatever it answered
            self.logOpen = !answer.hasPrefix("unknown command")
            self.tap = tap
            done(answer)
        }
    }

    /// No more IMU copies, and LOG_CLOSE after what was asked before. `done`
    /// gets the answer, nil when no log was open.
    func closeLog(_ done: @escaping (String?) -> Void) {
        queue.async {
            self.tap = nil
            done(self.closeLogNow())
        }
    }

    private func closeLogNow() -> String? {
        guard logOpen, let core else { return nil }
        logOpen = false
        do {
            return try core.command(Cmd.logClose.rawValue, "")
        } catch {
            return "\(error)"
        }
    }

    private func pullMessages() {
        guard let core, let text = try? core.messages(), let json = try? JSON.parse(text) else { return }
        DispatchQueue.main.async { self.listener?.engineMessages(json) }
    }

    private func report(_ why: String) {
        DispatchQueue.main.async { self.listener?.engineError(why) }
    }

    /// The engine goes after the frames and commands already waiting for it,
    /// which may still write files.
    func release(_ released: @escaping () -> Void) {
        pauseMotion()
        queue.async {
            self.tap = nil
            _ = self.closeLogNow()
            self.core = nil
            DispatchQueue.main.async(execute: released)
        }
    }
}

#if !targetEnvironment(simulator)
/// The Rust engine through its C API (android/core/ios/include/easyscanner.h).
private final class NativeCore: EngineCore {
    private let engine: OpaquePointer
    private var out = [Float](repeating: 0, count: 1 << 16)

    init(dir: URL) throws {
        var error: UnsafeMutablePointer<CChar>?
        let made = dir.plainPath.withCString { es_engine_new($0, &error) }
        guard let made else { throw EngineCoreError(description: Self.take(error)) }
        engine = made
    }

    deinit { es_engine_free(engine) }

    /// A string of the engine's, copied and given back.
    private static func take(_ s: UnsafeMutablePointer<CChar>?) -> String {
        guard let s else { return "the engine gave no reason" }
        let text = String(cString: s)
        es_string_free(s)
        return text
    }

    func configure(_ json: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        let ok = json.withCString { es_engine_configure(engine, $0, &error) }
        if !ok { throw EngineCoreError(description: Self.take(error)) }
    }

    func command(_ code: Int32, _ arg: String) throws -> String {
        var error: UnsafeMutablePointer<CChar>?
        let answer = arg.withCString { es_engine_command(engine, code, $0, &error) }
        guard let answer else { throw EngineCoreError(description: Self.take(error)) }
        return Self.take(answer)
    }

    func messages() throws -> String {
        var error: UnsafeMutablePointer<CChar>?
        guard let text = es_engine_messages(engine, &error) else { throw EngineCoreError(description: Self.take(error)) }
        return Self.take(text)
    }

    func imu(_ b: MotionBatch) {
        b.ts.withUnsafeBufferPointer { ts in
            b.xyz.withUnsafeBufferPointer { xyz in
                guard let t = ts.baseAddress, let x = xyz.baseAddress else { return }
                es_engine_imu(engine, Int32(b.kind), t, x, b.ts.count)
            }
        }
    }

    func process(_ f: CameraFrame) throws -> [Float] {
        let pixels = f.pixels
        guard CVPixelBufferGetPlaneCount(pixels) == 2 else { throw EngineCoreError(description: "a frame without two planes") }
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixels, 0),
              let uvBase = CVPixelBufferGetBaseAddressOfPlane(pixels, 1) else {
            throw EngineCoreError(description: "a frame without pixels")
        }
        let y = yBase.assumingMemoryBound(to: UInt8.self)
        let uv = uvBase.assumingMemoryBound(to: UInt8.self)
        let height = CVPixelBufferGetHeight(pixels)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 1)

        var frame = EsFrame()
        frame.width = CVPixelBufferGetWidth(pixels)
        frame.height = height
        frame.y = UnsafePointer(y)
        frame.y_len = yStride * height
        frame.y_stride = yStride
        // interleaved Cb and Cr
        frame.u = UnsafePointer(uv)
        frame.u_len = uvStride * (height / 2)
        frame.v = UnsafePointer(uv + 1)
        frame.v_len = uvStride * (height / 2) - 1
        frame.uv_stride = uvStride
        frame.uv_pixel_stride = 2
        frame.timestamp_ns = f.tsNs
        frame.exposure_ns = f.record.exposureNs ?? -1
        // iOS does not give the sensor's readout time
        frame.skew_ns = -1
        frame.duration_ns = f.record.durationNs ?? -1

        var error: UnsafeMutablePointer<CChar>?
        let n = out.withUnsafeMutableBufferPointer { p in
            es_engine_process(engine, &frame, p.baseAddress, p.count, &error)
        }
        if n < 0 {
            // processed, but the layers did not fit: larger for the next frame
            out = [Float](repeating: 0, count: Int(-n) * 2)
            return []
        }
        if n == 0 {
            if error != nil { throw EngineCoreError(description: Self.take(error)) }
            return []
        }
        return Array(out[0..<Int(n)])
    }
}
#else
/// The simulator's stand-in for the engine, which has no OpenCV there: it
/// finds the drawn board (`DemoScene`), lets the calibrations count up and
/// grows a cloud, so that every step of the app can be walked through.
private final class DemoCore: EngineCore {
    private let dir: URL
    private var events: EngineEvents = .messages
    private var cameraId = ""
    private var focus: Double?
    private var laserEnabled = true

    private var calibMessage = ""
    private var planeMessage = ""
    private var scanMessage = ""
    private var photoMessage = ""

    private var calibState = CalibState.idle
    private var calibActive = false
    private var calibCount = 0
    private var calibTarget = 12
    private var calibTick = 0
    private var calibrated: Bool

    private var planeActive = false
    private var planeLines = 0
    private var planeChecks = 0
    private var planeTick = 0
    private var planeSaved: Bool

    private var scanOn = false
    private var cloudRaw = 0
    private var goodRun = 0

    private var session: URL?
    private var photosEnabled = true
    private var photoCount = 0
    private var photoSerial = 0.0
    private var photoPending = false
    private var photoSnap = false
    private var photoAtNs: Int64 = 0

    private var log: URL?

    private static let cloudLimit = 60_000
    private static let boardMm = 360.0

    init(dir: URL) {
        self.dir = dir
        calibrated = dir.appending(path: "live_intrinsics.json").isFile
        planeSaved = dir.appending(path: "laser_plane.json").isFile
    }

    func configure(_ json: String) throws {
        let c = try JSON.parse(json)
        cameraId = c["camera"]?.string("id") ?? ""
        focus = c["camera"]?.double("focus_diopters")
        laserEnabled = c["laser"]?["enabled"]?.boolValue ?? true
        events.insert(.messages)
    }

    func imu(_ b: MotionBatch) {}

    func messages() throws -> String {
        let intrinsics = calibrated ? "calibrated 1440x1080 rms 0.24px" : "camera estimate (uncalibrated)"
        return JSON.obj([
            "calib": calibMessage, "plane": planeMessage, "scan": scanMessage, "photos": photoMessage, "imu": "",
            "intrinsics": intrinsics, "k_focus": calibrated ? focus : nil,
            "plane_file": planeSaved ? "laser plane loaded" : "no laser plane",
        ]).text
    }

    // MARK: Commands

    private var confirmed: Int { cloudRaw * 7 / 10 }
    private var pointsNote: String { "\(confirmed) of \(cloudRaw) pts confirmed" }

    func command(_ code: Int32, _ arg: String) throws -> String {
        guard let cmd = Cmd(rawValue: code) else { return "unknown command \(code)" }
        switch cmd {
        case .logOpen: return openLog(arg)
        case .logClose:
            guard log != nil else { return "no control log open" }
            log = nil
            return "ok"
        default:
            break
        }
        events.insert(.messages)
        let answer: String
        switch cmd {
        case .calibStart, .calibCheck:
            calibActive = true
            calibCount = 0
            calibTick = 0
            planeActive = false
            scanOn = false
            let check = cmd == .calibCheck && calibrated
            calibState = check ? .checking : .collecting
            calibTarget = check ? 4 : 12
            answer = check ? "checking the saved calibration — tilt the phone around the board" : "collecting views — move the board to varied angles"
            calibMessage = answer
        case .calibStop:
            calibActive = false
            calibState = .idle
            answer = "calibration paused (\(calibCount) views)"
            calibMessage = answer
        case .calibCapture:
            if calibActive, calibCount < calibTarget {
                calibCount += 1
                answer = "captured \(calibCount)/\(calibTarget)"
            } else {
                answer = "view rejected (too few corners or a near-duplicate)"
            }
            calibMessage = answer
        case .calibReset:
            calibActive = false
            calibCount = 0
            calibState = .idle
            answer = "calibration reset"
            calibMessage = answer
        case .planeStart:
            planeActive = true
            planeLines = 0
            planeChecks = 0
            planeTick = 0
            calibActive = false
            scanOn = false
            answer = "sweep the laser across the board at varied tilts"
            planeMessage = answer
        case .planeStop:
            planeActive = false
            answer = "plane calibration paused (\(planeLines) lines)"
            planeMessage = answer
        case .planeForce:
            if !planeActive {
                answer = "start the laser-plane calibration first"
                planeMessage = answer
            } else if planeLines < 3 {
                answer = "can't fit yet — collect a few more varied tilts"
                planeMessage = answer
            } else {
                savePlane(forced: true)
                answer = planeMessage
            }
        case .scanStart:
            if planeSaved {
                scanOn = true
                planeActive = false
                calibActive = false
                answer = "scanning…"
            } else {
                answer = "calibrate the laser plane first"
            }
            scanMessage = answer
        case .scanStop, .checkpoint:
            scanOn = false
            photoPending = false
            answer = "paused — \(pointsNote)\(writeClouds())"
            scanMessage = answer
        case .cloudClear:
            cloudRaw = 0
            scanOn = false
            answer = "cloud cleared"
            scanMessage = answer
        case .exportPly:
            if confirmed == 0 {
                answer = "nothing to export yet"
            } else {
                do {
                    try ply().write(to: URL(fileURLWithPath: arg))
                    answer = "exported \(confirmed) pts -> \(arg)"
                } catch {
                    answer = "export failed: \(error.localizedDescription)"
                }
            }
            scanMessage = answer
        case .forgetIntrinsics:
            dir.appending(path: "live_intrinsics.json").delete()
            calibrated = false
            answer = "intrinsics reset to the camera estimate"
            calibMessage = answer
        case .forgetPlane:
            dir.appending(path: "laser_plane.json").delete()
            planeSaved = false
            scanOn = false
            answer = "laser plane cleared"
            planeMessage = answer
        case .photosStart:
            answer = openPhotos(arg)
            photoMessage = answer
        case .photosStop:
            answer = closePhotos()
            photoMessage = answer
        case .photoSnap:
            if session == nil {
                answer = "start photos first"
            } else {
                photoSnap = true
                answer = "photo: next steady frame"
            }
            photoMessage = answer
        case .photoAdd:
            answer = addStill(arg)
            photoMessage = answer
        case .photoFailed:
            photoPending = false
            answer = "photo failed: \(arg)"
            photoMessage = answer
        case .photosOff:
            if session == nil {
                answer = "photos are off"
            } else {
                photosEnabled = false
                answer = "photos off (\(arg)) — the scan carries on and is kept"
            }
            photoMessage = answer
        case .logOpen, .logClose:
            answer = "ok"
        }
        return answer
    }

    private func openLog(_ arg: String) -> String {
        if let log { return "a control log is open already: \(log.plainPath)" }
        guard let path = (try? JSON.parse(arg))?["path"]?.stringValue else { return "bad log request: no path" }
        let url = URL(fileURLWithPath: path)
        do {
            try Data("{\"ev\":\"open\",\"source\":\"simulator\"}\n".utf8).write(to: url)
        } catch {
            return "\(path): \(error.localizedDescription)"
        }
        log = url
        return "ok"
    }

    private func openPhotos(_ arg: String) -> String {
        guard let a = try? JSON.parse(arg), let path = a["dir"]?.stringValue else { return "bad photo session request: no dir" }
        if session != nil { _ = closePhotos() }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: url.appending(path: "photos"), withIntermediateDirectories: true)
            try writeSessionJson(url, id: a.string("session_id"), started: a.string("started_utc"))
        } catch {
            return "photo session failed: \(error.localizedDescription)"
        }
        session = url
        photosEnabled = a["photos"]?.boolValue ?? true
        photoSerial = a.double("serial") ?? 0
        photoCount = 0
        photoPending = false
        photoAtNs = 0
        if a["fresh"]?.boolValue == true { cloudRaw = 0 }
        return "photos on -> \(path)" + (photosEnabled ? "" : " (scan only, no photos)") + (calibrated ? "" : " (camera NOT calibrated)")
    }

    private func writeSessionJson(_ url: URL, id: String, started: String) throws {
        let o = JSON.obj(["session_id": id, "started_utc": started, "camera_id": cameraId, "source": "easyscanner-simulator"])
        try Data(o.prettyText.utf8).write(to: url.appending(path: "session.json"))
    }

    private func writeClouds() -> String {
        guard let session, confirmed > 0 else { return "" }
        do {
            let data = ply()
            try data.write(to: session.appending(path: "laser.ply"))
            try data.write(to: session.appending(path: "scan.ply"))
            return ", saved"
        } catch {
            return ", NOT saved: \(error.localizedDescription)"
        }
    }

    private func closePhotos() -> String {
        guard let url = session else { return "photos are off" }
        scanOn = false
        let saved = writeClouds()
        session = nil
        photoPending = false
        if photoCount == 0 && confirmed == 0 {
            url.delete()
            return "photos stopped: nothing taken"
        }
        return "photos stopped: \(photoCount) in \(url.plainPath)\(saved)"
    }

    private func addStill(_ arg: String) -> String {
        guard let a = try? JSON.parse(arg), let path = a["file"]?.stringValue else { return "bad photo: no file" }
        let file = URL(fileURLWithPath: path)
        photoPending = false
        guard let session, path.hasPrefix(session.plainPath) else {
            file.delete()
            return "photo dropped: photos are off"
        }
        let name = fmt("left_%04d.jpg", photoCount + 1)
        do {
            try FileManager.default.moveItem(at: file, to: session.appending(path: "photos").appending(path: name))
        } catch {
            return "photo dropped: \(error.localizedDescription)"
        }
        photoCount += 1
        return "photo \(photoCount) \(name) \(a.int("w") ?? 0)x\(a.int("h") ?? 0)"
    }

    /// The pretended object: a dome on the middle of the board, Z up.
    private func point(_ i: Int) -> (x: Double, y: Double, z: Double) {
        let radius = 80.0
        let t = Double((i * 37) % 1000) / 1000
        let phi = Double(i) * 2.399963
        let r = radius * (1 - t * t).squareRoot()
        return (Self.boardMm / 2 + r * cos(phi), Self.boardMm / 2 + r * sin(phi), radius * t)
    }

    private func ply() -> Data {
        let n = confirmed
        var data = Data(("ply\nformat binary_little_endian 1.0\nelement vertex \(n)\n"
            + "property float x\nproperty float y\nproperty float z\n"
            + "property uchar red\nproperty uchar green\nproperty uchar blue\nend_header\n").utf8)
        var w = ByteWriter(capacity: 15 * n)
        for i in 0..<n {
            let p = point(i)
            w.f32(Float(p.x))
            w.f32(Float(p.y))
            w.f32(Float(p.z))
            w.u8(UInt8(120 + i % 100))
            w.u8(UInt8(150))
            w.u8(UInt8(200))
        }
        data.append(w.data)
        return data
    }

    // MARK: Frames

    private func saveCalibration(width: Int, height: Int) {
        let f = Double(width) / 2 / tan(69.0 * Double.pi / 360)
        let o = JSON.obj([
            "fx": f, "fy": f, "cx": Double(width) / 2, "cy": Double(height) / 2, "dist": [0.0, 0.0, 0.0, 0.0, 0.0],
            "calibrated": true, "width": width, "height": height, "camera_id": cameraId, "focus_diopters": focus, "rms_px": 0.24,
        ])
        do {
            try FilmFiles.writeAtomically(dir, "live_intrinsics.json", o.text)
            calibrated = true
            calibMessage = fmt("SAVED | fx %.0f cx %.0f rms 0.24px", f, Double(width) / 2)
        } catch {
            calibMessage = "solved (rms 0.24px) but NOT saved: \(error)"
        }
    }

    private func savePlane(forced: Bool) {
        let o = JSON.obj(["n": [0.0, 0.9, 0.436], "d": 120.0, "rms_mm": 0.31, "camera_id": cameraId, "frame": "opencv_camera_mm"])
        let tag = forced ? " (forced)" : ""
        do {
            try FilmFiles.writeAtomically(dir, "laser_plane.json", o.text)
            planeSaved = true
            planeMessage = "SAVED plane\(tag) | rms 0.31 mm"
        } catch {
            planeMessage = "plane fitted\(tag) but NOT saved: \(error)"
        }
        planeActive = false
        events.insert([.messages, .planeSaved])
    }

    private func step(width: Int, height: Int) {
        if calibActive {
            calibTick += 1
            if calibState == .solving {
                if calibTick >= 20 {
                    calibActive = false
                    calibState = .saved
                    saveCalibration(width: width, height: height)
                    events.insert([.messages, .intrinsicsSaved])
                }
            } else if calibCount >= calibTarget {
                if calibState == .checking {
                    calibActive = false
                    calibState = .verified
                    calibMessage = "saved calibration holds | rms 0.24 px (free fit 0.22)"
                    events.insert([.messages, .intrinsicsVerified])
                } else {
                    calibState = .solving
                    calibTick = 0
                    calibMessage = "solving over \(calibCount) views… keep the board steady"
                    events.insert(.messages)
                }
            } else if calibTick % 12 == 0 {
                calibCount += 1
                calibMessage = "collecting \(calibCount)/\(calibTarget) — move the board"
                events.insert(.messages)
            }
        }
        if planeActive {
            planeTick += 1
            if planeTick % 8 == 0 {
                if planeLines < 8 {
                    planeLines += 1
                    planeMessage = "vary the tilt and the place of the stripe"
                } else if planeChecks < 3 {
                    planeChecks += 1
                    planeMessage = "plane found; checking it on new stripes \(planeChecks)/3"
                }
                events.insert(.messages)
                if planeChecks >= 3 { savePlane(forced: false) }
            }
        }
        if scanOn { cloudRaw = min(cloudRaw + 120, Self.cloudLimit) }
        goodRun = min(goodRun + 1, 999)
    }

    func process(_ f: CameraFrame) throws -> [Float] {
        let width = f.size.width, height = f.size.height
        step(width: width, height: height)
        let board = DemoScene.board(tsNs: f.tsNs, width: width, height: height)
        let side = board.square * Double(DemoScene.squares)
        let fx = Double(width) / 2 / tan(69.0 * Double.pi / 360)
        let distance = fx * Self.boardMm / side

        var data = [Float](repeating: .nan, count: H.count)
        func set(_ slot: Int, _ v: Double) { data[slot] = Float(v) }
        func flag(_ slot: Int, _ v: Bool) { data[slot] = v ? 1 : 0 }

        let triangulated = planeSaved && !planeActive && laserEnabled
        set(H.frameW, Double(width))
        set(H.frameH, Double(height))
        set(H.detected, 1)
        set(H.nCorners, 49)
        let camX = Self.boardMm / 2 - (board.x + side / 2 - Double(width) / 2) * distance / fx
        set(H.camX, camX)
        set(H.camY, Self.boardMm / 2)
        set(H.camZ, -distance)
        set(H.roll, 0.6)
        set(H.pitch, 1.4)
        set(H.yaw, -0.8)
        set(H.distance, distance)
        set(H.reprojRms, 0.23)
        set(H.poseMargin, 4)
        set(H.focusPct, 92)
        set(H.tTotalMs, 11)
        set(H.tBoardMs, 7)
        set(H.tLaserMs, 3)
        set(H.laserState, laserEnabled ? 2 : 0)
        set(H.laserPoints, laserEnabled ? Double(Int(side / 4)) : 0)
        set(H.laserPeak, 221)
        set(H.laserMeanX, Self.boardMm / 2)
        set(H.laserMeanY, Self.boardMm * 0.6)
        set(H.laserAngle, 1.5)
        set(H.laserLength, Self.boardMm)
        set(H.laserPlaneRms, 0.3)
        set(H.calibState, Double(calibState.rawValue))
        set(H.calibCount, Double(calibCount))
        set(H.calibTarget, Double(calibTarget))
        set(H.calibRms, calibrated ? 0.24 : .nan)
        flag(H.planeActive, planeActive)
        set(H.planeLines, Double(planeLines))
        set(H.planeTarget, 8)
        set(H.planeSpread, min(1, Double(planeLines) / 8))
        set(H.planeRms, planeLines > 2 ? 0.31 : .nan)
        flag(H.planeOk, planeSaved)
        flag(H.scanOn, scanOn)
        set(H.cloudPoints, Double(confirmed))
        set(H.cloudMb, Double(cloudRaw) * 20 / 1e6)
        set(H.inVolume, triangulated ? Double(Int(side / 4)) : 0)
        flag(H.kCalibrated, calibrated)
        set(H.fx, fx)
        set(H.fy, fx)
        set(H.cx, Double(width) / 2)
        set(H.cy, Double(height) / 2)
        set(H.laserRoiFrac, 0.45)
        flag(H.calibActive, calibActive)

        let waited = f.tsNs - photoAtNs
        if session != nil, photosEnabled, !photoPending, photoSnap || (scanOn && waited > 3_000_000_000) {
            photoPending = true
            photoSnap = false
            photoAtNs = f.tsNs
            events.insert(.photoDue)
        }
        // a still that never came back does not hold the next ones
        if photoPending, waited > 15_000_000_000 { photoPending = false }
        let photo: PhotoState = session == nil ? .off : !photosEnabled ? .noPhotos : photoPending ? .inFlight : .waiting
        set(H.photoState, Double(photo.rawValue))
        set(H.photoCount, Double(photoCount))
        set(H.camSpeed, 18)
        set(H.camTurn, 4)
        set(H.photoSerial, photoSerial)
        flag(H.kOk, calibrated)
        set(H.planeStale, 0)
        set(H.nMarkers, 32)
        set(H.gateReason, 0)
        set(H.gateJumpMm, 0.4)
        set(H.gateGoodRun, Double(goodRun))
        set(H.gateGated, 0)
        set(H.gateAcceptPct, 93)
        set(H.cloudRaw, Double(cloudRaw))
        set(H.voxels, Double(cloudRaw / 6))
        set(H.voxelsConfirmed, Double(confirmed / 6))
        set(H.voxelsConflict, Double(cloudRaw / 200))
        set(H.cloudFull, cloudRaw >= Self.cloudLimit ? 1 : 0)
        set(H.imuRateHz, 100)
        set(H.imuState, Double(ImuState.calibrated.rawValue))
        set(H.imuProgress, 1)
        set(H.gyroDisagreeDeg, 0.2)
        set(H.imuRmsDeg, 0.3)
        set(H.ringsSeen, 0)
        set(H.ringsMapped, 0)
        set(H.poseSigmaMm, 0.4)
        set(H.poseFromMarkers, 0)
        set(H.tiltErrorDeg, 0.5)
        set(H.planeDepthMm, Double(planeLines) * 12)
        set(H.planeChecks, Double(planeChecks))
        set(H.voxelsCarved, 0)
        set(H.events, Double(events.rawValue))
        events = []

        layers(&data, board: board, tsNs: f.tsNs, width: width, height: height, triangulated: triangulated)
        return data
    }

    private func layer(_ data: inout [Float], _ kind: LayerKind, _ stride: Int, _ values: [Double]) {
        guard !values.isEmpty else { return }
        data.append(Float(kind.rawValue))
        data.append(Float(stride))
        data.append(Float(values.count / stride))
        for v in values { data.append(Float(v)) }
    }

    private func layers(
        _ data: inout [Float], board: (x: Double, y: Double, square: Double), tsNs: Int64, width: Int, height: Int, triangulated: Bool
    ) {
        let n = DemoScene.squares
        let sq = board.square
        let side = sq * Double(n)
        let x0 = board.x, y0 = board.y, x1 = board.x + side, y1 = board.y + side

        var corners: [Double] = []
        for j in 1..<n {
            for i in 1..<n {
                corners.append(x0 + Double(i) * sq)
                corners.append(y0 + Double(j) * sq)
            }
        }
        layer(&data, .corners, 2, corners)

        var grid: [Double] = []
        for k in 0...n {
            let x = x0 + Double(k) * sq, y = y0 + Double(k) * sq
            grid.append(contentsOf: [x, y0, x, y1])
            grid.append(contentsOf: [x0, y, x1, y])
        }
        layer(&data, .grid, 4, grid)
        let outline: [Double] = [x0, y0, x1, y0, x1, y0, x1, y1, x1, y1, x0, y1, x0, y1, x0, y0]
        layer(&data, .outline, 4, outline)

        // height leans up and to the left, as if seen from a little in front
        let lift = side * 0.45
        let dx = -0.35 * lift, dy = -0.6 * lift
        layer(&data, .axisX, 4, [x0, y0, x0 + side / 2, y0])
        layer(&data, .axisY, 4, [x0, y0, x0, y0 + side / 2])
        layer(&data, .axisZ, 4, [x0, y0, x0 + dx, y0 + dy])
        var volume: [Double] = []
        let base: [(Double, Double)] = [(x0, y0), (x1, y0), (x1, y1), (x0, y1)]
        for i in 0..<4 {
            let a = base[i], b = base[(i + 1) % 4]
            volume.append(contentsOf: [a.0 + dx, a.1 + dy, b.0 + dx, b.1 + dy])
            volume.append(contentsOf: [a.0, a.1, a.0 + dx, a.1 + dy])
        }
        layer(&data, .volume, 4, volume)

        var dots: [[Double]] = [[], [], [], []]
        let shown = min(cloudRaw, 1500)
        let pxPerMm = side / Self.boardMm
        for i in 0..<shown {
            // more of the dots confirmed the more there are
            let grown = min(3, cloudRaw / 4000)
            let level = i % 5 == 0 ? 0 : min(i % 4, grown) + (grown == 0 ? 1 : 0)
            let p = point(i)
            dots[level].append(x0 + p.x * pxPerMm - 0.35 * p.z * pxPerMm)
            dots[level].append(y0 + p.y * pxPerMm - 0.6 * p.z * pxPerMm)
        }
        let kinds: [LayerKind] = [.cloudL0, .cloudL1, .cloudL2, .cloudL3]
        for (i, kind) in kinds.enumerated() { layer(&data, kind, 2, dots[i]) }

        guard laserEnabled else { return }
        var stripe: [Double] = []
        var x = x0
        while x < x1 {
            stripe.append(x)
            stripe.append(DemoScene.stripeY(x: x, tsNs: tsNs, width: width, height: height))
            x += 4
        }
        if triangulated {
            layer(&data, .laserIn, 2, stripe)
        } else {
            layer(&data, .laserRaw, 2, stripe)
            let y = DemoScene.stripeY(x: x0, tsNs: tsNs, width: width, height: height)
            layer(&data, .laserFit, 4, [x0, y, x1, y])
        }
    }
}
#endif
