import Foundation

/// The phone's side of `easyscanner.hosted`, version 1 (docs/HOSTED.md), over
/// a `HostedCamera`. `handle` takes a request and answers it; errors are
/// `{"error": "..."}`. Stills are kept as files in `store` until the host
/// deletes them, and all of them go when the node closes.
final class HostedAPI: @unchecked Sendable {
    static let app = "easyscanner"
    static let protocolName = "easyscanner.hosted"
    static let protocolVersion = 1
    static let defaultPort = 8080
    /// The port a stream's host connects to unless Settings say another.
    static let defaultStreamPort = 8081

    static let queued = "queued"
    static let exposed = "exposed"
    static let stored = "stored"
    static let failed = "failed"
    private static let states = [queued, exposed, stored, failed]
    private static let routes: Set<String> = [
        "/status", "/capabilities", "/lock", "/profile", "/unlock", "/shots", "/preview", "/tilt", "/healthz",
        "/stream/open", "/stream/close", "/calibration",
    ]
    private static let calibrationRoutes = ["GET /calibration", "GET /calibration/{name}"]

    /// Below this much free storage no new still is taken.
    static let minFreeBytes: Int64 = 200 * 1024 * 1024
    private static let boundary = "frame"
    static let shotWaitMs: Int64 = 10_000
    static let maxFetchWaitMs: Int64 = 60_000
    /// Stills that may wait for the camera at once.
    static let maxQueued = 8

    private final class Shot {
        let id: String
        let meta: JSON?
        let createdMs: Int64
        let profile: HostedProfile
        var state = HostedAPI.queued
        var error: String?
        var frame: HostedFrame?
        var exposedMs: Int64?
        var storedMs: Int64?
        var file: URL?
        var sha256: String?
        var size = 0
        var width = 0
        var height = 0
        var paired: String?
        /// The app's calibration where it holds at the still's focus.
        var intrinsics: JSON?

        init(id: String, meta: JSON?, createdMs: Int64, profile: HostedProfile) {
            self.id = id
            self.meta = meta
            self.createdMs = createdMs
            self.profile = profile
        }
    }

    private let camera: any HostedCamera
    private let store: URL
    private let appVersion: String
    private let settleWaitMs: Int64
    private let previewStallMs: Int64
    private let appScanOpen: () -> Bool
    private let calibrationDir: URL?
    private let deviceInfo: () -> JSON

    /// Guards the shots; signalled when one of them moves on.
    private let changed = NSCondition()
    private var shots: [String: Shot] = [:]
    private var order: [String] = []
    private var generated = 0
    /// A recording's open and a stream's open, each with its check that the
    /// other is not open, one at a time: both take the camera's one encoder.
    private let videoOpen = NSLock()
    /// Writes and hashes the stills: not on the camera's thread.
    private let writer = DispatchQueue(label: "node-store", qos: .userInitiated)
    private let closed = Locked(false)
    private let recorder: HostedRecorder?
    private let streamer: HostedStreamer
    private var watchdog: Ticker?

    /// - Parameters:
    ///   - recordings: where recordings are kept; nil: the node does not record.
    ///   - clock: one exchange with the clock reference at a URL.
    ///   - vpn: a PC in a VPN is served, and may name its clock there.
    ///   - listen: a socket listening on a port for a stream's host.
    ///   - calibrationDir: where the three calibration files are; nil: none are served.
    ///   - screen: what the phone's screen shows of a stream.
    ///   - deviceInfo: `/status`'s `device` additions: what the phone is.
    init(camera: any HostedCamera,
         store: URL,
         appVersion: String,
         settleWaitMs: Int64 = 3000,
         previewStallMs: Int64 = 5000,
         recordings: URL? = nil,
         clock: @escaping (String) throws -> ClockExchange = { try ClockExchange.ask($0) },
         vpn: Bool = false,
         recordIdleMs: Int64 = HostedRecorder.idleDefaultMs,
         streamPort: Int = HostedAPI.defaultStreamPort,
         listen: @escaping (Int) throws -> TCPListener = { try TCPListener(port: $0, backlog: 4) },
         streamTiming: StreamTiming = StreamTiming(),
         appScanOpen: @escaping () -> Bool = { false },
         calibrationDir: URL? = AppFiles.engine,
         screen: StreamScreen = StreamScreen(),
         deviceInfo: @escaping () -> JSON = { CaptureFiles.statusDevice() }) {
        self.camera = camera
        self.store = store
        self.appVersion = appVersion
        self.settleWaitMs = settleWaitMs
        self.previewStallMs = previewStallMs
        self.appScanOpen = appScanOpen
        self.calibrationDir = calibrationDir
        self.deviceInfo = deviceInfo
        recorder = recordings.map { HostedRecorder(root: $0, camera: camera, clock: clock, vpn: vpn, idleMs: recordIdleMs) }
        streamer = HostedStreamer(camera: camera, appVersion: appVersion, port: streamPort, listen: listen, screen: screen, timing: streamTiming)
        _ = AppFiles.made(store)
        // what a run before this one left behind is nobody's any more
        for f in store.entries { f.delete() }
        if let r = recorder {
            let every = max(10, min(recordIdleMs / 4, 1000))
            watchdog = Ticker(ms: Int(every), name: "node-record-watchdog") { r.tick() }
        }
    }

    /// What the screen shows of the stream that is open.
    var streamScreen: StreamScreen { streamer.screen }
    /// The open recording's id.
    var recordingId: String? { recorder?.openId }

    /// The phone's Wi-Fi address is `next` now: the stream that is open ends
    /// only when it was opened on another. May wait for the stream to close:
    /// not on the main thread.
    func addressChanged(_ next: [String]) { streamer.addressChanged(next) }

    /// Frees every still and ends every wait; an open recording is closed, and
    /// its files stay. Not on the main thread.
    func close() {
        closed.value = true
        streamer.shutdown()
        watchdog?.stop()
        recorder?.shutdown()
        changed.lock()
        changed.broadcast()
        changed.unlock()
        writer.sync {}
        changed.lock()
        for s in shots.values { s.file?.delete() }
        shots.removeAll()
        order.removeAll()
        changed.broadcast()
        changed.unlock()
        for f in store.entries { f.delete() }
    }

    private func locked<R>(_ body: () -> R) -> R {
        changed.lock()
        defer { changed.unlock() }
        return body()
    }

    func handle(_ request: HostedRequest) -> HostedResponse {
        var path = request.path
        while path.hasSuffix("/") { path.removeLast() }
        if path.isEmpty { path = "/" }
        // a host asks about its recording and its stills; its monitor polls /status whether a recording runs or not
        if path.hasPrefix("/record") || path.hasPrefix("/shots") { recorder?.touch() }
        do {
            return try route(path, request)
        } catch let e as HostedRequestError {
            return .error(400, e.description)
        } catch let e as HostedStatusError {
            return .error(e.status, e.description)
        } catch let e as HostedCameraError {
            // the camera could not do it: the same request later may work
            return .error(503, e.description)
        } catch {
            return .error(500, "\(error)")
        }
    }

    private func route(_ path: String, _ request: HostedRequest) throws -> HostedResponse {
        let get = request.method == "GET"
        let post = request.method == "POST"
        let camOp = path == "/lock" || path == "/profile" || path == "/unlock"
        if path == "/status", get { return .json(200, status()) }
        if path == "/capabilities", get { return .json(200, capabilities()) }
        if path == "/healthz", get { return .bytes(status: 200, contentType: "text/plain", body: Data("ok".utf8), headers: []) }
        // the film is on the profile: it is not changed under it
        if camOp, post, recorder?.filming == true { return .error(409, "filming: the profile cannot change until POST /record/stop") }
        if camOp, post, streamer.isOpen { return .error(409, "a stream is open: the profile cannot change until POST /stream/close") }
        if path == "/lock", post {
            // a hint the lock could not take is refused before the camera meters
            let hint = try body(request)
            try HostedControls.checkHint(hint)
            return try control { try camera.lock(hint) }
        }
        if path == "/profile", post {
            let patch = try body(request)
            try HostedControls.checkPatch(patch)
            return try control { try camera.profile(patch) }
        }
        if path == "/unlock", post {
            try camera.unlock()
            let c = camera.state()
            var o = JSON.obj(["mode": c.mode, "settled": c.settled])
            o.put("profile", c.profile?.json)
            o.put("profile_fingerprint", c.profile?.fingerprint)
            return .json(200, o)
        }
        if path == "/shots", post { return try shoot(body(request)) }
        if path == "/shots", get { return .json(200, list(request.query["state"])) }
        if path.hasPrefix("/shots/") { return shot(request.method, String(path.dropFirst("/shots/".count)), request.query) }
        if path == "/calibration", get { return .json(200, calibrationList()) }
        if path.hasPrefix("/calibration/"), get { return calibrationFile(String(path.dropFirst("/calibration/".count))) }
        if path == "/calibration" || path.hasPrefix("/calibration/") { return .error(405, "\(request.method) is not for \(path)") }
        if path == "/preview", get {
            return .stream(contentType: "multipart/x-mixed-replace; boundary=\(Self.boundary)") { [weak self] out, open in
                try self?.preview(out, open)
            }
        }
        if path == "/tilt", get { return .json(200, camera.tilt()) }
        if path.hasPrefix("/record") { return try record(request.method, path, request) }
        if path == "/stream/open", post {
            videoOpen.lock()
            defer { videoOpen.unlock() }
            return .json(200, try streamer.open(body(request), busy: streamBusy()))
        }
        if path == "/stream/close", post { return .json(200, try streamer.close(body(request))) }
        if Self.routes.contains(path) { return .error(405, "\(request.method) is not for \(path)") }
        return .error(404, "no route \(path)")
    }

    private func body(_ request: HostedRequest) throws -> JSON {
        if request.body.isEmpty { return .object(JSONObject()) }
        guard let o = try? JSON.parse(request.body), o.objectValue != nil else {
            throw HostedRequestError(description: "the body is not a JSON object")
        }
        return o
    }

    // MARK: Recording

    private func record(_ method: String, _ path: String, _ request: HostedRequest) throws -> HostedResponse {
        guard let r = recorder else { return .error(404, "this phone does not record") }
        let post = method == "POST"
        let notFor = HostedResponse.error(405, "\(method) is not for \(path)")
        switch path {
        case "/record/open":
            guard post else { return notFor }
            videoOpen.lock()
            defer { videoOpen.unlock() }
            if streamer.isOpen { return .error(409, "a stream is open: a recording waits for POST /stream/close") }
            return .json(200, try r.open(body(request)))
        case "/record/start":
            guard post else { return notFor }
            return .json(200, try r.start(body(request)))
        case "/record/stop":
            guard post else { return notFor }
            return .json(200, try r.stop(body(request)))
        case "/record/close":
            guard post else { return notFor }
            return .json(200, try r.close(body(request)))
        default: break
        }
        guard path.hasPrefix("/record/") else { return .error(404, "no route \(path)") }
        let parts = path.dropFirst("/record/".count).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let files = parts.count == 3 && parts[1] == "files"
        if parts.count == 1, method == "GET" { return .json(200, try r.status(parts[0])) }
        if files, method == "GET" {
            let (url, sha) = try r.file(parts[0], parts[2])
            let type = url.lastPathComponent.hasSuffix(".mp4") ? "video/mp4" : "application/octet-stream"
            return .file(status: 200, contentType: type, url: url, headers: [("X-Sha256", sha), ("Cache-Control", "no-store")])
        }
        if files, method == "DELETE" { return .json(200, try r.delete(parts[0], parts[2])) }
        if parts.count == 1 || files { return notFor }
        return .error(404, "no route \(path)")
    }

    // MARK: Capabilities and calibration

    /// The camera's, the app's calibration of it, and what the node can do
    /// with it beyond stills.
    private func capabilities() -> JSON {
        var o = camera.capabilities()
        o.put("intrinsics", camera.calibration())
        var record: JSON?
        if let r = recorder {
            var imu: JSON?
            if let cursor = camera.imu(), !cursor.sensors.isEmpty {
                imu = JSON.obj(["kinds": cursor.sensors.map(\.kind), "max_hz": cursor.maxHz])
            }
            var v = JSON.obj(["version": HostedRecorder.version, "routes": HostedRecorder.routes, "idle_close_s": r.idleSeconds])
            v.put("files", ["video_NNNN.mp4", "video_NNNN.json", "imu_NNNN.bin", "clock_NNNN.jsonl", "run.json"])
            v.put("imu", imu)
            record = v
        }
        var calibration: JSON?
        if calibrationDir != nil {
            calibration = JSON.obj(["routes": Self.calibrationRoutes, "names": CaptureFiles.calibrationFiles])
        }
        o.put("calibration", calibration)
        o.put("record", record)
        o.put("record_refusal", nil)
        o.put("stream", streamer.capabilities())
        o.put("stream_refusal", nil)
        return o
    }

    /// `[{name, size, sha256}]` of the calibration files that exist.
    private func calibrationList() -> JSON {
        var out: [JSON] = []
        for name in CaptureFiles.calibrationFiles {
            guard let data = calibrationBytes(name) else { continue }
            out.append(JSON.obj(["name": name, "size": data.count, "sha256": sha256Hex(data)]))
        }
        return .array(out)
    }

    private func calibrationFile(_ name: String) -> HostedResponse {
        // only the three names: nothing else is looked up on the disk
        if !CaptureFiles.calibrationFiles.contains(name) { return .error(404, "no calibration file \(name)") }
        guard let data = calibrationBytes(name) else { return .error(404, "the phone holds no \(name)") }
        return .bytes(status: 200, contentType: "application/json", body: data,
                      headers: [("X-Sha256", sha256Hex(data)), ("Cache-Control", "no-store")])
    }

    private func calibrationBytes(_ name: String) -> Data? {
        guard let dir = calibrationDir else { return nil }
        let f = dir.appending(path: name)
        return f.isFile ? try? Data(contentsOf: f) : nil
    }

    private func streamBusy() -> String? {
        if let id = recorder?.openId { return "recording \(id) is open; close it first" }
        return appScanOpen() ? "a scan of the app's own is open on the phone" : nil
    }

    // MARK: Status and control

    private func status() -> JSON {
        let c = camera.state()
        let (counts, bytes) = locked { () -> ([String: Int], Int) in
            var counts: [String: Int] = [:]
            var bytes = 0
            for s in shots.values {
                counts[s.state, default: 0] += 1
                bytes += s.size
            }
            return (counts, bytes)
        }
        // what a host recognises the phone by
        var o = JSON.obj(["app": Self.app, "protocol": Self.protocolName, "protocol_version": Self.protocolVersion, "app_version": appVersion])
        o.put("state", c.state)
        o.put("mode", c.mode)
        o.put("settled", c.settled)
        o.put("settle_issues", c.settleIssues)
        o.put("control_op", c.controlOp)
        o.put("last_error", c.lastError)
        o.put("camera_id", c.cameraId)
        o.put("still_size", c.stillSize.map { [$0.width, $0.height] })
        o.put("profile", c.profile?.json)
        o.put("profile_fingerprint", c.profile?.fingerprint)
        var held = JSON.object(JSONObject())
        for s in Self.states { held.put(s, counts[s] ?? 0) }
        held.put("stored_bytes", bytes)
        o.put("shots", held)
        o.put("recording", recorder?.summary())
        o.put("stream", streamer.status())
        var device = camera.device()
        if let free = device["storage_free_bytes"] {
            o.put("storage_free_bytes", free)
            device.remove("storage_free_bytes")
        }
        // what the phone is, next to what it reports of its state
        let info = deviceInfo().objectValue ?? JSONObject()
        for k in info.keys { device.put(k, info[k]) }
        o.put("device", device)
        return o
    }

    /// A lock or a profile change: the profile it settled on.
    private func control(_ op: () throws -> HostedProfile) throws -> HostedResponse {
        let started = HostClock.ns()
        let profile = try op()
        var o = JSON.obj(["mode": "locked", "settled": true, "settle_ms": (HostClock.ns() - started) / 1_000_000])
        o.put("profile", profile.json)
        o.put("profile_fingerprint", profile.fingerprint)
        return .json(200, o)
    }

    // MARK: Shots

    private func shoot(_ body: JSON) throws -> HostedResponse {
        // an id is the caller's; without one the node names the shot itself
        let id: String
        if let v = body["id"] {
            id = v.stringValue ?? v.text
        } else {
            let n = locked { () -> Int in
                generated += 1
                return generated
            }
            id = "s\(wallMs())-\(n)"
        }
        if !StreamProtocol.validId(id) { throw HostedRequestError(description: "bad shot id: a letter or digit, then up to 79 of A-Z a-z 0-9 _ -") }
        let wait = body["wait"].map { $0.stringValue ?? $0.text } ?? "exposed"
        if wait != "none", wait != "exposed", wait != "stored" { throw HostedRequestError(description: "wait must be none, exposed or stored") }
        let timeoutMs = body.int("timeout_ms") ?? Self.shotWaitMs
        if timeoutMs < 0 || timeoutMs > Self.maxFetchWaitMs { throw HostedRequestError(description: "timeout_ms must be 0..\(Self.maxFetchWaitMs)") }

        let known = locked { shots[id] }
        // a known id is never shot twice: asking again is asking how it went
        let shot: Shot
        if let known {
            shot = known
        } else {
            if recorder?.filming == true { return .error(409, "filming: a still is taken between the stretches, after POST /record/stop") }
            if streamer.isOpen { return .error(409, "a stream is open: its stills go through STILL_REQUEST") }
            var c = camera.state()
            // nothing is recorded for a refusal: the same id may be sent again
            if c.state != "ready" { return .error(503, cameraIs(c)) }
            if c.mode != "locked" || c.profile == nil { return .error(409, "no locked profile") }
            // a camera still moving to its profile is waited for a moment
            let giveUp = HostClock.ns() + settleWaitMs * 1_000_000
            while !c.settled, c.state == "ready", c.mode == "locked", HostClock.ns() < giveUp, !closed.value {
                Thread.sleep(forTimeInterval: 0.05)
                c = camera.state()
            }
            if c.state != "ready" { return .error(503, cameraIs(c)) }
            guard c.mode == "locked", let profile = c.profile else { return .error(409, "no locked profile") }
            if !c.settled {
                let why = c.settleIssues.joined(separator: ", ")
                return .error(503, "not settled: " + (why.isEmpty ? "the camera is still moving to the profile" : why))
            }
            let free = AppFiles.freeBytes(store)
            if free > 0, free < Self.minFreeBytes { return .error(507, "storage almost full: \(free) bytes free") }
            let meta = body["meta"]
            let (made, fresh) = locked { () -> (Shot?, Bool) in
                if let s = shots[id] { return (s, false) }
                if shots.values.filter({ $0.state == Self.queued }).count >= Self.maxQueued { return (nil, false) }
                let s = Shot(id: id, meta: meta, createdMs: wallMs(), profile: profile)
                shots[id] = s
                order.append(id)
                return (s, true)
            }
            guard let made else { return .error(503, "too many shots waiting") }
            if fresh { start(made) }
            shot = made
        }

        let reached = { shot.state != Self.queued && (wait == "exposed" || shot.state != Self.exposed) }
        if wait != "none" { waitFor(timeoutMs, reached) }
        let (state, there, record) = locked { (shot.state, reached(), self.record(shot)) }
        let status: Int
        if state == Self.failed {
            // a shot that failed is said with an error status, and stays failed for this id
            status = 500
        } else if wait == "none" {
            status = known == nil ? 202 : 200
        } else if !there {
            // not that far in time: the record so far; asking again with the same id waits on
            status = 504
        } else {
            status = known == nil ? 201 : 200
        }
        return .json(status, record)
    }

    private func cameraIs(_ c: HostedCameraState) -> String {
        "camera is \(c.state)" + (c.lastError.map { ": \($0)" } ?? "")
    }

    private func fail(_ shot: Shot, _ why: String) {
        changed.lock()
        shot.error = why
        shot.state = Self.failed
        changed.broadcast()
        changed.unlock()
    }

    private func start(_ shot: Shot) {
        camera.shoot(onExposed: { [self] frame in
            let intrinsics = HostedCalibration.at(camera.calibration(), focusDiopters: frame.focusDiopters.map { Double($0) })
            changed.lock()
            if shot.state == Self.queued {
                shot.frame = frame
                shot.intrinsics = intrinsics
                shot.exposedMs = wallMs()
                shot.state = Self.exposed
                changed.broadcast()
            }
            changed.unlock()
        }, onPhoto: { [self] result in
            switch result {
            case .failure(let e):
                fail(shot, e.description)
            case .success(let photo):
                if closed.value {
                    fail(shot, "the node was stopped")
                    return
                }
                writer.async { [self] in keep(shot, photo) }
            }
        })
    }

    /// Written before it is announced: a shot that says "stored" has its file.
    private func keep(_ shot: Shot, _ photo: StillPhoto) {
        let file = store.appending(path: "\(shot.id).jpg")
        var failure: String?
        var written = false
        var sha = ""
        if closed.value {
            failure = "the photograph could not be written: the node was stopped"
        } else {
            do {
                written = true
                try photo.jpeg.write(to: file)
                sha = sha256Hex(photo.jpeg)
            } catch {
                failure = "the photograph could not be written: \(error.localizedDescription)"
            }
        }
        changed.lock()
        defer {
            changed.broadcast()
            changed.unlock()
        }
        if failure != nil || closed.value || shots[shot.id] !== shot {
            // only what this task wrote
            if written { file.delete() }
            shot.error = failure ?? "deleted before it was stored"
            shot.state = Self.failed
        } else {
            shot.file = file
            shot.size = photo.jpeg.count
            shot.sha256 = sha
            shot.width = photo.width
            shot.height = photo.height
            // the photograph carries its own timestamp
            shot.paired = "timestamp"
            shot.storedMs = wallMs()
            shot.state = Self.stored
        }
    }

    /// Waits until `done` holds, the node closes or `maxMs` have passed.
    private func waitFor(_ maxMs: Int64, _ done: () -> Bool) {
        let until = Date(timeIntervalSinceNow: Double(maxMs) / 1000)
        changed.lock()
        defer { changed.unlock() }
        while !done(), !closed.value {
            if !changed.wait(until: until) { break }
        }
    }

    private func shot(_ method: String, _ name: String, _ query: [String: String]) -> HostedResponse {
        let wantsJpeg = name.hasSuffix(".jpg")
        let id = wantsJpeg ? String(name.dropLast(4)) : name
        guard let shot = locked({ shots[id] }) else { return .error(404, "no shot \(id)") }
        if method == "DELETE", !wantsJpeg {
            let unfinished = locked { () -> String? in
                if shot.state == Self.queued || shot.state == Self.exposed { return shot.state }
                shots[id] = nil
                order.removeAll { $0 == id }
                shot.file?.delete()
                changed.broadcast()
                return nil
            }
            // a still on its way is not there to free yet
            if let unfinished { return .error(409, "shot \(id) is still \(unfinished)") }
            return .json(200, JSON.obj(["deleted": id]))
        }
        if method == "GET", wantsJpeg {
            let asked = query["wait_ms"].flatMap { Int64($0) } ?? 0
            waitFor(min(max(asked, 0), Self.maxFetchWaitMs)) { shot.state == Self.stored || shot.state == Self.failed }
            let (state, file, sha, why) = locked { (shot.state, shot.file, shot.sha256, shot.error) }
            // the shot itself failed: asking again will not change it
            if state == Self.failed { return .error(409, "shot \(id) failed: \(why ?? "")") }
            // not there yet: the same request later will find it
            guard state == Self.stored, let file, let sha else { return .error(504, "shot \(id) is not stored yet (state \(state))") }
            guard let data = try? Data(contentsOf: file) else { return .error(404, "shot \(id) is gone") }
            return .bytes(status: 200, contentType: "image/jpeg", body: data, headers: [("X-Sha256", sha), ("Cache-Control", "no-store")])
        }
        if method == "GET" { return .json(200, locked { record(shot) }) }
        return .error(405, "\(method) is not for a shot")
    }

    private func list(_ state: String?) -> JSON {
        locked {
            var out: [JSON] = []
            for id in order {
                if let s = shots[id], state == nil || s.state == state { out.append(record(s)) }
            }
            return .array(out)
        }
    }

    /// The record of a shot as the host reads it; under `changed`.
    private func record(_ s: Shot) -> JSON {
        let deviations = s.frame.map { Self.deviations(s.profile, $0) } ?? []
        var o = JSON.obj(["id": s.id, "state": s.state])
        o.put("meta", s.meta)
        o.put("error", s.error)
        o.put("created_at_ms", s.createdMs)
        o.put("profile", s.profile.json)
        o.put("profile_fingerprint", s.profile.fingerprint)
        // whether the sensor reports having shot exactly the profile; null until it has reported
        o.put("verified", s.frame.map { _ in deviations.isEmpty })
        o.put("deviations", deviations)
        o.put("frame", s.frame?.json)
        var latency = JSON.object(JSONObject())
        latency.put("to_exposed", s.exposedMs.map { $0 - s.createdMs })
        latency.put("to_stored", s.storedMs.map { $0 - s.createdMs })
        o.put("latency_ms", latency)
        o.put("width", s.width)
        o.put("height", s.height)
        o.put("bytes", s.size)
        o.put("sha256", s.sha256)
        o.put("paired", s.paired)
        // the app's calibration, only where it holds for this still
        if let k = s.intrinsics { o.put("intrinsics", k) }
        return o
    }

    /// Where the sensor says it did not shoot the profile; empty when it did.
    static func deviations(_ profile: HostedProfile, _ frame: HostedFrame) -> [String] {
        var out: [String] = []
        if let e = frame.exposureNs, !HostedProfile.near(Double(profile.exposureNs), Double(e), relative: HostedProfile.exposureTolerance, slack: 0) {
            out.append("exposure_ns \(profile.exposureNs) -> \(e)")
        }
        if let i = frame.iso, !HostedProfile.near(Double(profile.iso), Double(i), relative: HostedProfile.isoTolerance, slack: 1) {
            out.append("iso \(profile.iso) -> \(i)")
        }
        // a lens that does not move cannot be anywhere else
        if !profile.focusFixed, let f = frame.focusDiopters,
           !HostedProfile.near(Double(profile.focusDiopters), Double(f), relative: HostedProfile.focusTolerance, slack: HostedProfile.focusSlack) {
            out.append(fmt("focus_diopters %.3f -> %.3f", Double(profile.focusDiopters), Double(f)))
        }
        return out
    }

    // MARK: Preview

    /// MJPEG: each new frame as a part, until the client goes away or the node
    /// stops; it ends too when no new frame comes for `previewStallMs`.
    private func preview(_ out: HostedOutput, _ open: () -> Bool) throws {
        var last: Int64 = -1
        var lastAt = HostClock.ns()
        while open(), !closed.value {
            guard let frame = camera.preview(), frame.0 != last else {
                if HostClock.ns() - lastAt > previewStallMs * 1_000_000 { return }
                Thread.sleep(forTimeInterval: 0.02)
                continue
            }
            last = frame.0
            let jpeg = frame.1
            lastAt = HostClock.ns()
            var part = Data("--\(Self.boundary)\r\nContent-Type: image/jpeg\r\nContent-Length: \(jpeg.count)\r\n\r\n".utf8)
            part.append(jpeg)
            part.append(Data("\r\n".utf8))
            try out.write(part)
        }
    }
}
