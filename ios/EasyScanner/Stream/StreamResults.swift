import Foundation

/// The PC's RESULT and CLOUD messages, turned into what the phone's own
/// engine would have said.
enum StreamResults {
    private static let maxFloats = 1 << 19

    /// A header of another length is taken as far as both know it.
    static func frame(tsNs: Int64, headerLen: Int, floats f: [Float]) -> FrameResult? {
        let header = min(max(0, headerLen), f.count)
        guard header > H.frameH, f[H.frameW] > 0, f[H.frameW].isFinite, f[H.frameH] > 0, f[H.frameH].isFinite else { return nil }
        let end = layersEnd(f, from: header)
        guard H.count + end - header <= maxFloats else { return nil }
        let known = min(header, H.count)
        var data = [Float](f[0..<known])
        data.reserveCapacity(H.count + end - header)
        data += [Float](repeating: .nan, count: H.count - known)
        data += f[header..<end]
        return FrameResult(data: data, timestampNs: tsNs, procMs: 0)
    }

    /// The end of the last layer that is whole.
    static func layersEnd(_ f: [Float], from: Int) -> Int {
        func whole(_ v: Float) -> Bool { v >= 0 && v <= 1e8 && v == v.rounded(.down) }
        var i = from
        while i + 3 <= f.count {
            guard whole(f[i]), whole(f[i + 1]), whole(f[i + 2]) else { break }
            let n = Int(f[i + 1]) * Int(f[i + 2])
            guard n <= f.count - (i + 3) else { break }
            i += 3 + n
        }
        return i
    }

    /// A line on the PC's work.
    static func hostLine(_ s: JSON?) -> String? {
        guard let s else { return nil }
        var parts: [String] = []
        if let received = s.int("frames_received"), received >= 0 {
            if let done = s.int("frames_processed"), done >= 0 {
                parts.append(String(localized: "\(received) frames in, \(done) processed"))
            } else {
                parts.append(String(localized: "\(received) frames in"))
            }
        }
        if let ms = s.double("engine_ms") {
            let time = shown("%.0f", ms)
            parts.append(String(localized: "engine \(time) ms"))
        }
        if let r = s["latency_ms"]?["result"], let median = r.double("median") {
            let time = shown("%.0f", median)
            if let p95 = r.double("p95") {
                let spread = shown("%.0f", p95)
                parts.append(String(localized: "result \(time) ms (p95 \(spread))"))
            } else {
                parts.append(String(localized: "result \(time) ms"))
            }
        }
        if s["writing"]?.boolValue == true, !s.string("capture_id").isEmpty { parts.append(String(localized: "writing \(s.string("capture_id"))")) }
        return parts.isEmpty ? nil : "PC: " + parts.joined(separator: " · ")
    }

    static func versionNote(_ headerLen: Int?) -> String? {
        guard let headerLen, headerLen != H.count else { return nil }
        return String(localized: "The PC's engine is another version (a header of \(String(headerLen)) values, this app's \(String(H.count))): what both know is shown")
    }
}

/// What the hosted mode's screen shows of a stream.
final class StreamScreen: @unchecked Sendable {
    struct State {
        var open = false
        var connected = false
        var result: FrameResult?
        var resultCount = 0
        var cloudXYZ: [Float] = []
        var cloudLevels: [UInt8] = []
        var cloudCount = 0
        var messages: JSON?
        var hostStatus: JSON?
        var hostHeader: Int?
    }

    private let state = Locked(State())
    private let latency = LatencyWindow()
    var onResult: (() -> Void)?

    var now: State { state.value }

    func begin() {
        latency.clear()
        state.value = State(open: true)
    }

    func end() { state.with { $0.open = false; $0.connected = false } }
    func setConnected(_ on: Bool) { state.with { $0.connected = on } }

    func result(tsNs: Int64, headerLen: Int, floats: [Float]) {
        guard let r = StreamResults.frame(tsNs: tsNs, headerLen: headerLen, floats: floats) else { return }
        state.with {
            $0.result = r
            $0.resultCount += 1
            $0.hostHeader = headerLen
        }
        onResult?()
    }

    func cloud(xyz: [Float], levels: [UInt8]) {
        guard levels.count <= StreamProtocol.maxCloudDots else { return }
        state.with {
            $0.cloudXYZ = xyz
            $0.cloudLevels = levels
            $0.cloudCount += 1
        }
    }

    func messages(_ text: String) {
        guard text.utf8.count <= StreamProtocol.maxMessagesLength, let o = try? JSON.parse(text) else { return }
        state.with { $0.messages = o }
    }

    func hostStatus(_ text: String) {
        guard let o = try? JSON.parse(text) else { return }
        state.with { $0.hostStatus = o }
    }

    func drawn(_ r: FrameResult) { latency.drawn(tsNs: r.timestampNs, nowNs: HostClock.ns()) }
    func latencyMs() -> Double? { latency.median() }

    static let messageKeys = ["intrinsics", "calib", "plane", "scan", "photos", "imu"]

    func lines() -> [String] {
        let s = now
        guard s.open else { return [] }
        var head = s.connected ? String(localized: "Stream: the PC is connected") : String(localized: "Stream: waiting for the PC")
        if let ms = latencyMs() {
            let time = shown("%.0f", ms)
            head += " · " + String(localized: "drawn \(time) ms after the exposure")
        }
        var out = [head]
        if let l = StreamResults.hostLine(s.hostStatus) { out.append(l) }
        if let l = StreamResults.versionNote(s.hostHeader) { out.append(l) }
        for k in Self.messageKeys {
            if let t = s.messages?.string(k), !t.isEmpty { out.append(t) }
        }
        return out
    }
}
