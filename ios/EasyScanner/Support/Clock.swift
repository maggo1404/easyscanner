import Foundation

/// The phone's one clock: host time in nanoseconds since the start. The
/// camera's presentation times and CoreMotion's timestamps are both on it.
enum HostClock {
    static func ns() -> Int64 { Int64(bitPattern: clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) }
    /// The frames and the IMU share a clock, which is what this name says in
    /// every format of ours.
    static let timestampSource = "realtime"
    static let videoTimebase = "sensor"
}

func wallMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

/// A value behind a lock.
final class Locked<T>: @unchecked Sendable {
    private var stored: T
    private let lock = NSLock()

    init(_ value: T) { stored = value }

    var value: T {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }

    @discardableResult
    func with<R>(_ body: (inout T) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&stored)
    }
}

/// A gate that opens once.
final class Latch: @unchecked Sendable {
    private let c = NSCondition()
    private var open = false

    func fire() {
        c.lock()
        open = true
        c.broadcast()
        c.unlock()
    }

    var fired: Bool {
        c.lock()
        defer { c.unlock() }
        return open
    }

    /// False when the time ran out.
    @discardableResult
    func wait(ms: Int64) -> Bool {
        let until = Date(timeIntervalSinceNow: Double(ms) / 1000)
        c.lock()
        defer { c.unlock() }
        while !open {
            if !c.wait(until: until) { return open }
        }
        return true
    }
}

func startThread(_ name: String, qos: QualityOfService = .userInitiated, _ body: @escaping () -> Void) {
    let t = Thread(block: body)
    t.name = name
    t.qualityOfService = qos
    t.stackSize = 1 << 20
    t.start()
}

/// Runs a block again and again, each time after a pause.
final class Ticker: @unchecked Sendable {
    private let timer: DispatchSourceTimer

    init(ms: Int, name: String, _ block: @escaping () -> Void) {
        timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: name, qos: .userInitiated))
        timer.schedule(deadline: .now() + .milliseconds(ms), repeating: .milliseconds(ms), leeway: .milliseconds(1))
        timer.setEventHandler(handler: block)
        timer.resume()
    }

    func stop() { timer.cancel() }
    deinit { timer.cancel() }
}

/// How long after its exposure a frame's result was drawn: the median over
/// the last second.
final class LatencyWindow: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [(at: Int64, ms: Double)] = []
    private var lastTs = Int64.min

    func drawn(tsNs: Int64, nowNs: Int64) {
        lock.withLock {
            guard tsNs != lastTs else { return }
            lastTs = tsNs
            samples.append((nowNs, Double(nowNs - tsNs) / 1e6))
            trim(nowNs)
        }
    }

    func median(nowNs: Int64 = HostClock.ns()) -> Double? {
        lock.withLock {
            trim(nowNs)
            guard !samples.isEmpty else { return nil }
            return samples.map(\.ms).sorted()[samples.count / 2]
        }
    }

    func clear() {
        lock.withLock {
            samples.removeAll()
            lastTs = .min
        }
    }

    private func trim(_ now: Int64) {
        samples.removeAll { now - $0.at > 1_000_000_000 }
    }
}
