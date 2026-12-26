import Foundation

/// The node's live streams (docs/STREAM.md, "Hosted"). A stream is open from
/// its open until a close, the host's `END`, or 60 s without a host; it feeds
/// the camera's encoder only while a host is connected, takes the stills the
/// host asks for and keeps the calibrations it sends. The phone's half of the
/// stream is a `StreamUplink`.
final class HostedStreamer: @unchecked Sendable {
    static let version = 1
    static let routes = ["POST /stream/open", "POST /stream/close"]
    static let closedState = "closed"
    static let defaultBitrate = 20_000_000
    static let defaultImuHz = 200
    static let closeReason = "close"
    static let addressChangedReason = "the phone's Wi-Fi address changed"
    private static let closeWaitMs: Int64 = 10_000

    /// The port a host connects to: Settings' stream port.
    let port: Int
    /// What the phone's screen shows of the stream that is open.
    let screen: StreamScreen
    private let camera: any HostedCamera
    private let appVersion: String
    private let listen: (Int) throws -> TCPListener
    private let timing: StreamTiming
    private let ops = NSRecursiveLock()
    private let current = Locked<LiveStream?>(nil)
    /// The stream closed last and its close's answer: a close sent again gets it.
    private let last = Locked<(id: String, answer: JSON)?>(nil)
    private let address = Locked<String?>(nil)
    private let several = Locked(false)

    init(camera: any HostedCamera, appVersion: String, port: Int, listen: @escaping (Int) throws -> TCPListener,
         screen: StreamScreen, timing: StreamTiming = StreamTiming()) {
        self.camera = camera
        self.appVersion = appVersion
        self.port = port
        self.listen = listen
        self.screen = screen
        self.timing = timing
    }

    /// The profile, the stills and recordings wait for a stream's close.
    var isOpen: Bool { current.value != nil }

    /// `capabilities.stream`.
    func capabilities() -> JSON {
        var imu: JSON?
        if let c = camera.imu(), !c.sensors.isEmpty { imu = JSON.obj(["kinds": c.sensors.map(\.kind), "max_hz": c.maxHz]) }
        var o = JSON.obj(["version": Self.version, "schema": StreamProtocol.schema, "routes": Self.routes, "port": port])
        o.put("video_timebase", HostClock.videoTimebase)
        o.put("imu", imu)
        return o
    }

    /// `status.stream`.
    func status() -> JSON? {
        current.value.map { JSON.obj(["stream_id": $0.id, "connected": $0.connectedNow]) }
    }

    private func refuse(_ status: Int, _ why: String) -> HostedStatusError { HostedStatusError(status: status, description: why) }

    // MARK: Open

    /// `POST /stream/open`. `busy`: why the node cannot stream now.
    func open(_ body: JSON, busy: String?) throws -> JSON {
        ops.lock()
        defer { ops.unlock() }
        var imu: MotionCursor?
        if let c = camera.imu(), !c.sensors.isEmpty { imu = c }
        let film = try parse(body, hasImu: imu != nil)
        if let s = current.value { throw refuse(409, "stream \(s.id) is open; close it first") }
        if let busy { throw refuse(409, busy) }
        if film.imuHz > 0, imu == nil { throw refuse(409, "this phone has no gyroscope or accelerometer: open without imu_hz") }
        let state = camera.state()
        if state.state != "ready" { throw refuse(503, "camera is \(state.state)" + (state.lastError.map { ": \($0)" } ?? "")) }
        guard state.mode == "locked", let profile = state.profile else { throw refuse(409, "no locked profile: POST /lock first") }
        if profile.wbMode != "manual" { throw refuse(409, "the locked white balance is frozen, not set by hand: this camera cannot keep it across the stream") }
        if film.exposureNs == nil, profile.exposureNs > 1_000_000_000 / Int64(film.fps) {
            throw refuse(409, "the locked exposure of \(Double(profile.exposureNs) / 1e6) ms does not fit a frame at \(film.fps) fps: send exposure_ns (and iso) for the stream")
        }
        let server: TCPListener
        do {
            server = try listen(port)
        } catch {
            throw refuse(503, "the stream port \(port) cannot be opened: \(error)")
        }
        let s = LiveStream(owner: self, id: StreamProtocol.newStreamId(), film: film, imu: film.imuHz > 0 ? imu : nil)
        // current before a host can connect: a stream that closes at once takes itself out again
        current.value = s
        do {
            try s.start(server)
        } catch {
            current.value = nil
            server.close()
            throw refuse(503, "\(error)")
        }
        return s.answer
    }

    private func parse(_ b: JSON, hasImu: Bool) throws -> StreamFilm {
        func whole(_ key: String, _ range: ClosedRange<Int>, _ fallback: Int) throws -> Int {
            guard let v = b[key] else { return fallback }
            guard let d = v.doubleValue, d == d.rounded(.down), d >= Double(range.lowerBound), d <= Double(range.upperBound) else {
                throw refuse(400, "\(key) must be a whole number \(range.lowerBound)..\(range.upperBound)")
            }
            return Int(d)
        }
        func flag(_ key: String, _ fallback: Bool) throws -> Bool {
            guard let v = b[key] else { return fallback }
            guard let f = v.boolValue else { throw refuse(400, "\(key) must be true or false") }
            return f
        }
        func positive(_ key: String) throws -> Int64? {
            guard let v = b[key] else { return nil }
            guard let d = v.doubleValue, d >= 1, d < 9e18, d == d.rounded(.down) else { throw refuse(400, "\(key) must be a positive whole number or null") }
            return Int64(d)
        }
        let fps = try whole("fps", 1...120, 30)
        var bitrate = Self.defaultBitrate
        if let v = b["bitrate"] {
            guard let d = v.doubleValue, d >= 1e6, d <= 1e9 else { throw refuse(400, "bitrate must be 1000000..1000000000") }
            bitrate = Int(d)
        }
        let mode: String? = b["bitrate_mode"] == nil ? FilmFiles.vbr : b["bitrate_mode"]?.stringValue
        guard let mode, mode == FilmFiles.vbr || mode == FilmFiles.cq else { throw refuse(400, "bitrate_mode must be vbr or cq") }
        let exposure = try positive("exposure_ns")
        if let exposure, exposure > 1_000_000_000 / Int64(fps) { throw refuse(400, "an exposure of \(exposure) ns does not fit a frame at \(fps) fps") }
        let iso = try positive("iso")
        if let iso, iso > Int64(Int32.max) { throw refuse(400, "iso must be a positive whole number or null") }
        let codec = b["codec"]?.stringValue
        if b["codec"] != nil, codec != "hevc", codec != "avc" { throw refuse(400, "codec must be hevc, avc or null") }
        // Android's encoder keys: checked as there, and without a meaning here
        if let v = b["encoder_keys"] {
            guard let keys = v.objectValue else { throw refuse(400, "encoder_keys must be an object or null") }
            for k in keys.keys {
                guard let value = keys[k], !value.isNull else { continue }
                guard let d = value.doubleValue, d == d.rounded(.down), d >= Double(Int32.min), d <= Double(Int32.max) else {
                    throw refuse(400, "encoder_keys.\(k) must be a whole number or null")
                }
            }
        }
        var film = StreamFilm()
        film.fps = fps
        film.bitrate = bitrate
        film.bitrateMode = mode
        film.maxLongSide = try whole("max_long_side", 160...4096, 1920)
        film.keyFrameS = try whole("key_frame_s", 1...60, 1)
        film.imuHz = try whole("imu_hz", 0...1000, hasImu ? Self.defaultImuHz : 0)
        film.lowLatency = try flag("low_latency", true)
        film.exposureNs = exposure
        film.iso = iso.map { Int($0) }
        film.results = try flag("results", true)
        film.calibration = try flag("calibration", false)
        film.codec = codec
        return film
    }

    // MARK: Close

    /// `POST /stream/close`: what waits goes, then `END`; answered once the
    /// stream is closed. Idempotent.
    func close(_ body: JSON) throws -> JSON {
        ops.lock()
        defer { ops.unlock() }
        var want: String?
        if let v = body["stream_id"] {
            guard let s = v.stringValue else { throw refuse(400, "stream_id must be a string") }
            want = s
        }
        guard let s = current.value else {
            if let l = last.value, want == nil || want == l.id { return l.answer }
            var o = JSON.obj(["state": Self.closedState])
            o.put("stream_id", nil)
            return o
        }
        if let want, want != s.id { throw refuse(409, "stream \(want) is not the one open (\(s.id))") }
        return try s.end(Self.closeReason)
    }

    /// Closes the open stream, as the node stops.
    func shutdown(_ reason: String = "the node was stopped") {
        ops.lock()
        defer { ops.unlock() }
        _ = try? current.value?.end(reason)
    }

    /// The phone's addresses are `next` now, the first one leading. A stream
    /// opened on one that is gone ends, and the PC opens one on another. With
    /// several interfaces the PC may have come by one that is still there: its
    /// connection tells then, and a broken one ends by itself. Waits for the
    /// stream to close.
    func addressChanged(_ next: [String]) {
        address.value = next.first
        several.value = next.count > 1
        ops.lock()
        defer { ops.unlock() }
        guard let s = current.value, let at = s.listensOn, !next.contains(at) else { return }
        if s.severalAddresses, s.connectedNow { return }
        _ = try? s.end(Self.addressChangedReason)
    }

    // MARK: One stream

    private final class LiveStream: StreamListener, @unchecked Sendable {
        let id: String
        let film: StreamFilm
        private(set) var listensOn: String?
        private(set) var severalAddresses = false
        private(set) var answer = JSON.null
        private weak var owner: HostedStreamer?
        private let camera: any HostedCamera
        private let screen: StreamScreen
        private let appVersion: String
        private let imu: MotionCursor?
        private let uplink: StreamUplink
        private var spec: StreamVideoSpec?
        private var hosted: HostedStream?
        private let feedFailure = Locked<String?>(nil)
        /// One change of the feed at a time.
        private let feedLock = NSLock()
        private let over = Locked(false)
        private let done = Latch()
        private let report = Locked<JSON?>(nil)

        init(owner: HostedStreamer, id: String, film: StreamFilm, imu: MotionCursor?) {
            self.owner = owner
            self.id = id
            self.film = film
            self.imu = imu
            camera = owner.camera
            screen = owner.screen
            appVersion = owner.appVersion
            uplink = StreamUplink(fps: film.fps, imu: imu)
        }

        var connectedNow: Bool { uplink.session?.connected == true }

        /// Sets the stream up; on failure nothing of it is left running.
        func start(_ server: TCPListener) throws {
            guard let owner else { return }
            listensOn = owner.address.value
            severalAddresses = owner.several.value
            spec = try camera.stream.open(film, sink: uplink)
            imu?.listen(hz: film.imuHz)
            let results = film.results, calibration = film.calibration
            let accepts = StreamProtocol.phoneAccepts.filter {
                (results || ($0 != StreamProtocol.result && $0 != StreamProtocol.cloud)) && (calibration || $0 != StreamProtocol.calibration)
            }
            uplink.imuAnnounced.value = imu != nil
            screen.begin()
            let session = uplink.open(streamId: id, hello: { [weak self] in self?.hello(accepts) ?? "{}" }, listener: self, timing: owner.timing)
            let stream = HostedStream(session: session, listener: server)
            hosted = stream
            var a = JSON.obj(["stream_id": id, "port": server.port, "state": "listening"])
            a.put("video", videoJson())
            a.put("clocks", clocksJson())
            a.put("camera", cameraJson())
            a.put("imu", imuJson())
            answer = a
            stream.start()
        }

        /// Made for each connection: from the second one the encoder has given
        /// its colour.
        private func hello(_ accepts: [Int]) -> String {
            var extra = JSON.object(JSONObject())
            extra.put("device", CaptureFiles.device(appVersion: appVersion))
            extra.put("video", videoJson())
            extra.put("clocks", clocksJson())
            extra.put("camera", cameraJson())
            extra.put("imu", imuJson())
            extra.put("engine_camera", spec?.engineCamera)
            extra.put("calibration", HostedCalibration.files())
            return StreamProtocol.phoneHello(streamId: id, accepts: accepts, extra: extra)
        }

        private func videoJson() -> JSON {
            JSON.obj(["encoder": spec?.film.encoder, "prepend_header_requested": true, "low_latency": spec?.lowLatency])
        }

        private func clocksJson() -> JSON {
            JSON.obj(["timestamp_source": HostClock.timestampSource, "video_timebase": HostClock.videoTimebase, "boot_minus_mono_ns": 0])
        }

        /// The camera block with the capture's additions; `chunk_s` null: the
        /// host cuts the chunks.
        private func cameraJson() -> JSON {
            guard let spec else { return .null }
            var c = CaptureFiles.camera(spec.film, intrinsics: camera.calibration(), autoExposure: false, focusLocked: true,
                                        videoColor: camera.stream.color())
            c.put("chunk_s", nil)
            return c
        }

        /// The IMU files' header without `chunk` and `dropped`.
        private func imuJson() -> JSON? {
            imu.map { ImuFiles.header(chunk: nil, requestedHz: film.imuHz, sensors: $0.sensors, dropped: nil) }
        }

        // MARK: The session's listener

        func connected(_ host: StreamHello) { feedAsConnected() }
        func lost(_ why: String) { feedAsConnected() }

        /// The camera feeds the encoder exactly while a host is connected, as
        /// the session has it when this runs; the last change is right.
        private func feedAsConnected() {
            feedLock.lock()
            defer { feedLock.unlock() }
            let on = uplink.session?.connected == true && !over.value
            screen.setConnected(on)
            do {
                try camera.stream.feed(on)
                if on { feedFailure.value = nil }
            } catch {
                if on { feedFailure.value = "the camera does not feed the encoder: \(error)" }
            }
        }

        func keyFrame() { camera.stream.keyFrame() }

        func message(_ m: StreamMessage) {
            switch m {
            case .result(let ts, let header, let floats): screen.result(tsNs: ts, headerLen: header, floats: floats)
            case .cloud(_, let xyz, let levels): screen.cloud(xyz: xyz, levels: levels)
            case .json(let type, let text):
                switch type {
                case StreamProtocol.stillRequest: still(text)
                case StreamProtocol.calibration: calibration(text)
                case StreamProtocol.messages: screen.messages(text)
                case StreamProtocol.hostStatus: screen.hostStatus(text)
                default: break
                }
            default: break
            }
        }

        func status(_ counters: JSON) -> JSON {
            var device = camera.device()
            device.remove("storage_free_bytes")
            var s = uplink.status(counters, latencyMs: screen.latencyMs(), encoderFailure: feedFailure.value ?? camera.stream.failure, device: device)
            if let color = camera.stream.color() { s.put("video_color", color) }
            return s
        }

        func closed(_ why: String) {
            let first = over.with { o -> Bool in
                defer { o = true }
                return !o
            }
            guard first else { return }
            uplink.stop()
            screen.end()
            feedLock.lock()
            try? camera.stream.feed(false)
            feedLock.unlock()
            camera.stream.close()
            imu?.stop()
            // no host takes them now
            uplink.forgetStills()
            var o = uplink.session.map { status($0.counters()) } ?? JSON.object(JSONObject())
            o.put("stream_id", id)
            o.put("state", HostedStreamer.closedState)
            o.put("reason", why)
            report.value = o
            owner?.last.value = (id, o)
            owner?.current.with { c in
                if c === self { c = nil }
            }
            done.fire()
        }

        /// Ends the stream and waits for it to be closed: the close's answer.
        func end(_ reason: String) throws -> JSON {
            hosted?.close(reason)
            done.wait(ms: HostedStreamer.closeWaitMs)
            // not "closed" while it is not: the host asks again
            guard let o = report.value else { throw HostedStatusError(status: 503, description: "stream \(id) is still closing; ask again") }
            return o
        }

        // MARK: Stills and calibration

        private func still(_ text: String) {
            guard let request = (try? JSON.parse(text))?["id"]?.stringValue else { return }
            let uplink = self.uplink
            if over.value {
                uplink.still(tsNs: nil, .still(json: StillRecord.failed(id: request, "the stream is closing").json.text, jpeg: Data()))
                return
            }
            let answered = Locked(false)
            let camera = self.camera
            camera.stream.still { result in
                let first = answered.with { a -> Bool in
                    defer { a = true }
                    return !a
                }
                guard first else { return }
                switch result {
                case .success(let photo):
                    let record = StillRecord.of(id: request, photo, calibration: camera.calibration())
                    uplink.still(tsNs: photo.timestampNs, .still(json: record.json.text, jpeg: photo.jpeg))
                case .failure(let e):
                    uplink.still(tsNs: nil, .still(json: StillRecord.failed(id: request, e.description).json.text, jpeg: Data()))
                }
            }
        }

        /// A calibration the host's engine saved (an object) or deleted
        /// (`null`), kept only when the open asked for it.
        private func calibration(_ text: String) {
            guard film.calibration, text.utf8.count <= StreamProtocol.maxCalibrationLength,
                  let o = try? JSON.parse(text), let name = o["name"]?.stringValue,
                  CaptureFiles.calibrationFiles.contains(name), let content = o.objectValue?["content"] else { return }
            if content.isNull {
                HostedCalibration.keep(name, nil)
            } else if content.objectValue != nil {
                HostedCalibration.keep(name, content)
            }
        }
    }
}
