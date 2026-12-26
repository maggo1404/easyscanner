import CoreMotion
import Foundation

/// The gyroscope and the accelerometer, once per process, over CoreMotion.
/// The samples go into one ring; each consumer reads it through its own
/// cursor, so two never split the samples between them.
///
/// Kinds: 1 is the gyroscope without its bias (device motion's rotation rate,
/// as Android's calibrated gyroscope), 2 the accelerometer, 3 the raw
/// gyroscope. There is no kind 4: it would repeat kind 2. CoreMotion gives an
/// app at most 100 Hz here, so a faster wish is clamped.
///
/// Units and axes are Android's (x right, y top, z out of the screen):
/// CoreMotion's acceleration is in g and points the other way, so it is
/// multiplied by -9.80665. Times are CoreMotion's seconds since boot, which
/// is the host clock.
final class MotionSource: @unchecked Sendable {
    static let shared = MotionSource()
    static let requestedHz = 200

    static let kindGyro = 1
    static let kindAccel = 2
    static let kindGyroRaw = 3

    private static let hardwareHz = 100
    private static let gravity = 9.80665
    /// Tilt alone needs no more than Android's UI rate.
    private static let tiltPeriod = 1.0 / 15

    private struct Reading {
        var values: [Float]
        var tNs: Int64
        var arrivedNs: Int64
    }

    private let manager: CMMotionManager
    private let queue = DispatchQueue(label: "es-imu", qos: .userInteractive)
    private let deliveries = OperationQueue()
    private let ring = MotionRing()
    // on `queue`
    private var listening: [ObjectIdentifier: MotionCursor] = [:]
    private var tiltWatchers = 0
    private var attitude: Reading?
    private var acceleration: Reading?

    let sensors: [ImuSensor]

    var maxHz: Int { sensors.isEmpty ? 0 : Self.hardwareHz }

    private init() {
        let manager = CMMotionManager()
        self.manager = manager
        var all: [ImuSensor] = []
        let minDelay = 1_000_000 / Self.hardwareHz
        if manager.isDeviceMotionAvailable {
            all.append(ImuSensor(kind: Self.kindGyro, name: "CoreMotion gyroscope (bias removed)", resolution: 0, maxRange: 0, minDelayUs: minDelay))
        }
        if manager.isAccelerometerAvailable {
            all.append(ImuSensor(kind: Self.kindAccel, name: "CoreMotion accelerometer", resolution: 0, maxRange: 0, minDelayUs: minDelay))
        }
        if manager.isGyroAvailable {
            all.append(ImuSensor(kind: Self.kindGyroRaw, name: "CoreMotion gyroscope (raw)", resolution: 0, maxRange: 0, minDelayUs: minDelay))
        }
        sensors = all
        deliveries.maxConcurrentOperationCount = 1
        deliveries.underlyingQueue = queue
    }

    /// A cursor over `kinds`, not listening yet.
    func cursor(kinds: [Int]) -> MotionCursor {
        MotionCursor(source: self, at: ring.cursor(kinds: kinds), sensors: sensors.filter { kinds.contains($0.kind) })
    }

    /// Keeps the readings for `tilt` coming; each `true` needs its `false`.
    func watchTilt(_ on: Bool) {
        queue.async {
            self.tiltWatchers = max(0, self.tiltWatchers + (on ? 1 : -1))
            self.update()
        }
    }

    /// `GET /tilt` (docs/HOSTED.md): the rotation from the phone's frame to
    /// the world (x east, y magnetic north, z up) and the latest acceleration.
    func tilt() -> JSON {
        let (rotation, accel) = queue.sync { (attitude, acceleration) }
        let now = HostClock.ns()
        var r: JSON?
        if let a = rotation {
            r = JSON.obj([
                "q_wxyz": JSON.list(a.values), "heading_accuracy_rad": nil, "t_ns": a.tNs,
                "age_ms": (now - a.arrivedNs) / 1_000_000,
            ])
        }
        var g: JSON?
        if let a = accel {
            g = JSON.obj(["xyz": JSON.list(a.values), "source": "accelerometer", "t_ns": a.tNs, "age_ms": (now - a.arrivedNs) / 1_000_000])
        }
        return JSON.obj(["rotation": r, "gravity": g])
    }

    fileprivate func listen(_ c: MotionCursor, hz: Int) {
        let period = 1.0 / Double(min(max(hz, 1), Self.hardwareHz))
        queue.sync {
            c.at.restart()
            c.period = period
            self.listening[ObjectIdentifier(c)] = c
            self.update()
        }
    }

    fileprivate func stop(_ c: MotionCursor) {
        queue.sync {
            c.at.end()
            if self.listening.removeValue(forKey: ObjectIdentifier(c)) != nil { self.update() }
        }
    }

    /// The fastest period a listener of `kind` asked for.
    private func period(of kind: Int) -> Double? {
        listening.values.filter { $0.at.kinds.contains(kind) }.map(\.period).min()
    }

    /// Each sensor at the fastest rate asked for, off when nobody asks.
    private func update() {
        let tilt = tiltWatchers > 0 ? Self.tiltPeriod : nil

        if let p = [period(of: Self.kindGyro), tilt].compactMap({ $0 }).min(), manager.isDeviceMotionAvailable {
            manager.deviceMotionUpdateInterval = p
            if !manager.isDeviceMotionActive { startMotion() }
        } else if manager.isDeviceMotionActive {
            manager.stopDeviceMotionUpdates()
            attitude = nil
        }

        if let p = [period(of: Self.kindAccel), tilt].compactMap({ $0 }).min(), manager.isAccelerometerAvailable {
            manager.accelerometerUpdateInterval = p
            if !manager.isAccelerometerActive { startAccelerometer() }
        } else if manager.isAccelerometerActive {
            manager.stopAccelerometerUpdates()
            acceleration = nil
        }

        if let p = period(of: Self.kindGyroRaw), manager.isGyroAvailable {
            manager.gyroUpdateInterval = p
            if !manager.isGyroActive { startRawGyro() }
        } else if manager.isGyroActive {
            manager.stopGyroUpdates()
        }
    }

    private func startMotion() {
        let north = CMMotionManager.availableAttitudeReferenceFrames().contains(.xMagneticNorthZVertical)
        let frame: CMAttitudeReferenceFrame = north ? .xMagneticNorthZVertical : .xArbitraryZVertical
        manager.startDeviceMotionUpdates(using: frame, to: deliveries) { [weak self] motion, _ in
            guard let self, let m = motion else { return }
            let t = Int64(m.timestamp * 1e9)
            self.ring.add(Self.kindGyro, t, Float(m.rotationRate.x), Float(m.rotationRate.y), Float(m.rotationRate.z))
            // CoreMotion's quaternion turns the phone's frame into x north, y
            // west, z up; a quarter turn about z makes that x east, y north
            let q = m.attitude.quaternion
            let a = 0.5.squareRoot()
            var w = a * (q.w - q.z), x = a * (q.x - q.y), y = a * (q.y + q.x), z = a * (q.z + q.w)
            if w < 0 { (w, x, y, z) = (-w, -x, -y, -z) }
            self.attitude = Reading(values: [Float(w), Float(x), Float(y), Float(z)], tNs: t, arrivedNs: HostClock.ns())
        }
    }

    private func startAccelerometer() {
        manager.startAccelerometerUpdates(to: deliveries) { [weak self] data, _ in
            guard let self, let d = data else { return }
            let t = Int64(d.timestamp * 1e9)
            let x = Float(-d.acceleration.x * Self.gravity)
            let y = Float(-d.acceleration.y * Self.gravity)
            let z = Float(-d.acceleration.z * Self.gravity)
            self.ring.add(Self.kindAccel, t, x, y, z)
            self.acceleration = Reading(values: [x, y, z], tNs: t, arrivedNs: HostClock.ns())
        }
    }

    private func startRawGyro() {
        manager.startGyroUpdates(to: deliveries) { [weak self] data, _ in
            guard let self, let d = data else { return }
            self.ring.add(Self.kindGyroRaw, Int64(d.timestamp * 1e9), Float(d.rotationRate.x), Float(d.rotationRate.y), Float(d.rotationRate.z))
        }
    }
}

/// One consumer's samples: its own place in the ring, rate and `dropped`.
final class MotionCursor: @unchecked Sendable {
    let sensors: [ImuSensor]
    private let source: MotionSource
    fileprivate let at: MotionRing.Cursor
    /// The period asked for, in seconds; on the source's queue.
    fileprivate var period = 0.01

    fileprivate init(source: MotionSource, at: MotionRing.Cursor, sensors: [ImuSensor]) {
        self.source = source
        self.at = at
        self.sensors = sensors
    }

    var maxHz: Int { sensors.isEmpty ? 0 : source.maxHz }
    var dropped: Int64 { at.dropped }

    /// Listens at about `hz`, or faster when another cursor asked for more.
    /// What was left undrained is dropped and `dropped` counts from zero.
    func listen(hz: Int) { source.listen(self, hz: hz) }

    /// No sample after this returns is this cursor's; what came stays for the next drain.
    func stop() { source.stop(self) }

    /// Everything since the last drain, one batch per kind, times strictly rising.
    func drain() -> [MotionBatch] { at.drain() }
}

/// The last samples of each kind, and each reader's place in them. A reader
/// that stalls for longer than the ring holds loses the oldest, and only it does.
private final class MotionRing: @unchecked Sendable {
    static let capacity = 8192
    static let kinds = 4

    private struct Lane {
        var ts = [Int64](repeating: 0, count: MotionRing.capacity)
        var xyz = [Float](repeating: 0, count: 3 * MotionRing.capacity)
        var head: Int64 = 0
        var last = Int64.min

        var oldest: Int64 { max(0, head - Int64(MotionRing.capacity)) }
    }

    private let lock = NSLock()
    private var lanes: [Lane?] = [Lane?](repeating: nil, count: MotionRing.kinds + 1)

    /// A sample that is not later than the kind's last is dropped.
    func add(_ kind: Int, _ ts: Int64, _ x: Float, _ y: Float, _ z: Float) {
        lock.lock()
        defer { lock.unlock() }
        if lanes[kind] == nil { lanes[kind] = Lane() }
        guard ts > lanes[kind]!.last else { return }
        let i = Int(lanes[kind]!.head % Int64(Self.capacity))
        lanes[kind]!.ts[i] = ts
        lanes[kind]!.xyz[3 * i] = x
        lanes[kind]!.xyz[3 * i + 1] = y
        lanes[kind]!.xyz[3 * i + 2] = z
        lanes[kind]!.head += 1
        lanes[kind]!.last = ts
    }

    func cursor(kinds: [Int]) -> Cursor {
        let c = Cursor(ring: self, kinds: Set(kinds.filter { $0 >= 1 && $0 <= Self.kinds }).sorted())
        c.restart()
        // nothing is its until it listens
        c.end()
        return c
    }

    final class Cursor: @unchecked Sendable {
        let kinds: [Int]
        private let ring: MotionRing
        // under the ring's lock
        private var pos = [Int64](repeating: 0, count: MotionRing.kinds + 1)
        private var stop = [Int64](repeating: Int64.max, count: MotionRing.kinds + 1)
        private var lost: Int64 = 0

        init(ring: MotionRing, kinds: [Int]) {
            self.ring = ring
            self.kinds = kinds
        }

        var dropped: Int64 {
            ring.lock.lock()
            defer { ring.lock.unlock() }
            var n = lost
            for k in kinds {
                guard let lane = ring.lanes[k] else { continue }
                n += max(0, min(lane.oldest, min(stop[k], lane.head)) - pos[k])
            }
            return n
        }

        /// Open again, from the samples written from now on.
        func restart() {
            ring.lock.lock()
            defer { ring.lock.unlock() }
            for k in kinds {
                pos[k] = ring.lanes[k]?.head ?? 0
                stop[k] = Int64.max
            }
            lost = 0
        }

        /// No sample written from now on is this cursor's.
        func end() {
            ring.lock.lock()
            defer { ring.lock.unlock() }
            for k in kinds where stop[k] == Int64.max { stop[k] = ring.lanes[k]?.head ?? 0 }
        }

        func drain() -> [MotionBatch] {
            ring.lock.lock()
            defer { ring.lock.unlock() }
            var out: [MotionBatch] = []
            for k in kinds {
                guard let lane = ring.lanes[k] else { continue }
                let to = min(stop[k], lane.head)
                let from = min(max(pos[k], lane.oldest), to)
                lost += from - pos[k]
                pos[k] = to
                if to <= from { continue }
                var batch = MotionBatch(kind: k, ts: [], xyz: [])
                batch.ts.reserveCapacity(Int(to - from))
                batch.xyz.reserveCapacity(3 * Int(to - from))
                var i = from
                while i < to {
                    let j = Int(i % Int64(MotionRing.capacity))
                    batch.ts.append(lane.ts[j])
                    batch.xyz.append(lane.xyz[3 * j])
                    batch.xyz.append(lane.xyz[3 * j + 1])
                    batch.xyz.append(lane.xyz[3 * j + 2])
                    i += 1
                }
                out.append(batch)
            }
            return out
        }
    }
}
