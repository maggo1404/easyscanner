import Foundation

/// The encoder's output and the camera's records arrive on their own; this
/// joins them by time and hands each frame on with its record, in order. A
/// frame without a record waits 100 ms at most.
final class StreamPairing: @unchecked Sendable {
    private struct Waiting {
        let ptsUs: Int64
        let flags: Int32
        let bytes: Data
        let sinceNs: Int64
    }

    private let send: (_ ptsUs: Int64, _ flags: Int32, _ record: String, _ accessUnit: Data) -> Void
    private let toleranceNs: Int64
    private let lock = NSLock()
    private var results = FrameRecords()
    private var arrived: [Int64: Int64] = [:]
    private var waiting: [Waiting] = []
    private var lastSent = Int64.min

    private static let waitNs: Int64 = 100_000_000
    private static let maxWaiting = 32
    private static let keepNs: Int64 = 2_000_000_000

    init(fps: Int, send: @escaping (_ ptsUs: Int64, _ flags: Int32, _ record: String, _ accessUnit: Data) -> Void) {
        toleranceNs = 250_000_000 / Int64(max(1, fps))
        self.send = send
    }

    /// The time of the newest frame that went out.
    var lastSentNs: Int64 { lock.withLock { lastSent } }

    func output(ptsUs: Int64, flags: Int32, accessUnit: Data, nowNs: Int64) {
        lock.withLock {
            waiting.append(Waiting(ptsUs: ptsUs, flags: flags, bytes: accessUnit, sinceNs: nowNs))
            while waiting.count > Self.maxWaiting { emit(waiting.removeFirst(), nowNs) }
            drain(nowNs)
        }
    }

    func result(_ f: FilmFrame, nowNs: Int64) {
        lock.withLock {
            results.add(f.tsNs, f)
            arrived[f.tsNs] = nowNs
            drain(nowNs)
            forget(before: results.newest - Self.keepNs)
        }
    }

    func expire(nowNs: Int64) { lock.withLock { drain(nowNs) } }

    private func drain(_ now: Int64) {
        while let w = waiting.first {
            if results.nearest(w.ptsUs * 1000, within: toleranceNs) == nil {
                let past = results.newest != .min && results.newest > w.ptsUs * 1000 + toleranceNs
                if !past, now - w.sinceNs < Self.waitNs { return }
            }
            emit(waiting.removeFirst(), now)
        }
    }

    private func emit(_ w: Waiting, _ now: Int64) {
        let found = results.nearest(w.ptsUs * 1000, within: toleranceNs)
        let f = found ?? FilmFrame(tsNs: w.ptsUs * 1000)
        let record = StreamProtocol.phoneTimes(f.json.text, resultNs: found.flatMap { arrived[$0.tsNs] }, encodedNs: w.sinceNs, queuedNs: now)
        forget(before: f.tsNs + 1)
        lastSent = f.tsNs
        send(w.ptsUs, w.flags, record, w.bytes)
    }

    private func forget(before ts: Int64) {
        results.forget(before: ts)
        arrived = arrived.filter { $0.key >= ts }
    }
}

/// Where the encoder and the camera put a live video.
protocol StreamVideoSink: AnyObject {
    func output(ptsUs: Int64, key: Bool, accessUnit: Data)
    func codecConfig(_ data: Data)
    func result(_ frame: FilmFrame)
}

/// The phone's sending side of a stream, the same for the hosted mode and for
/// the phone-led PC engine: video with its records, stills after the frame
/// they belong to, the IMU.
final class StreamUplink: StreamVideoSink, @unchecked Sendable {
    private struct WaitingStill {
        let tsNs: Int64
        let still: StreamMessage
        let sinceNs: Int64
    }

    private let imu: MotionCursor?
    private let stills = Locked<[WaitingStill]>([])
    private var pairing: StreamPairing!
    private var ticker: Ticker?
    private let config = Locked<Data?>(nil)
    private let opened = Locked<StreamSession?>(nil)
    /// Whether the HELLO that the host got names the IMU.
    let imuAnnounced = Locked(true)

    private static let tickMs = 20
    private static let stillWaitNs: Int64 = 1_000_000_000

    init(fps: Int, imu: MotionCursor?) {
        self.imu = imu
        pairing = StreamPairing(fps: fps) { [weak self] pts, flags, record, au in
            self?.session?.frame(ptsUs: pts, flags: flags, record: record, accessUnit: au)
        }
    }

    var session: StreamSession? { opened.value }

    func open(streamId: String, hello: @escaping () -> String, listener: any StreamListener, timing: StreamTiming, each: @escaping () -> Void = {}) -> StreamSession {
        let s = StreamSession(streamId: streamId, hello: hello, listener: listener, timing: timing)
        opened.value = s
        ticker = Ticker(ms: Self.tickMs, name: "stream-tick") { [weak self] in
            each()
            self?.tick()
        }
        return s
    }

    func stop() { ticker?.stop() }

    func output(ptsUs: Int64, key: Bool, accessUnit: Data) {
        guard session?.connected == true else { return }
        pairing.output(ptsUs: ptsUs, flags: key ? StreamProtocol.flagKey : 0, accessUnit: accessUnit, nowNs: HostClock.ns())
        releaseStills()
    }

    func codecConfig(_ data: Data) {
        let new = config.with { c -> Bool in
            defer { c = data }
            return c != data
        }
        if new { session?.codecConfig(data) }
    }

    func result(_ frame: FilmFrame) { pairing.result(frame, nowNs: HostClock.ns()) }

    func still(tsNs: Int64?, _ m: StreamMessage) {
        if let tsNs, pairing.lastSentNs < tsNs {
            stills.with { $0.append(WaitingStill(tsNs: tsNs, still: m, sinceNs: HostClock.ns())) }
        } else {
            session?.send(m)
        }
    }

    private func releaseStills() {
        let now = HostClock.ns(), sent = pairing.lastSentNs, connected = session?.connected == true
        let ready = stills.with { all -> [WaitingStill] in
            guard !all.isEmpty else { return [] }
            let go = { (w: WaitingStill) in sent >= w.tsNs || now - w.sinceNs >= Self.stillWaitNs || !connected }
            let out = all.filter(go)
            all.removeAll(where: go)
            return out
        }
        for w in ready { session?.send(w.still) }
    }

    func forgetStills() {
        let all = stills.with { s -> [WaitingStill] in
            defer { s = [] }
            return s
        }
        for w in all { session?.send(w.still) }
    }

    private func tick() {
        pairing.expire(nowNs: HostClock.ns())
        releaseStills()
        guard let imu else { return }
        var t: [Int64] = [], k: [Int32] = [], v: [Float] = []
        for b in imu.drain() {
            t += b.ts
            k += [Int32](repeating: Int32(b.kind), count: b.ts.count)
            v += b.xyz
        }
        if !t.isEmpty, imuAnnounced.value { session?.send(.imu(tNs: t, kind: k, xyz: v)) }
    }

    func status(_ counters: JSON, latencyMs: Double?, encoderFailure: String?, device: JSON) -> JSON {
        var s = counters
        s.put("imu_dropped", imu?.dropped ?? 0)
        s.put("prepend_header_seen", true)
        s.put("boot_minus_mono_ns", 0)
        s.put("result_latency_ms", latencyMs)
        s.put("encoder_failure", encoderFailure)
        s.put("device", device)
        return s
    }
}
