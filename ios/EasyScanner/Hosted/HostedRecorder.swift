import Foundation

/// The recordings of the hosted mode (docs/HOSTED.md, "Recording"), one
/// directory each in `root`. The states: `open` (the encoder set up, the clock
/// exchanges under way), `filming`, back to `open` at a stop, `closed` for good.
///
/// The host is the master: when no request about the recording or the stills
/// has come for `idleMs`, an open recording is closed as failed. A file is only
/// ever deleted by the host's `DELETE`. Recordings a node before this one left
/// behind are served as closed, without what it was still writing.
final class HostedRecorder: @unchecked Sendable {
    /// `capabilities.record.version`: 2 added `imu_hz`, 3 the clock.
    static let version = 3
    static let idleDefaultMs: Int64 = 60_000
    static let openState = "open"
    static let filmingState = "filming"
    static let closedState = "closed"
    static let routes = [
        "POST /record/open", "POST /record/start", "POST /record/stop", "POST /record/close",
        "GET /record/{rec_id}", "GET /record/{rec_id}/files/{name}", "DELETE /record/{rec_id}/files/{name}",
    ]
    /// What the node keeps of a recording beside its files; never served.
    private static let meta = ".recording.json"
    private static let reserved = ["open", "start", "stop", "close"]

    private final class Recording: @unchecked Sendable {
        let id: String
        let dir: URL
        let camera: JSON
        let clockUrl: String?
        let state = Locked(HostedRecorder.openState)
        var log: ClockLog?
        var logger: ClockLogger?
        /// Each stretch filmed, start and end on the camera's clock.
        var film: [(Int64, Int64?)] = []
        var outcome = ""
        var reason = ""
        let sha = Locked<[String: String]>([:])
        /// The figures kept at the close.
        var final: JSON?
        var imu: ImuSide?

        init(id: String, dir: URL, camera: JSON, clockUrl: String?) {
            self.id = id
            self.dir = dir
            self.camera = camera
            self.clockUrl = clockUrl
        }
    }

    /// A recording's IMU files: drained ten times a second while it is open,
    /// and once more at the close. A failure ends the IMU's part at once.
    private final class ImuSide: @unchecked Sendable {
        private let hz: Int
        private let cursor: MotionCursor
        private let files: ImuChunks
        private let lock = NSLock()
        private let broken = Locked<String?>(nil)
        private let counts = Locked<(chunks: Int, samples: Int64)>((0, 0))
        private var ticker: Ticker?

        private static let closeWaitS: TimeInterval = 2

        init(cursor: MotionCursor, hz: Int, dir: URL, chunkNs: Int64) {
            self.cursor = cursor
            self.hz = hz
            files = ImuChunks(dir: dir, chunkNs: chunkNs) { n in
                ImuFiles.header(chunk: n, requestedHz: hz, sensors: cursor.sensors, dropped: cursor.dropped)
            }
        }

        var failure: String? { broken.value }
        var totals: FilmFiles.ImuTotals {
            let c = counts.value
            return FilmFiles.ImuTotals(chunks: c.chunks, samples: c.samples, dropped: cursor.dropped)
        }

        var json: JSON {
            let c = counts.value
            var o = JSON.obj(["requested_hz": hz, "chunks": c.chunks, "samples": c.samples, "dropped": cursor.dropped])
            o.put("error", broken.value)
            return o
        }

        func start() {
            cursor.listen(hz: hz)
            ticker = Ticker(ms: 100, name: "node-imu") { [weak self] in self?.drain() }
        }

        private func drain() {
            lock.lock()
            drainLocked()
            lock.unlock()
        }

        private func drainLocked() {
            guard broken.value == nil else { return }
            do {
                for batch in cursor.drain() { try files.add(batch) }
                // the close gave up waiting for this drain: what it wrote is not kept
                if broken.value != nil {
                    files.abandon()
                    return
                }
                try files.drained()
                counts.value = (files.chunks, files.samples)
            } catch {
                fail("the IMU file cannot be written: \(error)")
            }
        }

        private func fail(_ why: String) {
            broken.with { if $0 == nil { $0 = why } }
            files.abandon()
            cursor.stop()
        }

        /// The sensors off, the last samples drained and the last file finished.
        func close() {
            ticker?.stop()
            guard lock.lock(before: Date(timeIntervalSinceNow: Self.closeWaitS)) else {
                broken.with { if $0 == nil { $0 = "the IMU drain did not end within 2 s of the close: the last IMU file is not kept" } }
                cursor.stop()
                return
            }
            defer { lock.unlock() }
            cursor.stop()
            drainLocked()
            guard broken.value == nil else { return }
            do {
                try files.close()
                counts.value = (files.chunks, files.samples)
            } catch {
                fail("the IMU file cannot be written: \(error)")
            }
        }
    }

    private let root: URL
    private let camera: any HostedCamera
    private let clock: (String) throws -> ClockExchange
    private let idleMs: Int64
    /// One state change at a time: nothing may come between an open's steps.
    private let ops = NSRecursiveLock()
    private let recordings = Locked<[String: Recording]>([:])
    /// The recording made last, for a close that names none.
    private let latest = Locked<Recording?>(nil)
    private let current = Locked<Recording?>(nil)
    private let lastCallNs = Locked(HostClock.ns())

    /// The PC may be in a VPN, and its clock with it.
    private let vpn: Bool

    init(root: URL, camera: any HostedCamera, clock: @escaping (String) throws -> ClockExchange, vpn: Bool = false, idleMs: Int64 = HostedRecorder.idleDefaultMs) {
        self.vpn = vpn
        self.root = root
        self.camera = camera
        self.clock = clock
        self.idleMs = idleMs
        _ = AppFiles.made(root)
        // what a node before this one recorded and the host has not fetched yet
        for d in root.entries where d.isFolder {
            guard let o = d.appending(path: Self.meta).readJSON(), o.objectValue != nil else { continue }
            let r = Recording(id: d.lastPathComponent, dir: d, camera: o["camera"] ?? .object(JSONObject()), clockUrl: o["clock"]?["url"]?.stringValue)
            r.state.value = Self.closedState
            r.outcome = o.string("outcome")
            recordings.with { $0[r.id] = r }
            latest.value = r
            for f in d.entries where f.isFile && f.lastPathComponent.hasPrefix(".") && f.lastPathComponent.hasSuffix(".part") { f.delete() }
            // fetched and freed to the last file: nothing of it is kept any more
            if finals(d).isEmpty { d.delete() }
        }
    }

    var idleSeconds: Double { Double(idleMs) / 1000 }
    /// Frames go into the film: no still is taken meanwhile.
    var filming: Bool { current.value?.state.value == Self.filmingState }
    /// The id of the recording that is open, filming or between its stretches.
    var openId: String? {
        guard let r = current.value, r.state.value != Self.closedState else { return nil }
        return r.id
    }

    /// The open recording for `/status`.
    func summary() -> JSON? {
        current.value.map { JSON.obj(["rec_id": $0.id, "state": $0.state.value]) }
    }

    /// The host has asked about the recording or the stills.
    func touch() { lastCallNs.value = HostClock.ns() }

    private var idleTooLong: Bool { HostClock.ns() - lastCallNs.value > idleMs * 1_000_000 }

    /// Closes an open recording whose host has gone quiet; called now and then.
    func tick() {
        guard let r = current.value, r.state.value != Self.closedState, idleTooLong else { return }
        ops.lock()
        defer { ops.unlock() }
        if current.value === r, r.state.value != Self.closedState, idleTooLong {
            close(r, "failed", "no request from the host for \(idleMs / 1000) s: the node stopped filming and closed the recording")
        }
    }

    // MARK: Open

    private func refuse(_ status: Int, _ why: String) -> HostedStatusError { HostedStatusError(status: status, description: why) }

    func open(_ body: JSON) throws -> JSON {
        ops.lock()
        defer { ops.unlock() }
        let id = body.string("rec_id")
        if !StreamProtocol.validId(id) { throw refuse(400, "rec_id: a letter or digit, then up to 79 of A-Z a-z 0-9 _ -") }
        // GET /record/open and the like are routes, not recordings
        if Self.reserved.contains(id) { throw refuse(400, "rec_id: \(Self.reserved.joined(separator: ", ")) are routes, not recording ids") }
        var clockUrl: String?
        if let v = body["clock"] {
            guard let text = v.stringValue else { throw refuse(400, "clock must be a URL") }
            guard let url = LocalAddress.httpURL(text, vpn: vpn) else { throw refuse(400, "clock: \"\(text)\" is not an http:// URL of a host on the local network") }
            clockUrl = url
        }
        let film = try parseFilm(body)
        let imuHz = try parseImuHz(body)

        if let r = current.value, r.state.value != Self.closedState {
            // the same open again (an answer that got lost): the recording as it is
            if r.id == id { return answer(r) }
            throw refuse(409, "recording \(r.id) is open; close it first")
        }
        let dir = root.appending(path: id, directoryHint: .isDirectory)
        if recordings.value[id] != nil || dir.exists { throw refuse(409, "recording \(id) exists already") }
        var cursor: MotionCursor?
        if imuHz > 0 {
            guard let c = camera.imu(), !c.sensors.isEmpty else { throw refuse(409, "this phone has no gyroscope or accelerometer: open without imu_hz") }
            cursor = c
        }
        let state = camera.state()
        if state.state != "ready" { throw refuse(503, "camera is \(state.state)" + (state.lastError.map { ": \($0)" } ?? "")) }
        guard state.mode == "locked", let profile = state.profile else { throw refuse(409, "no locked profile: POST /lock first") }
        if profile.wbMode != "manual" { throw refuse(409, "the locked white balance is frozen, not set by hand: this camera cannot keep it across the recording") }
        // the still profile's exposure where the body gives none: it must fit a frame
        if film.exposureNs == nil, profile.exposureNs > 1_000_000_000 / Int64(film.fps) {
            throw refuse(409, "the locked exposure of \(Double(profile.exposureNs) / 1e6) ms does not fit a frame at \(film.fps) fps: send exposure_ns (and iso) for the film")
        }

        // nothing is filmed against a clock that does not answer
        var first: ClockExchange?
        if let clockUrl {
            do {
                first = try clock(clockUrl)
            } catch {
                throw refuse(502, "the clock reference does not answer: \(error)")
            }
        }

        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        } catch {
            throw refuse(507, "cannot make \(dir.plainPath)")
        }
        var spec: FilmSpec
        do {
            spec = try camera.video.open(film, dir: dir)
        } catch {
            dir.delete()
            throw refuse(503, "\(error)")
        }
        if spec.chunkS == nil { spec.chunkS = film.chunkS }
        var block = spec.json(intrinsics: camera.calibration())
        // frames and sensors share the host clock
        block.put("boot_minus_mono_ns", 0)
        let r = Recording(id: id, dir: dir, camera: block, clockUrl: clockUrl)
        let log = clockUrl == nil ? nil : ClockLog(dir: dir, fileNs: Int64(film.chunkS * 1e9))
        do {
            try writeMeta(r)
            // the open's own exchange is the log's first line
            if let log, let first { try log.add(first) }
        } catch {
            try? camera.video.close()
            dir.delete()
            throw refuse(507, "the recording cannot be written: \(error)")
        }
        if let cursor {
            let side = ImuSide(cursor: cursor, hz: imuHz, dir: dir, chunkNs: Int64(film.chunkS * 1e9))
            side.start()
            r.imu = side
        }
        if let log, let clockUrl {
            r.log = log
            let ask = clock
            r.logger = ClockLogger(log: log) { try ask(clockUrl) }
        }
        recordings.with { $0[id] = r }
        latest.value = r
        current.value = r
        return answer(r)
    }

    private func parseImuHz(_ b: JSON) throws -> Int {
        guard let v = b["imu_hz"] else { return 0 }
        guard let d = v.doubleValue, d == d.rounded(.down), d >= 0, d <= 1000 else { throw refuse(400, "imu_hz must be a whole number 0..1000") }
        return Int(d)
    }

    private func parseFilm(_ b: JSON) throws -> HostedFilm {
        func number(_ key: String) throws -> Double {
            guard let v = b[key] else { throw refuse(400, "\(key) is needed") }
            guard let d = v.doubleValue, d.isFinite else { throw refuse(400, "\(key) must be a number") }
            return d
        }
        func optional(_ key: String) throws -> Int64? {
            guard let v = b[key] else { return nil }
            guard let d = v.doubleValue, d >= 1, d < 9e18 else { throw refuse(400, "\(key) must be a positive number or null") }
            return Int64(d)
        }
        let chunk = try number("chunk_s")
        if !(chunk >= 1 && chunk <= 60) { throw refuse(400, "chunk_s must be 1..60") }
        let fps = try number("fps")
        if fps != fps.rounded(.down) || fps < 1 || fps > 120 { throw refuse(400, "fps must be a whole number 1..120") }
        let bitrate = try number("bitrate")
        if bitrate < 1e6 || bitrate > 1e9 { throw refuse(400, "bitrate must be 1000000..1000000000") }
        let mode = b["bitrate_mode"].map { $0.stringValue ?? $0.text } ?? FilmFiles.vbr
        if mode != FilmFiles.vbr && mode != FilmFiles.cq { throw refuse(400, "bitrate_mode must be vbr or cq") }
        let exposure = try optional("exposure_ns")
        if let exposure, exposure > 1_000_000_000 / Int64(fps) {
            throw refuse(400, "an exposure of \(exposure) ns does not fit a frame at \(Int(fps)) fps")
        }
        let iso = try optional("iso")
        return HostedFilm(fps: Int(fps), bitrate: Int(bitrate), bitrateMode: mode, chunkS: chunk,
                          exposureNs: exposure, iso: iso.map { Int(clamping: $0) })
    }

    // MARK: Start, stop, close

    /// The recording the body names (`rec_id`, may be left out), when it is
    /// the one open.
    private func opened(_ body: JSON) throws -> Recording {
        guard let r = current.value, r.state.value != Self.closedState else { throw refuse(409, "no recording is open") }
        let id = body.string("rec_id")
        if !id.isEmpty, id != r.id { throw refuse(409, "recording \(id) is not the one open (\(r.id))") }
        return r
    }

    func start(_ body: JSON) throws -> JSON {
        ops.lock()
        defer { ops.unlock() }
        let r = try opened(body)
        if r.state.value == Self.filmingState { return answer(r) }
        if let why = camera.video.failure { throw refuse(503, "the film cannot go on: \(why)") }
        let at = HostClock.ns()
        try camera.video.start()
        r.film.append((at, nil))
        r.state.value = Self.filmingState
        return answer(r)
    }

    func stop(_ body: JSON) throws -> JSON {
        ops.lock()
        defer { ops.unlock() }
        let r = try opened(body)
        if r.state.value == Self.filmingState { try end(r) }
        return answer(r)
    }

    /// The stretch under way ends: the film stopped, the chunk closed.
    private func end(_ r: Recording) throws {
        defer {
            if let last = r.film.indices.last { r.film[last].1 = HostClock.ns() }
            r.state.value = Self.openState
        }
        try camera.video.stop()
    }

    func close(_ body: JSON) throws -> JSON {
        ops.lock()
        defer { ops.unlock() }
        let id = body.string("rec_id")
        let r: Recording
        if !id.isEmpty {
            guard let found = recordings.value[id] else { throw refuse(404, "no recording \(id)") }
            r = found
        } else {
            guard let found = current.value ?? latest.value else { throw refuse(409, "no recording") }
            r = found
        }
        if r.state.value != Self.closedState { close(r, "done", "") }
        return answer(r)
    }

    /// Ends `r` for good: the film stopped and closed, the last files,
    /// `run.json`. Under `ops`.
    private func close(_ r: Recording, _ outcome: String, _ reason: String) {
        var result = outcome
        var why = reason
        func failed(_ text: String) {
            if result != "failed" {
                result = "failed"
                why = text
            }
        }
        if r.state.value == Self.filmingState {
            do { try end(r) } catch { failed("the film did not stop: \(error)") }
        }
        do { try camera.video.close() } catch { failed("the film could not be closed: \(error)") }
        if let f = camera.video.failure { failed("the film broke off: \(f)") }
        r.imu?.close()
        if let f = r.imu?.failure { failed(f) }
        r.logger?.stop()
        if let f = r.logger?.fatal.value { failed(f) }
        do { try r.log?.close() } catch { failed("the clock log cannot be closed: \(error)") }
        let now = HostClock.ns()
        let film = r.film.map { ($0.0, $0.1 ?? now) }
        let run = FilmFiles.runJson(outcome: result, reason: why, videoChunks: camera.video.chunks,
                                    clockChunks: r.log?.files ?? 0, film: film, imu: r.imu?.totals)
        do {
            try FilmFiles.writeAtomically(r.dir, FilmFiles.runJSON, run.text)
        } catch {
            failed("run.json cannot be written: \(error)")
        }
        r.outcome = result
        r.reason = why
        r.final = live(r)
        r.state.value = Self.closedState
        // the files are there either way; only a later node would not find the recording
        try? writeMeta(r)
        if current.value === r { current.value = nil }
    }

    /// Closes what is open, as the node stops.
    func shutdown() {
        ops.lock()
        defer { ops.unlock() }
        if let r = current.value, r.state.value != Self.closedState { close(r, "failed", "the node was stopped") }
    }

    // MARK: What the host fetches

    private func find(_ id: String) throws -> Recording {
        guard let r = recordings.value[id] else { throw refuse(404, "no recording \(id)") }
        return r
    }

    func status(_ id: String) throws -> JSON { answer(try find(id)) }

    /// The file `name` of a recording, once it has its final name, and its hash.
    func file(_ id: String, _ name: String) throws -> (URL, String) {
        let r = try find(id)
        let f = r.dir.appending(path: name)
        guard FilmFiles.isFinal(name), f.isFile, let hash = sha(r, f) else { throw refuse(404, "recording \(id) has no file \(name)") }
        return (f, hash)
    }

    /// The host has stored `name`: the node frees it.
    func delete(_ id: String, _ name: String) throws -> JSON {
        let (f, _) = try file(id, name)
        let r = try find(id)
        do {
            try FileManager.default.removeItem(at: f)
        } catch {
            throw refuse(500, "\(name) cannot be deleted")
        }
        r.sha.with { $0[name] = nil }
        // closed, and the host holds all of it: its directory goes
        ops.lock()
        if r.state.value == Self.closedState, finals(r.dir).isEmpty { r.dir.delete() }
        ops.unlock()
        return JSON.obj(["deleted": name])
    }

    private func answer(_ r: Recording) -> JSON {
        var files: [JSON] = []
        for f in finals(r.dir) {
            guard let hash = sha(r, f) else { continue }
            files.append(JSON.obj(["name": f.lastPathComponent, "size": f.fileSize, "sha256": hash]))
        }
        let state = r.state.value
        var o = JSON.obj(["rec_id": r.id, "state": state])
        o.put("files", files)
        o.put("camera", r.camera)
        // while it is open, as it stands; once closed, as it ended
        let stats = current.value === r && state != Self.closedState ? live(r) : r.final
        o.put("clock", stats?["clock"] ?? r.clockUrl.map { JSON.obj(["url": $0]) })
        if let pairs = stats?.objectValue {
            for key in ["frames", "chunks", "physical_ids", "error", "imu"] {
                if let v = pairs[key] { o.put(key, v) }
            }
        }
        if state == Self.closedState {
            o.put("outcome", r.outcome)
            o.put("reason", r.reason)
        }
        return o
    }

    /// The film and the clock exchanges as they stand.
    private func live(_ r: Recording) -> JSON {
        var clockStats: JSON?
        if let url = r.clockUrl, let log = r.log, let logger = r.logger {
            var c = JSON.obj(["url": url, "exchanges": log.exchanges, "failed": logger.failed.value])
            c.put("last_delay_ns", log.lastDelayNs)
            c.put("last_error", logger.lastError.value)
            clockStats = c
        }
        var o = JSON.obj(["frames": camera.video.frames, "chunks": camera.video.chunks, "physical_ids": [String]()])
        o.put("error", camera.video.failure)
        o.put("clock", clockStats)
        if let imu = r.imu { o.put("imu", imu.json) }
        return o
    }

    private func finals(_ dir: URL) -> [URL] {
        dir.entries.filter { $0.isFile && FilmFiles.isFinal($0.lastPathComponent) }
    }

    /// Worked out once: a file with its final name does not change.
    private func sha(_ r: Recording, _ f: URL) -> String? {
        let name = f.lastPathComponent
        if let known = r.sha.value[name] { return known }
        guard let hash = try? sha256Hex(file: f) else { return nil }
        r.sha.with { $0[name] = hash }
        return hash
    }

    private func writeMeta(_ r: Recording) throws {
        var o = JSON.obj(["rec_id": r.id])
        o.put("camera", r.camera)
        o.put("clock", r.clockUrl.map { JSON.obj(["url": $0]) })
        o.put("outcome", r.outcome)
        try FilmFiles.writeAtomically(r.dir, Self.meta, o.text)
    }
}
