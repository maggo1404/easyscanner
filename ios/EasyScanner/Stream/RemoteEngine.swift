import Foundation

/// Phone-led (docs/STREAM.md, "Phone-led"): the scan screen's engine runs on a
/// PC, and the screen drives it as it drives its own. Its configuration goes
/// as `CONFIG`, at once and again at every connection; each command as a
/// `COMMAND` whose `COMMAND_ANSWER` reaches the command's `done`; the host's
/// results, messages and still requests reach the listener as the phone's own
/// engine's do. What the camera gives comes in as a `StreamVideoSink` and goes
/// on through the stream's `StreamUplink`.
///
/// The events of a host's result are not acted on (a newer result may replace
/// one waiting to be sent). The guided flow's events are made here from what is
/// never dropped and go out with the next result: the saved calibrations from
/// `CALIBRATION`, the verified one from the calibration state.
final class RemoteEngine: ScanEngine, StreamListener, StreamVideoSink, @unchecked Sendable {
    /// What the phone reads with its engine on a PC: everything but `CLOUD`,
    /// whose dots the results carry.
    static let accepts = StreamProtocol.phoneAccepts.filter { $0 != StreamProtocol.cloud }
    /// The `END` reason when the screen stops the stream.
    static let endReason = "stop"
    /// A still the camera says nothing more about fails after this plus twice its exposure.
    static let stillWaitDefaultMs: Int64 = 10_000

    /// The connection to the PC, for the screen.
    enum Link {
        case connecting
        /// A host is in; `engine` is its HELLO's `engine`, nil when it runs none.
        case connected(engine: JSON?)
        case lost(String)
        /// The stream is over: given up, ended by the host, or stopped here.
        case closed(String)
    }

    /// The encoder's side of the stream, as the scan camera films it.
    struct Video {
        var fps: Int
        var keyFrame: () -> Void
        /// Why the video broke off for good; nil while it goes on.
        var failure: () -> String?
        /// The exposure the stills are taken with now, ns; 0 on auto exposure.
        var exposureNs: () -> Int64 = { 0 }
        /// The app's calibration of the camera now.
        var calibration: () -> JSON? = { nil }
    }

    /// A still request the camera has not answered.
    private struct Asked {
        let id: String
        let untilNs: Int64
        let waitMs: Int64
    }

    private weak var listener: (any ScanEngineListener)?
    private let motion: MotionCursor?
    private let keep: (String, JSON?) -> Void
    private let device: () -> JSON
    private let stillWaitMs: Int64

    private let linkBox = Locked(Link.connecting)
    private let statusBox = Locked<JSON?>(nil)
    private let headerBox = Locked<Int?>(nil)
    private let latestBox = Locked<FrameResult?>(nil)
    /// Called on the main thread when `link` or `hostStatus` changes.
    var onChange: (() -> Void)?
    /// Called on the main thread when a connection's host is not the last
    /// one's: its engine is new and knows nothing of the screen's scan.
    var onNewHost: (() -> Void)?

    private let sessionBox = Locked<StreamSession?>(nil)
    private let videoBox = Locked<Video?>(nil)
    private let uplinkBox = Locked<StreamUplink?>(nil)
    /// The newest configuration; one at a time reaches the stream.
    private var config: String?
    private let configLock = NSLock()
    private let released = Locked(false)
    private let videoFailed = Locked(false)
    /// The last connection's host; the connecting thread's.
    private var hostInstance: String?

    private let commandLock = NSLock()
    private var nextSeq: Int64 = 0
    private var answers: [Int64: (String) -> Void] = [:]

    private let resultLock = NSLock()
    private var events = 0
    private var calibState = Float.nan
    private let latency = LatencyWindow()
    private let asked = Locked<(waiting: [String: Asked], next: Int)>(([:], 0))

    /// - Parameters:
    ///   - motion: the stream's own cursor on the sensors.
    ///   - keep: keeps a calibration the host's engine saved or deleted (nil).
    ///   - device: `STATUS`'s `device`: battery and thermal.
    init(listener: any ScanEngineListener,
         motion: MotionCursor? = nil,
         keep: @escaping (String, JSON?) -> Void = { _, _ in },
         device: @escaping () -> JSON = { JSON.object(JSONObject()) },
         stillWaitMs: Int64 = RemoteEngine.stillWaitDefaultMs) {
        self.listener = listener
        self.motion = motion
        self.keep = keep
        self.device = device
        self.stillWaitMs = stillWaitMs
    }

    var link: Link { linkBox.value }
    var hostStatus: JSON? { statusBox.value }
    /// The header length of the host's last result: another than `H.count` is another engine version.
    var hostHeader: Int? { headerBox.value }
    var latest: FrameResult? { latestBox.value }

    /// The stream opens: `hello` makes the phone's HELLO for each connection.
    /// Returns the stream for a transport to connect (`StreamClient`).
    func open(streamId: String, hello: @escaping () -> String, video: Video, timing: StreamTiming = StreamTiming()) -> StreamSession {
        precondition(sessionBox.value == nil, "the stream is open already")
        videoBox.value = video
        let u = StreamUplink(fps: video.fps, imu: motion)
        // IMU goes only to a host whose HELLO from the phone told it of the sensors
        u.imuAnnounced.value = false
        uplinkBox.value = u
        let s = u.open(streamId: streamId, hello: { [weak u] in
            let text = hello()
            u?.imuAnnounced.value = (try? JSON.parse(text))?["imu"]?.objectValue != nil
            return text
        }, listener: self, timing: timing) { [weak self] in
            self?.videoBroke()
            self?.expireAsked()
        }
        configLock.lock()
        sessionBox.value = s
        if let config { s.configure(config) }
        configLock.unlock()
        if released.value { s.end(Self.endReason) }
        return s
    }

    /// The stream could not be set up, or cannot go on: closed for the screen
    /// with `why`, an open one given up.
    func cannotOpen(_ why: String) {
        if let s = sessionBox.value { s.abandon(why) } else { closed(why) }
    }

    // MARK: The screen's engine

    func configure(_ json: String) {
        configLock.lock()
        defer { configLock.unlock() }
        config = json
        sessionBox.value?.configure(json)
    }

    func command(_ cmd: Cmd, _ arg: String?, _ done: @escaping (String) -> Void) {
        guard let refusal = send(cmd, arg, done) else { return }
        DispatchQueue.main.async { done(refusal) }
    }

    /// Nil when the command is on its way.
    private func send(_ cmd: Cmd, _ arg: String?, _ done: @escaping (String) -> Void) -> String? {
        commandLock.lock()
        defer { commandLock.unlock() }
        guard let s = sessionBox.value, s.connected else { return "refused: no connection to the PC" }
        let seq = nextSeq
        answers[seq] = done
        var o = JSON.obj(["seq": seq, "code": cmd.rawValue])
        o.put("arg", arg)
        if s.send(.json(type: StreamProtocol.command, text: o.text)) {
            nextSeq += 1
            return nil
        }
        answers[seq] = nil
        // the connection may have gone since it was looked at
        if s.host?.mayReceive(StreamProtocol.command) == false { return "refused: the PC takes no commands (it runs no engine)" }
        return "refused: no connection to the PC"
    }

    /// Ends the stream (`END`), off the caller's thread.
    func release(_ released: @escaping () -> Void) {
        self.released.value = true
        startThread("remote-release") { [self] in
            if let s = sessionBox.value { s.end(Self.endReason) } else { closed("the screen closed") }
            DispatchQueue.main.async { released() }
        }
    }

    /// The overlay drew `r`: how old it was goes into `STATUS`.
    func drawn(_ r: FrameResult) { latency.drawn(tsNs: r.timestampNs, nowNs: HostClock.ns()) }

    /// How old the drawn results were, the median over the last second.
    func latencyMs() -> Double? { latency.median() }

    /// A still the screen took for the request its tag names; it goes after the
    /// `FRAME` of its exposure. One whose request is no longer waiting goes nowhere.
    func still(_ s: StillPhoto) {
        guard let tag = s.tag, let request = asked.with({ $0.waiting.removeValue(forKey: tag) }) else { return }
        let record = StillRecord.of(id: request.id, s, calibration: videoBox.value?.calibration())
        uplinkBox.value?.still(tsNs: s.timestampNs, .still(json: record.json.text, jpeg: s.jpeg))
    }

    /// The still for the request `tag` names failed: answered with why.
    func stillFailed(tag: String?, _ why: String) {
        guard let tag, let request = asked.with({ $0.waiting.removeValue(forKey: tag) }) else { return }
        failStill(request.id, why)
    }

    private func failStill(_ id: String, _ why: String) {
        sessionBox.value?.send(.still(json: StillRecord.failed(id: id, why).json.text, jpeg: Data()))
    }

    // MARK: The stream's listener

    func connected(_ host: StreamHello) {
        let instance = "\(host.body["clock"]?["boot"]?.text ?? "null")/\(host.body["capture_id"]?.text ?? "null")"
        let before = hostInstance
        hostInstance = instance
        if let before, before != instance {
            DispatchQueue.main.async { [weak self] in self?.onNewHost?() }
        }
        changed(.connected(engine: host.body["engine"]))
    }

    func keyFrame() { videoBox.value?.keyFrame() }

    func message(_ m: StreamMessage) {
        switch m {
        case .result(let ts, let header, let floats):
            drawResult(tsNs: ts, headerLen: header, floats: floats)
        case .json(let type, let text):
            switch type {
            case StreamProtocol.commandAnswer: answered(text)
            case StreamProtocol.messages: messages(text)
            case StreamProtocol.stillRequest: stillAsked(text)
            case StreamProtocol.calibration: calibration(text)
            case StreamProtocol.hostStatus:
                guard let o = try? JSON.parse(text) else { return }
                statusBox.value = o
                notifyChange()
            default: break
            }
        default: break
        }
    }

    func lost(_ why: String) {
        forget("refused: the connection to the PC was lost (\(why))")
        changed(.lost(why))
    }

    func closed(_ why: String) {
        uplinkBox.value?.stop()
        forget("refused: the stream to the PC is over (\(why))")
        changed(.closed(why))
    }

    func status(_ counters: JSON) -> JSON {
        guard let u = uplinkBox.value else { return counters }
        return u.status(counters, latencyMs: latencyMs(), encoderFailure: videoBox.value?.failure(), device: device())
    }

    // MARK: The encoder's side

    func output(ptsUs: Int64, key: Bool, accessUnit: Data) { uplinkBox.value?.output(ptsUs: ptsUs, key: key, accessUnit: accessUnit) }
    func codecConfig(_ data: Data) { uplinkBox.value?.codecConfig(data) }
    func result(_ frame: FilmFrame) { uplinkBox.value?.result(frame) }

    // MARK: What the host sends

    private func drawResult(tsNs: Int64, headerLen: Int, floats: [Float]) {
        guard let parsed = StreamResults.frame(tsNs: tsNs, headerLen: headerLen, floats: floats) else { return }
        resultLock.lock()
        headerBox.value = headerLen
        var data = parsed.data
        let state = data[H.calibState]
        if state == Float(CalibState.verified.rawValue), calibState != state { events |= EngineEvents.intrinsicsVerified.rawValue }
        calibState = state
        data[H.events] = Float(events)
        events = 0
        let out = FrameResult(data: data, timestampNs: tsNs, procMs: 0)
        latestBox.value = out
        resultLock.unlock()
        listener?.engineResult(out)
    }

    private func answered(_ text: String) {
        guard let o = try? JSON.parse(text), let seq = o["seq"]?.intValue else { return }
        commandLock.lock()
        let done = answers.removeValue(forKey: seq)
        commandLock.unlock()
        guard let done else { return }
        let answer = o.string("answer")
        DispatchQueue.main.async { done(answer) }
    }

    private func stillAsked(_ text: String) {
        guard let id = (try? JSON.parse(text))?["id"]?.stringValue else { return }
        let exposureNs = videoBox.value?.exposureNs() ?? 0
        let waitMs = stillWaitMs + 2 * max(exposureNs, 0) / 1_000_000
        let tag = asked.with { a -> String in
            let tag = "s\(a.next)"
            a.next += 1
            a.waiting[tag] = Asked(id: id, untilNs: HostClock.ns() + waitMs * 1_000_000, waitMs: waitMs)
            return tag
        }
        listener?.stillAsked(tag: tag)
    }

    private func messages(_ text: String) {
        guard text.utf8.count <= StreamProtocol.maxMessagesLength, let o = try? JSON.parse(text) else { return }
        DispatchQueue.main.async { [weak self] in self?.listener?.engineMessages(o) }
    }

    /// A calibration the host's engine saved or deleted: kept, and the guided
    /// flow's event for it goes with the next result.
    private func calibration(_ text: String) {
        guard text.utf8.count <= StreamProtocol.maxCalibrationLength, let o = try? JSON.parse(text),
              let name = o["name"]?.stringValue, CaptureFiles.calibrationFiles.contains(name),
              let content = o.objectValue?["content"], content.isNull || content.objectValue != nil else { return }
        keep(name, content.isNull ? nil : content)
        if content.isNull { return }
        let event: EngineEvents
        switch name {
        case "live_intrinsics.json": event = .intrinsicsSaved
        case "laser_plane.json": event = .planeSaved
        default: event = .imuCalibSaved
        }
        resultLock.lock()
        events |= event.rawValue
        resultLock.unlock()
    }

    // MARK: Each tick

    /// The video broke off for good: the PC would get nothing more, so the
    /// stream ends with why.
    private func videoBroke() {
        guard let why = videoBox.value?.failure(), let s = sessionBox.value else { return }
        let first = videoFailed.with { f -> Bool in
            defer { f = true }
            return !f
        }
        guard first else { return }
        startThread("remote-video-end") { s.end("the video to the PC broke off: \(why)") }
    }

    /// A still the camera says nothing more about fails.
    private func expireAsked() {
        let now = HostClock.ns()
        let late = asked.with { a -> [Asked] in
            let late = a.waiting.filter { now >= $0.value.untilNs }
            for key in late.keys { a.waiting[key] = nil }
            return Array(late.values)
        }
        for a in late { failStill(a.id, "the camera delivered no photograph within \(a.waitMs) ms") }
    }

    // MARK: The connection's end

    /// The waiting commands get `why`; the host's still requests are answered
    /// `connection lost`, and no still waits on the stream any more.
    private func forget(_ why: String) {
        commandLock.lock()
        let waiting = Array(answers.values)
        answers.removeAll()
        commandLock.unlock()
        for done in waiting { DispatchQueue.main.async { done(why) } }
        let dropped = asked.with { a -> [Asked] in
            let all = Array(a.waiting.values)
            a.waiting.removeAll()
            return all
        }
        for a in dropped { failStill(a.id, "connection lost") }
        uplinkBox.value?.forgetStills()
    }

    private func changed(_ l: Link) {
        linkBox.value = l
        notifyChange()
    }

    private func notifyChange() {
        DispatchQueue.main.async { [weak self] in self?.onChange?() }
    }
}
