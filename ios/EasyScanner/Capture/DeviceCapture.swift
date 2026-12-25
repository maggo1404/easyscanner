import Foundation

/// A device capture (docs/CAPTURE.md, mode `device`): while a scan session is
/// open with "Keep raw data" on, what the phone's sensors gave, kept raw
/// beside it in `captures/<capture_id>/`: the analysis stream filmed in chunks,
/// every IMU batch the engine got, the photo keyframes, the calibration the
/// engine started from and the engine's own log of its inputs.
///
/// `capture.json` is written once the film has its first frame (or has none),
/// `run.json` at the close. What had to be given up is said in `record.notes`;
/// the scan goes on as it would without a capture. Opened and closed on the
/// main thread; the files are written on the capture's own queue.
final class DeviceCapture: @unchecked Sendable {
    /// The film's and the IMU files' chunk length, s.
    static let chunkS = 5.0
    private static let keyFrameS = 1
    /// How long `capture.json` waits for the film's first frame.
    private static let headerWaitMs: Int64 = 3000
    /// The captures of this process not yet closed, by their scan session.
    private static let live = Locked<[String: DeviceCapture]>([:])

    let dir: URL
    private let session: URL
    private let camera: CameraController
    private let engine: LocalEngine
    private let info: CameraInfo
    private let settings: AppSettings
    private let size: FrameSize
    private let sensors: [ImuSensor]
    private let stillsAsked: Bool
    private let startedUtc = utcText()
    private let droppedAtOpen: Int64
    private let queue = DispatchQueue(label: "es-capture", qos: .userInitiated)

    // on the capture's queue
    private var film: FilmEncoder?
    private var intrinsics: JSON?
    private var calibration: [String] = []
    private var notes: [String] = []
    private var imuFiles: ImuChunks?
    private var imuError: String?
    private var stillCount = 0
    private var headerWritten = false

    private let logAnswer = Locked<String?>(nil)
    private let logOpened = Latch()
    private let stillsLost = Locked<String?>(nil)
    private let closing = Locked(false)
    private let closed = Latch()

    private init(dir: URL, session: URL, camera: CameraController, engine: LocalEngine, info: CameraInfo,
                 settings: AppSettings, size: FrameSize, motion: MotionSource?, stills: Bool) {
        self.dir = dir
        self.session = session
        self.camera = camera
        self.engine = engine
        self.info = info
        self.settings = settings
        self.size = size
        // the kinds the engine gets
        sensors = motion?.sensors.filter { $0.kind == 1 || $0.kind == 2 } ?? []
        stillsAsked = stills
        droppedAtOpen = engine.motionDropped
    }

    /// A capture beside the scan session in `session`, just opened. `motion`:
    /// the sensors when they run, else nil; `stills`: the session asks for
    /// photo keyframes. Nil, with nothing left behind, when the folder cannot
    /// be made.
    static func open(session: URL, camera: CameraController, engine: LocalEngine, info: CameraInfo, settings: AppSettings,
                     size: FrameSize, motion: MotionSource?, stills: Bool) -> DeviceCapture? {
        let id = session.lastPathComponent
        guard StreamProtocol.validId(id) else { return nil }
        let root = AppFiles.made(CaptureFiles.root(for: session))
        let dir = CaptureFiles.folder(root, id)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        } catch {
            return nil
        }
        let c = DeviceCapture(dir: dir, session: session, camera: camera, engine: engine, info: info,
                              settings: settings, size: size, motion: motion, stills: stills)
        live.with { $0[id] = c }
        c.start()
        return c
    }

    /// Waits up to `ms` for the capture beside the session, if one is closing.
    static func awaitClosed(_ sessionId: String, ms: Int64) {
        guard let c = live.value[sessionId], c.closing.value else { return }
        c.closed.wait(ms: ms)
    }

    /// A capture beside the session is open or still closing.
    static func isLive(_ sessionId: String) -> Bool { live.value[sessionId] != nil }

    /// A capture beside the session is being written: its session is open.
    static func isOpen(_ sessionId: String) -> Bool {
        guard let c = live.value[sessionId] else { return false }
        return !c.closing.value
    }

    private func start() {
        if !sensors.isEmpty {
            let sensors = self.sensors
            let engine = self.engine
            let before = droppedAtOpen
            imuFiles = ImuChunks(dir: dir, chunkNs: Int64(Self.chunkS * 1e9)) { n in
                ImuFiles.header(chunk: n, requestedHz: MotionSource.requestedHz, sensors: sensors,
                                dropped: engine.motionDropped - before)
            }
        }
        queue.async { [self] in prepare() }
        var tap: ((MotionBatch?) -> Void)?
        if !sensors.isEmpty {
            tap = { [weak self] batch in
                guard let self else { return }
                self.queue.async { self.take(batch) }
            }
        }
        let arg = JSON.obj(["path": dir.appending(path: CaptureFiles.engineLog).plainPath, "app_version": AppFiles.version])
        engine.openLog(arg.text, tap: tap) { [logAnswer, logOpened] answer in
            logAnswer.value = answer
            logOpened.fire()
        }
        queue.async { [self] in writeHeaderWhenReady() }
    }

    /// The calibration snapshot, then the film at the analysis stream's size.
    private func prepare() {
        do {
            calibration = try CaptureFiles.snapshot(files: AppFiles.engine, capture: dir)
        } catch {
            notes.append("the calibration was not copied: \(error.localizedDescription)")
        }
        intrinsics = HostedCalibration.block(cameraId: info.id)
        let fps = Int(settings.targetFps)
        // constant quality, at most half a bit a pixel (docs/CAPTURE.md, "Lossy video")
        let bitrate = min(Int64(size.width) * Int64(size.height) * Int64(fps) / 2, Int64(Int32.max))
        do {
            let e = try FilmEncoder(size: size, fps: fps, bitrate: Int(bitrate), mode: FilmFiles.cq, codec: nil,
                                    keyFrameS: Self.keyFrameS, lowLatency: false)
            do {
                try e.begin(dir: dir, chunkS: Self.chunkS)
            } catch {
                e.quit()
                throw error
            }
            film = e
            // the frames from now on, as the camera hands them over
            _ = e.resume(fromUs: HostClock.ns() / 1000)
            DispatchQueue.main.async { [camera] in camera.setFilm(e) }
        } catch {
            notes.append("no film: the encoder cannot be set up for \(size.width)x\(size.height): \(error)")
        }
    }

    /// One IMU batch, or nil when a drain is over.
    private func take(_ batch: MotionBatch?) {
        guard let files = imuFiles, imuError == nil else { return }
        do {
            if let batch { try files.add(batch) } else { try files.drained() }
        } catch {
            imuFailed("the IMU file cannot be written: \(error)")
        }
    }

    private func imuFailed(_ why: String) {
        if imuError == null { imuError = why }
        imuFiles?.abandon()
    }

    private func writeHeaderWhenReady() {
        let until = HostClock.ns() + Self.headerWaitMs * 1_000_000
        while !closing.value, HostClock.ns() < until {
            guard let f = film, f.failure == nil, f.frames == 0 else { break }
            Thread.sleep(forTimeInterval: 0.02)
        }
        logOpened.wait(ms: max(0, until - HostClock.ns()) / 1_000_000)
        writeHeader()
    }

    private func writeHeader() {
        if headerWritten { return }
        let f = film.flatMap { $0.failure == nil ? $0 : nil }
        let lost = stillsLost.value
        if let lost { notes.append("no stills: \(lost)") }
        let answer = logAnswer.value
        let hasLog = answer == "ok" || dir.appending(path: CaptureFiles.engineLog).exists
        if !hasLog {
            notes.append(answer.map { "no engine log: the engine answered \"\($0)\"" } ?? "no engine log: the engine did not answer LOG_OPEN")
        }
        let record = CaptureRecord(
            writerVersion: AppFiles.version, chunkS: Self.chunkS, fps: Int(settings.targetFps),
            imuHz: imuFiles != nil ? MotionSource.requestedHz : 0, film: f != nil, stills: stillsAsked && lost == nil,
            engineLog: hasLog, analysisSize: size, sessionId: session.lastPathComponent, notes: notes
        )
        let block = f.map {
            CaptureFiles.scanCamera(info: info, settings: settings, setup: $0.setup, keyFrameS: Self.keyFrameS,
                                    chunkS: Self.chunkS, intrinsics: intrinsics, videoColor: $0.color)
        }
        var imu: JSON?
        if imuFiles != nil { imu = JSON.obj(["requested_hz": MotionSource.requestedHz, "sensors": sensors.map(\.json)]) }
        let text = CaptureFiles.captureJson(id: dir.lastPathComponent, startedUtc: startedUtc, record: record,
                                            videoTimebase: f == nil ? nil : HostClock.videoTimebase,
                                            camera: block, imu: imu, calibration: calibration)
        do {
            try FilmFiles.writeAtomically(dir, CaptureFiles.captureJSON, text)
        } catch {
            notes.append("capture.json not written: \(error)")
        }
        headerWritten = true
    }

    /// A photo keyframe: `still_NNNN.jpg` and its line in `stills.jsonl`.
    func still(_ s: StillPhoto) {
        if closing.value { return }
        queue.async { [self] in write(s) }
    }

    private func write(_ s: StillPhoto) {
        let n = stillCount + 1
        let name = FilmFiles.name("still", n, "jpg")
        do {
            // the same record as a phone-led STILL's
            let record = StillRecord.of(id: nil, s, calibration: intrinsics)
            try FilmFiles.writeAtomically(dir, name, s.jpeg)
            // the line goes after its file has its name: a line always has its file
            let lines = dir.appending(path: CaptureFiles.stillsFile)
            if !lines.exists { try Data().write(to: lines) }
            let out = try FileHandle(forWritingTo: lines)
            defer { try? out.close() }
            try out.seekToEnd()
            try out.write(contentsOf: Data(record.line(n, file: name).utf8))
            stillCount = n
        } catch {
            notes.append("still \(n) not written: \(error.localizedDescription)")
            dir.appending(path: name).delete()
        }
    }

    /// The scan session takes no more photos.
    func stillsGone(_ why: String) { stillsLost.with { if $0 == nil { $0 = why } } }

    /// The capture closes, after what was posted to the engine before this:
    /// the engine's log closes, the film leaves the camera and gets its last
    /// chunk, the IMU its last file, and `run.json` is written. `discard`: the
    /// session came to nothing, and the capture goes with it.
    func close(discard: Bool = false) {
        let first = closing.with { c -> Bool in
            defer { c = true }
            return !c
        }
        guard first else { return }
        engine.closeLog { [self] answer in
            // after every IMU batch the engine handed over, and after the film was handed to the camera
            queue.async { [self] in
                let filmed = film
                DispatchQueue.main.async { [self] in
                    if let filmed { camera.removeFilm(filmed) }
                    queue.async { [self] in finish(logClose: answer, discard: discard) }
                }
            }
        }
    }

    private func finish(logClose: String?, discard: Bool) {
        if !headerWritten { writeHeader() }
        var outcome = "done"
        var reason = ""
        func failed(_ why: String) {
            if outcome != "failed" {
                outcome = "failed"
                reason = why
            }
        }
        var stretches: [(Int64, Int64)] = []
        var chunks = 0
        if let f = film {
            // an encoder given no frame has nothing to finish
            if f.frames > 0 {
                do { try f.end() } catch { failed("the film could not be closed: \(error)") }
            }
            if let why = f.failure { failed("the film broke off: \(why)") }
            stretches = f.stretches
            chunks = f.chunks
            f.quit()
            film = nil
        }
        // stills lost after capture.json was written
        if let lost = stillsLost.value, !notes.contains("no stills: \(lost)") { notes.append("no more stills: \(lost)") }
        var imuTotals: FilmFiles.ImuTotals?
        if let files = imuFiles {
            if imuError == null {
                do { try files.close() } catch { imuFailed("the IMU file cannot be written: \(error)") }
            }
            imuTotals = FilmFiles.ImuTotals(chunks: files.chunks, samples: files.samples, dropped: engine.motionDropped - droppedAtOpen)
        }
        if let imuError { failed(imuError) }
        if let logClose, logClose != "ok" { notes.append("LOG_CLOSE answered \"\(logClose)\"") }
        do {
            try CaptureFiles.changedAtClose(files: AppFiles.engine, capture: dir)
        } catch {
            notes.append("the calibration at the close was not copied: \(error.localizedDescription)")
        }
        let hosted = FilmFiles.runJson(outcome: outcome, reason: reason, videoChunks: chunks, clockChunks: 0,
                                       film: stretches, imu: imuTotals)
        let run = CaptureFiles.runJson(hosted: hosted, stills: stillCount,
                                       engineFrames: CaptureFiles.engineFrames(dir.appending(path: CaptureFiles.engineLog)), notes: notes)
        // without run.json the capture reads as one whose writer died: its files are still good
        try? FilmFiles.writeAtomically(dir, FilmFiles.runJSON, run)
        if discard || !session.exists { dir.delete() }
        let id = session.lastPathComponent
        Self.live.with { all in
            if all[id] === self { all[id] = nil }
        }
        closed.fire()
    }
}
