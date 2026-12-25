import Foundation

/// One holder of the camera in the process at a time: the scan screen or
/// hosted mode (Android's `CameraLease`; docs/SENSOR_HEAD.md, "What
/// SensorHead owns", R7). Two `AVCaptureSession`s must not run at once.
///
/// A mode that wants the camera asks with `tryAcquire` or `acquire`. The mode
/// holding it is asked to give it up (the `revoke` it acquired with, called
/// once), and the new one is told when that one has called `Hold.release`,
/// which a holder does once its session is closed. A release that does not
/// come within `waitMs` is taken for a holder that is gone: the new one gets
/// the camera anyway, and `Hold.late` says why.
///
/// Nothing blocks. `revoke` and `granted` run on the main thread, never under
/// the lease's lock.
final class CameraLease: @unchecked Sendable {
    static let shared = CameraLease()
    /// A close takes well under this.
    static let waitMs = 3000

    /// One mode's hold on the camera, from its asking to its close.
    final class Hold: @unchecked Sendable {
        /// Who holds it, in words; said when it does not give the camera up in time.
        let who: String
        private let lease: CameraLease
        fileprivate let revoke: (Hold) -> Void
        fileprivate let granted: ((Hold) -> Void)?
        // under the lease's lock
        fileprivate var isRevoked = false
        fileprivate var isReleased = false
        fileprivate var whyLate: String?

        fileprivate init(_ lease: CameraLease, _ who: String, _ revoke: @escaping (Hold) -> Void, _ granted: ((Hold) -> Void)?) {
            self.lease = lease
            self.who = who
            self.revoke = revoke
            self.granted = granted
        }

        /// Another mode asked for the camera: this one is to close it and release it.
        var revoked: Bool { lease.lock.withLock { isRevoked } }

        /// Why the camera was taken without the last holder's release; nil when it was handed over.
        var late: String? { lease.lock.withLock { whyLate } }

        /// This holder's session is closed, or it no longer wants the camera.
        /// Once; a second call changes nothing.
        func release() { lease.release(self) }
    }

    private let lock = NSLock()
    private var current: Hold?
    private var waiting: [Hold] = []

    /// The camera for `who` when nobody holds it; else nil, without asking the holder.
    func tryAcquire(_ who: String, revoke: @escaping (Hold) -> Void) -> Hold? {
        lock.lock()
        defer { lock.unlock() }
        guard current == nil, waiting.isEmpty else { return nil }
        let hold = Hold(self, who, revoke, nil)
        current = hold
        return hold
    }

    /// The camera for `who`: `granted` once it is theirs, after whoever holds
    /// it now was asked to give it up. Several take it in turn, each asked for
    /// the next. The hold that comes back may be released while it still
    /// waits; `granted` is then not called.
    @discardableResult
    func acquire(_ who: String, revoke: @escaping (Hold) -> Void, granted: @escaping (Hold) -> Void) -> Hold {
        let hold = Hold(self, who, revoke, granted)
        lock.lock()
        defer { lock.unlock() }
        if current == nil {
            grant(hold)
        } else {
            waiting.append(hold)
            if waiting.count == 1, let holder = current { ask(holder) }
        }
        return hold
    }

    private func release(_ hold: Hold) {
        lock.lock()
        defer { lock.unlock() }
        guard !hold.isReleased else { return }
        hold.isReleased = true
        if current === hold {
            current = nil
            handOn()
        } else {
            waiting.removeAll { $0 === hold }
        }
    }

    /// Under the lock: the next one waiting gets the camera.
    private func handOn() {
        guard current == nil, !waiting.isEmpty else { return }
        grant(waiting.removeFirst())
        if !waiting.isEmpty, let holder = current { ask(holder) }
    }

    /// Under the lock; `granted` goes to the main queue ahead of any `revoke` of this hold.
    private func grant(_ hold: Hold) {
        current = hold
        guard let granted = hold.granted else { return }
        DispatchQueue.main.async {
            if !self.lock.withLock({ hold.isReleased }) { granted(hold) }
        }
    }

    /// Under the lock: asks the holder once, and waits for it no longer than `waitMs`.
    private func ask(_ holder: Hold) {
        if !holder.isRevoked {
            holder.isRevoked = true
            DispatchQueue.main.async { holder.revoke(holder) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Self.waitMs)) {
            self.lock.lock()
            defer { self.lock.unlock() }
            guard self.current === holder, let next = self.waiting.first else { return }
            next.whyLate = "\(holder.who) did not give the camera up within \(Self.waitMs) ms"
            self.current = nil
            self.handOn()
        }
    }
}
