import Foundation

struct StreamTiming {
    var helloWaitMs = 2000
    var silentMs = 5000
    var takeoverMs: Int64 = 2000
    var giveUpMs: Int64 = 60_000
    var reconnectMs: Int64 = 1000
    var closeWaitMs: Int64 = 2000
    var connectTimeoutMs = 2000
    var pingBurst = 20
    var pingBurstMs = 25
    var pingPeriodMs: Int64 = 100
    var pongWaitMs: Int64 = 1000
    var statusPeriodMs: Int64 = 1000
    var maxQueuedVideoUs = StreamQueue.maxQueuedVideoUs
}

/// Called on the stream's own threads.
protocol StreamListener: AnyObject {
    func connected(_ host: StreamHello)
    /// The encoder is to make a key frame.
    func keyFrame()
    func message(_ m: StreamMessage)
    func lost(_ why: String)
    func closed(_ why: String)
    /// Completes the once-a-second STATUS.
    func status(_ counters: JSON) -> JSON
}

/// One stream over one connection after another: the handshake, the clock's
/// pings, the queue and the END. Who opens the connection is not its business
/// (`HostedStream` waits for one, `StreamClient` dials).
final class StreamSession: @unchecked Sendable {
    let streamId: String
    let timing: StreamTiming
    let queue: StreamQueue
    private let hello: () -> String
    private weak var listener: (any StreamListener)?

    private let lock = NSRecursiveLock()
    private var current: Conn?
    private var closing = false
    private var config: Data?
    private var engineConfig: String?
    private var closeHooks: [() -> Void] = []
    private var why: String?
    private var count = 0

    private let closedLatch = Latch()
    private let writerDone = Latch()
    private let pending = Locked<[UInt32: Int64]>([:])
    private let stillsAsked = Locked<Set<String>>([])
    private let resultTimes = Locked<[Int64]>([])
    private let shaking = Locked<[ObjectIdentifier: Conn]>([:])
    private var pingSeq: UInt32 = 0
    private var beat: Ticker?

    private static let maxStillRequests = 4

    init(streamId: String, hello: @escaping () -> String, listener: any StreamListener, timing: StreamTiming = StreamTiming()) {
        self.streamId = streamId
        self.hello = hello
        self.listener = listener
        self.timing = timing
        queue = StreamQueue(maxVideoUs: timing.maxQueuedVideoUs)
        startThread("stream-write") { [self] in write() }
        beat = Ticker(ms: timing.pingBurstMs, name: "stream-beat") { [weak self] in self?.tick() }
    }

    private func locked<R>(_ body: () throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private var active: Conn? { locked { current.flatMap { $0.active && !$0.over ? $0 : nil } } }

    var connected: Bool { active != nil }
    var host: StreamHello? { active?.host }
    var isClosed: Bool { locked { why != nil } }
    var closedWhy: String? { locked { why } }
    var connections: Int { locked { count } }
    func awaitClosed(ms: Int64) -> Bool { closedLatch.wait(ms: ms) }

    func onClose(_ hook: @escaping () -> Void) { locked { closeHooks.append(hook) } }

    // MARK: Sending

    func frame(ptsUs: Int64, flags: Int32, record: String, accessUnit: Data) {
        guard connected else { return }
        guard let m = StreamProtocol.frame(ptsUs: ptsUs, flags: flags, record: record, accessUnit: accessUnit) else {
            if queue.lost() { listener?.keyFrame() }
            return
        }
        if queue.video(ptsUs: ptsUs, key: flags & StreamProtocol.flagKey != 0, m) { listener?.keyFrame() }
    }

    func codecConfig(_ data: Data) {
        guard let m = StreamProtocol.encode(.codecConfig(data)) else { return }
        locked {
            config = m
            if active != nil { queue.other(m) }
        }
    }

    /// The engine's configuration: sent now and at each new connection.
    func configure(_ json: String) {
        locked {
            engineConfig = json
            if active?.host?.mayReceive(StreamProtocol.config) == true { queue.other(StreamProtocol.json(StreamProtocol.config, json)) }
        }
    }

    /// Queues an IMU, STATUS, STILL or COMMAND message. False when no host is
    /// connected or it does not take this kind.
    @discardableResult
    func send(_ m: StreamMessage) -> Bool {
        if case .still(let text, _) = m, let id = (try? JSON.parse(text))?.string("id") {
            stillsAsked.with { _ = $0.remove(id) }
        }
        guard let h = host, h.mayReceive(m.type), let bytes = StreamProtocol.encode(m) else { return false }
        queue.other(bytes)
        return true
    }

    func counters() -> JSON {
        let n = queue.counts
        return .obj([
            "frames_encoded": n.framesEncoded, "frames_sent": n.framesSent, "frames_dropped": n.framesDropped,
            "key_frames_asked": n.keyFramesAsked, "queue_ms": queue.queueMs, "bytes_sent": n.bytesSent,
            "stills_sent": n.stillsSent, "results": resultsLastSecond(),
        ])
    }

    /// Ends the stream in order: what waits is sent, then END.
    func end(_ reason: String = "") { finish(reason: reason, why: reason, sendEnd: true) }
    func abandon(_ why: String) { finish(reason: why, why: why, sendEnd: false) }

    // MARK: One connection

    private final class Conn: @unchecked Sendable {
        let socket: TCPSocket
        var host: StreamHello?
        var active = false
        var began = false
        var over = false
        var epoch: Int64 = -1
        let heardNs = Locked(HostClock.ns())
        var hostEnd: String?
        var droppedWhy: String?
        var burstLeft = 0
        var nextPingNs: Int64 = 0
        var nextStatusNs: Int64 = 0
        let readerDone = Latch()

        init(_ s: TCPSocket) { socket = s }
    }

    /// Runs a connection to its end on the caller's thread. Returns why it was
    /// lost, nil when the stream itself is over.
    @discardableResult
    func serve(_ socket: TCPSocket, opener: Bool, shaken: () -> Void = {}) -> String? {
        let c = Conn(socket)
        var lostWhy: String?
        do {
            let reader: StreamReader
            do {
                defer { shaken() }
                reader = try handshake(c, opener: opener)
            }
            try begin(c)
            socket.setReadTimeout(ms: timing.silentMs)
            while let m = try reader.next() {
                c.heardNs.value = HostClock.ns()
                received(c, m)
            }
            if c.hostEnd == nil, !locked({ closing }) { lostWhy = "the host closed the connection without END" }
        } catch let e as SocketError where e.kind == .timeout {
            lostWhy = c.began ? "nothing came for \(Double(timing.silentMs) / 1000) s" : "no HELLO within \(timing.helloWaitMs) ms"
        } catch let e as StreamError {
            switch e.kind {
            case .refused: lostWhy = "the host refused: \(e.description)"
            case .refusal: lostWhy = "refused the host: \(e.description)"
            default: lostWhy = e.description
            }
        } catch {
            lostWhy = "\(error)"
        }
        c.readerDone.fire()
        if let ended = c.hostEnd {
            finish(reason: "host", why: "the host ended the stream: \(ended)", sendEnd: true)
            return nil
        }
        let over = locked { closing }
        drop(c)
        if over { return nil }
        let text = locked { c.droppedWhy } ?? lostWhy ?? "lost"
        if c.began { listener?.lost(text) }
        return text
    }

    private func handshake(_ c: Conn, opener: Bool) throws -> StreamReader {
        shaking.with { $0[ObjectIdentifier(c)] = c }
        let over = Locked(false)
        let limit = timing.helloWaitMs
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(limit)) { [self] in
            over.with { done in
                guard !done else { return }
                locked { c.droppedWhy = "no HELLO within \(limit) ms" }
                c.socket.close()
            }
        }
        defer {
            over.value = true
            shaking.with { _ = $0.removeValue(forKey: ObjectIdentifier(c)) }
        }
        let s = c.socket
        s.setSendBuffer(256 * 1024)
        s.setReadTimeout(ms: limit)
        let input = TCPSocket.Reader(s)
        let reader = StreamReader(from: .host) { try input.upTo($0) }
        func say(_ text: String) throws {
            guard let d = StreamProtocol.json(StreamProtocol.hello, text) else { throw StreamError.broken("a HELLO over the limit") }
            try s.write(d)
        }
        if opener { try say(hello()) }
        guard let first = try reader.next(maxLength: StreamProtocol.maxHelloLength) else {
            throw StreamError(kind: .ended, description: "the connection ended before the host's HELLO")
        }
        guard case .json(StreamProtocol.hostHello, let text) = first else {
            throw StreamError.broken("the host's first message is \(StreamProtocol.name(first.type)), not HELLO")
        }
        if opener {
            c.host = try StreamProtocol.checkHello(text, from: .host, streamId: streamId)
            return reader
        }
        do {
            c.host = try StreamProtocol.checkHello(text, from: .host, streamId: streamId)
            try locked {
                if closing { throw StreamError.refusal("the stream is closing") }
                if let old = current, old.active, HostClock.ns() - old.heardNs.value < timing.takeoverMs * 1_000_000 {
                    throw StreamError.refusal("another host is connected to this stream")
                }
            }
        } catch let e as StreamError where e.kind == .refusal {
            try? say(StreamProtocol.refusalHello(e.description))
            throw e
        }
        try say(hello())
        return reader
    }

    private func begin(_ c: Conn) throws {
        try locked {
            if closing { throw StreamError.broken("the stream is closing") }
            if let old = current, old !== c {
                old.droppedWhy = "a new connection took its place"
                drop(old)
            }
            current = c
            c.epoch = queue.reset()
            queue.other(config)
            if let engineConfig, c.host?.mayReceive(StreamProtocol.config) == true {
                queue.other(StreamProtocol.json(StreamProtocol.config, engineConfig))
            }
            pending.value = [:]
            let now = HostClock.ns()
            c.burstLeft = timing.pingBurst
            c.nextPingNs = now
            c.nextStatusNs = now + timing.statusPeriodMs * 1_000_000
            c.active = true
            c.began = true
            count += 1
        }
        if let h = c.host { listener?.connected(h) }
        queue.keyFrameAsked()
        listener?.keyFrame()
    }

    private func received(_ c: Conn, _ m: StreamMessage) {
        switch m {
        case .clockPong(let seq, let t1, let t2, let t3, let boot):
            let t4 = HostClock.ns()
            let ours = pending.with { p -> Bool in
                guard p[seq] == t1 else { return false }
                p[seq] = nil
                return true
            }
            if ours { queue.other(StreamProtocol.encode(.clockDone(seq: seq, t1Ns: t1, t2Us: t2, t3Us: t3, t4Ns: t4, boot: boot))) }
        case .keyFrame:
            queue.keyFrameAsked()
            listener?.keyFrame()
        case .json(StreamProtocol.hostHello, _): break
        case .json(StreamProtocol.hostEnd, let text):
            c.hostEnd = (try? JSON.parse(text))?.string("reason") ?? ""
            listener?.message(m)
        case .json(StreamProtocol.stillRequest, let text): stillRequested(m, text)
        case .result:
            let now = HostClock.ns()
            resultTimes.with { t in
                t.append(now)
                t.removeAll { now - $0 > 1_000_000_000 }
            }
            listener?.message(m)
        default: listener?.message(m)
        }
    }

    private func stillRequested(_ m: StreamMessage, _ text: String) {
        let id = (try? JSON.parse(text))?["id"]?.stringValue
        var error: String?
        if let id, StreamProtocol.validId(id) {
            let waiting = queue.stillsWaiting
            let taken = stillsAsked.with { asked -> Bool in
                guard asked.count + waiting < Self.maxStillRequests else { return false }
                asked.insert(id)
                return true
            }
            if !taken { error = "busy" }
        } else {
            error = "bad id"
        }
        guard let error else {
            listener?.message(m)
            return
        }
        guard host?.mayReceive(StreamProtocol.still) == true else { return }
        queue.other(StreamProtocol.encode(.still(json: StillRecord.failed(id: id, error).json.text, jpeg: Data())))
    }

    private func drop(_ c: Conn) {
        locked {
            guard !c.over else { return }
            c.over = true
            c.active = false
            if current === c {
                current = nil
                queue.reset()
            }
        }
        c.socket.close()
    }

    // MARK: Threads

    private func write() {
        defer { writerDone.fire() }
        while true {
            guard var item = queue.take(timeoutMs: 200) else {
                if queue.drained {
                    active?.socket.finishWriting()
                    return
                }
                if closedLatch.fired { return }
                continue
            }
            guard let c = active, item.epoch == c.epoch else {
                queue.discarded(item)
                continue
            }
            if item.ping {
                let t1 = HostClock.ns()
                StreamProtocol.stampPing(&item.bytes, t1)
                pending.with { $0[item.pingSeq] = t1 }
            } else if item.frame {
                StreamProtocol.stampSent(&item.bytes, HostClock.ns())
            }
            do {
                try c.socket.write(item.bytes)
                queue.sent(item)
            } catch {
                c.socket.close()
            }
        }
    }

    private func tick() {
        guard let c = active else { return }
        let now = HostClock.ns()
        if now >= c.nextPingNs {
            if c.burstLeft > 0 { c.burstLeft -= 1 }
            c.nextPingNs = now + (c.burstLeft > 0 ? Int64(timing.pingBurstMs) : timing.pingPeriodMs) * 1_000_000 - 2_000_000
            queue.ping(StreamProtocol.clockPing(seq: pingSeq), seq: pingSeq)
            pingSeq &+= 1
        }
        if now >= c.nextStatusNs {
            c.nextStatusNs = now + timing.statusPeriodMs * 1_000_000
            sendStatus()
        }
        pending.with { p in p = p.filter { now - $0.value <= timing.pongWaitMs * 1_000_000 } }
    }

    private func sendStatus() {
        let n = counters()
        queue.other(StreamProtocol.json(StreamProtocol.status, (listener?.status(n) ?? n).text))
    }

    private func resultsLastSecond() -> Int {
        let now = HostClock.ns()
        return resultTimes.with { $0.count { now - $0 <= 1_000_000_000 } }
    }

    private func finish(reason: String, why text: String, sendEnd: Bool) {
        let first = locked { () -> Bool in
            defer { closing = true }
            return !closing
        }
        guard first else { return }
        beat?.stop()
        for c in shaking.value.values { c.socket.close() }
        if let c = active, sendEnd {
            sendStatus()
            queue.seal(last: StreamProtocol.json(StreamProtocol.end, JSON.obj(["reason": reason]).text))
            writerDone.wait(ms: timing.closeWaitMs)
            c.readerDone.wait(ms: timing.closeWaitMs)
        } else {
            queue.seal()
        }
        queue.close()
        if let c = locked({ current }) { drop(c) }
        let hooks = locked { () -> [() -> Void] in
            why = text
            return closeHooks
        }
        closedLatch.fire()
        for h in hooks { h() }
        listener?.closed(text)
    }
}
