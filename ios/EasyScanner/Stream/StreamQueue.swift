import Foundation

/// What waits to be sent. Video that waits longer than 150 ms is dropped,
/// frames between key frames first, and after a gap nothing but a key frame
/// goes on: the host never gets a frame it cannot decode. Pings go first.
final class StreamQueue: @unchecked Sendable {
    struct Item {
        var bytes: Data
        var frame = false
        var key = false
        var ptsUs: Int64 = 0
        var ping = false
        var pingSeq: UInt32 = 0
        /// The connection that it was queued for.
        fileprivate(set) var epoch: Int64 = 0
        fileprivate var id: Int64 = 0

        var type: Int { Int(bytes[bytes.startIndex + 4]) }
    }

    static let maxQueuedVideoUs: Int64 = 150_000

    private let maxVideoUs: Int64
    private let c = NSCondition()
    private var items: [Item] = []
    private var nextId: Int64 = 0
    private var waitingForKey = true
    private var closed = false
    private var sealed = false
    private var epoch: Int64 = 0

    struct Counts {
        var framesEncoded: Int64 = 0
        var framesSent: Int64 = 0
        var framesDropped: Int64 = 0
        var keyFramesAsked: Int64 = 0
        var bytesSent: Int64 = 0
        var stillsSent: Int64 = 0
    }

    private var n = Counts()

    init(maxVideoUs: Int64 = StreamQueue.maxQueuedVideoUs) { self.maxVideoUs = maxVideoUs }

    private func locked<R>(_ body: () -> R) -> R {
        c.lock()
        defer { c.unlock() }
        return body()
    }

    var counts: Counts { locked { n } }
    var stillsWaiting: Int { locked { items.count { $0.type == StreamProtocol.still } } }
    var queueMs: Double { locked { Double(spanUs()) / 1000 } }
    var isEmpty: Bool { locked { items.isEmpty } }
    var drained: Bool { locked { closed || (sealed && items.isEmpty) } }

    /// Queues a frame. True: a key frame has to be asked of the encoder.
    func video(ptsUs: Int64, key: Bool, _ message: Data) -> Bool {
        locked {
            guard !closed, !sealed else { return false }
            n.framesEncoded += 1
            if waitingForKey, !key {
                n.framesDropped += 1
                return false
            }
            waitingForKey = false
            let id = add(Item(bytes: message, frame: true, key: key, ptsUs: ptsUs))
            if spanUs() <= maxVideoUs { return false }
            drop { $0.frame && !$0.key }
            while spanUs() > maxVideoUs, let oldest = items.firstIndex(where: \.frame) {
                items.remove(at: oldest)
                n.framesDropped += 1
            }
            if items.last(where: \.frame)?.id == id { return false }
            waitingForKey = true
            n.keyFramesAsked += 1
            return true
        }
    }

    /// A frame that could not become a message. True: ask for a key frame.
    func lost() -> Bool {
        locked {
            guard !closed, !sealed else { return false }
            n.framesEncoded += 1
            n.framesDropped += 1
            if waitingForKey { return false }
            waitingForKey = true
            n.keyFramesAsked += 1
            return true
        }
    }

    func other(_ message: Data?) {
        guard let message else { return }
        locked {
            if !closed, !sealed { add(Item(bytes: message)) }
        }
    }

    func ping(_ message: Data, seq: UInt32) {
        locked {
            guard !closed, !sealed else { return }
            var item = Item(bytes: message, ping: true, pingSeq: seq)
            item.epoch = epoch
            items.insert(item, at: items.firstIndex { !$0.ping } ?? items.count)
            c.broadcast()
        }
    }

    func keyFrameAsked() { locked { n.keyFramesAsked += 1 } }

    /// Nothing more is taken in; what waits still goes, `last` as the last.
    func seal(last: Data? = nil) {
        locked {
            guard !closed, !sealed else { return }
            if let last { add(Item(bytes: last)) }
            sealed = true
            c.broadcast()
        }
    }

    /// The next item, or nil after the time, once sealed and empty, or closed.
    func take(timeoutMs: Int) -> Item? {
        let until = Date(timeIntervalSinceNow: Double(timeoutMs) / 1000)
        c.lock()
        defer { c.unlock() }
        while items.isEmpty, !closed, !sealed {
            if !c.wait(until: until) { break }
        }
        return closed || items.isEmpty ? nil : items.removeFirst()
    }

    func sent(_ item: Item) {
        locked {
            if item.frame { n.framesSent += 1 }
            if item.type == StreamProtocol.still { n.stillsSent += 1 }
            n.bytesSent += Int64(item.bytes.count)
        }
    }

    func discarded(_ item: Item) { locked { if item.frame { n.framesDropped += 1 } } }

    /// Empties the queue for a new connection and returns its number.
    @discardableResult
    func reset() -> Int64 {
        locked {
            n.framesDropped += Int64(items.count(where: \.frame))
            items.removeAll()
            waitingForKey = true
            epoch += 1
            return epoch
        }
    }

    func close() {
        locked {
            closed = true
            items.removeAll()
            c.broadcast()
        }
    }

    @discardableResult
    private func add(_ item: Item) -> Int64 {
        var item = item
        item.epoch = epoch
        nextId += 1
        item.id = nextId
        items.append(item)
        c.broadcast()
        return nextId
    }

    private func drop(_ which: (Item) -> Bool) {
        let before = items.count
        items.removeAll(where: which)
        n.framesDropped += Int64(before - items.count)
    }

    private func spanUs() -> Int64 {
        let pts = items.lazy.filter(\.frame).map(\.ptsUs)
        guard let lo = pts.min(), let hi = pts.max() else { return 0 }
        return hi - lo
    }
}
