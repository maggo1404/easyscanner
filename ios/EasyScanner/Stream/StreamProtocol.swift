import Foundation

// The live stream between phone and PC, `easyscanner.stream.v1`
// (docs/STREAM.md): framing, messages and the HELLO's checks. The phone's
// side. The Android app's StreamProtocol.kt is the same, and both are held to
// the golden files under android/app/src/test/resources/stream.

enum StreamSide {
    case phone, host

    var role: String { self == .phone ? "phone" : "host" }
    func sends(_ type: Int) -> Bool { self == .phone ? (1...63).contains(type) : (64...127).contains(type) }
}

struct StreamError: Error, CustomStringConvertible {
    enum Kind {
        /// What came breaks the protocol.
        case protocolBroken
        /// This side refuses the other's HELLO.
        case refusal
        /// The other side refused ours.
        case refused
        /// The connection ended inside a message.
        case ended
    }

    var kind = Kind.protocolBroken
    let description: String

    static func broken(_ d: String) -> StreamError { StreamError(description: d) }
    static func refusal(_ d: String) -> StreamError { StreamError(kind: .refusal, description: d) }
}

enum StreamMessage {
    case json(type: Int, text: String)
    case frame(ptsUs: Int64, flags: Int32, record: String, accessUnit: Data)
    case codecConfig(Data)
    case imu(tNs: [Int64], kind: [Int32], xyz: [Float])
    case clockPing(seq: UInt32, t1Ns: Int64)
    case clockDone(seq: UInt32, t1Ns: Int64, t2Us: Int64, t3Us: Int64, t4Ns: Int64, boot: UInt32)
    case still(json: String, jpeg: Data)
    case clockPong(seq: UInt32, t1Ns: Int64, t2Us: Int64, t3Us: Int64, boot: UInt32)
    case keyFrame
    case result(tsNs: Int64, headerLen: Int, floats: [Float])
    case cloud(tsNs: Int64, xyz: [Float], levels: [UInt8])

    var type: Int {
        switch self {
        case .json(let type, _): type
        case .frame: StreamProtocol.frame
        case .codecConfig: StreamProtocol.codecConfig
        case .imu: StreamProtocol.imu
        case .clockPing: StreamProtocol.clockPing
        case .clockDone: StreamProtocol.clockDone
        case .still: StreamProtocol.still
        case .clockPong: StreamProtocol.clockPong
        case .keyFrame: StreamProtocol.keyFrame
        case .result: StreamProtocol.result
        case .cloud: StreamProtocol.cloud
        }
    }
}

struct StreamHello {
    let text: String
    let streamId: String
    let accepts: Set<Int>
    let body: JSON

    func mayReceive(_ type: Int) -> Bool { StreamProtocol.isRequired(type) || accepts.contains(type) }
}

enum StreamProtocol {
    static let schema = "easyscanner.stream.v1"
    static let headBytes = 5
    static let maxLength = 16 << 20
    static let maxHelloLength = 64 << 10
    static let maxStillLength = 256 << 20
    static let maxCalibrationLength = 1 << 20
    static let maxMessagesLength = 64 << 10
    static let maxCloudDots = 4000

    static let hello = 1, frame = 2, codecConfig = 3, imu = 4, clockPing = 5, clockDone = 6, status = 7
    static let still = 8, config = 9, command = 10, end = 11
    static let hostHello = 64, clockPong = 65, keyFrame = 66, result = 67, cloud = 68, stillRequest = 69
    static let commandAnswer = 70, messages = 71, calibration = 72, hostStatus = 73, hostEnd = 74

    static let flagKey: Int32 = 1
    static let frameHead = 16
    static let imuRecord = 24

    static let phoneAccepts = Array(64...74)

    static func isRequired(_ t: Int) -> Bool { (1...7).contains(t) || t == end || (64...66).contains(t) || t == hostEnd }
    static func known(_ t: Int) -> Bool { (1...11).contains(t) || (64...74).contains(t) }
    static func maxLength(_ t: Int) -> Int { t == still ? maxStillLength : maxLength }

    private static let jsonTypes: Set<Int> = [hello, status, config, command, end, hostHello, stillRequest, commandAnswer, messages, calibration, hostStatus, hostEnd]

    // MARK: Encoding

    /// A message with room for its payload; nil when it is over the type's limit.
    private static func message(_ type: Int, _ payload: Int, _ fill: (inout ByteWriter) -> Void) -> Data? {
        guard payload + 1 <= maxLength(type) else { return nil }
        var w = ByteWriter(capacity: headBytes + payload)
        w.u32(UInt32(payload + 1))
        w.u8(UInt8(type))
        fill(&w)
        assert(w.data.count == headBytes + payload)
        return w.data
    }

    static func json(_ type: Int, _ text: String) -> Data? {
        precondition(jsonTypes.contains(type))
        let bytes = Data(text.utf8)
        return message(type, bytes.count) { $0.bytes(bytes) }
    }

    static func frame(ptsUs: Int64, flags: Int32, record: String, accessUnit: Data) -> Data? {
        let r = Data(record.utf8)
        return message(frame, frameHead + r.count + accessUnit.count) {
            $0.i64(ptsUs)
            $0.u32(UInt32(bitPattern: flags))
            $0.u32(UInt32(r.count))
            $0.bytes(r)
            $0.bytes(accessUnit)
        }
    }

    static func clockPing(seq: UInt32, t1Ns: Int64 = 0) -> Data {
        message(clockPing, 12) {
            $0.u32(seq)
            $0.i64(t1Ns)
        }!
    }

    /// Writes the time of sending into a ping that is about to go.
    static func stampPing(_ ping: inout Data, _ t1Ns: Int64) {
        let at = ping.startIndex + headBytes + 4
        withUnsafeBytes(of: t1Ns.littleEndian) { ping.replaceSubrange(at..<at + 8, with: $0) }
    }

    private static let sentKey = Data("\"sent_ns\":".utf8)

    /// A frame's record with the phone's own times. `sent_ns` is left open, as
    /// `null` with room for the time that `stampSent` writes.
    static func phoneTimes(_ record: String, resultNs: Int64?, encodedNs: Int64, queuedNs: Int64) -> String {
        let width = max(4, String(queuedNs).count)
        return record.dropLast()
            + ",\"result_ns\":" + (resultNs.map { String($0) } ?? "null")
            + ",\"encoded_ns\":\(encodedNs),\"queued_ns\":\(queuedNs),\"sent_ns\":"
            + String(repeating: " ", count: width - 4) + "null}"
    }

    @discardableResult
    static func stampSent(_ m: inout Data, _ tNs: Int64) -> Bool {
        let base = m.startIndex
        let start = base + headBytes + frameHead
        guard m.count >= headBytes + frameHead, m[base + 4] == UInt8(frame) else { return false }
        let r = Int(ByteReader(m, at: headBytes + 12).peekU32())
        let end = start + r - 1
        guard r >= 2, end < m.endIndex, m[end] == UInt8(ascii: "}") else { return false }
        var colon = end - 1
        while colon > start, end - colon <= 24, m[colon] != UInt8(ascii: ":") { colon -= 1 }
        let key = colon + 1 - sentKey.count
        guard m[colon] == UInt8(ascii: ":"), key >= start, m[key...colon] == sentKey else { return false }
        let width = end - colon - 1
        var digits = String(tNs)
        if digits.count > width { digits = "null" }
        guard digits.count <= width else { return false }
        m.replaceSubrange(colon + 1..<end, with: Data((String(repeating: " ", count: width - digits.count) + digits).utf8))
        return true
    }

    static func encode(_ m: StreamMessage) -> Data? {
        switch m {
        case .json(let type, let text): return json(type, text)
        case .frame(let pts, let flags, let record, let au): return frame(ptsUs: pts, flags: flags, record: record, accessUnit: au)
        case .codecConfig(let d): return message(codecConfig, d.count) { $0.bytes(d) }
        case .imu(let t, let kind, let xyz):
            return message(imu, t.count * imuRecord) { w in
                for i in t.indices {
                    w.i64(t[i])
                    w.u32(UInt32(bitPattern: kind[i]))
                    for k in 0..<3 { w.f32(xyz[3 * i + k]) }
                }
            }
        case .clockPing(let seq, let t1): return clockPing(seq: seq, t1Ns: t1)
        case .clockDone(let seq, let t1, let t2, let t3, let t4, let boot):
            return message(clockDone, 40) {
                $0.u32(seq)
                $0.i64(t1)
                $0.i64(t2)
                $0.i64(t3)
                $0.i64(t4)
                $0.u32(boot)
            }
        case .still(let text, let jpeg):
            let j = Data(text.utf8)
            return message(still, 4 + j.count + jpeg.count) {
                $0.u32(UInt32(j.count))
                $0.bytes(j)
                $0.bytes(jpeg)
            }
        case .clockPong(let seq, let t1, let t2, let t3, let boot):
            return message(clockPong, 32) {
                $0.u32(seq)
                $0.i64(t1)
                $0.i64(t2)
                $0.i64(t3)
                $0.u32(boot)
            }
        case .keyFrame: return message(keyFrame, 0) { _ in }
        case .result(let ts, let header, let floats):
            return message(result, 12 + 4 * floats.count) { w in
                w.i64(ts)
                w.u32(UInt32(header))
                for f in floats { w.f32(f) }
            }
        case .cloud(let ts, let xyz, let levels):
            return message(cloud, 12 + 16 * levels.count) { w in
                w.i64(ts)
                w.u32(UInt32(levels.count))
                for i in levels.indices {
                    for k in 0..<3 { w.f32(xyz[3 * i + k]) }
                    w.u32(UInt32(levels[i]))
                }
            }
        }
    }

    // MARK: Decoding

    /// Nil for a type that this version does not know.
    static func decode(_ type: Int, _ payload: Data) throws -> StreamMessage? {
        var b = ByteReader(payload)
        let size = payload.count
        func need(_ n: Int, _ what: String) throws {
            if size < n { throw StreamError.broken("\(what): \(size) bytes, shorter than its \(n) bytes of fields") }
        }
        if jsonTypes.contains(type) { return .json(type: type, text: try object(payload, name(type)).0) }
        switch type {
        case frame:
            try need(frameHead, "FRAME")
            let pts = b.i64(), flags = Int32(bitPattern: b.u32()), r = Int(b.u32())
            guard r <= size - frameHead else { throw StreamError.broken("FRAME: a record of \(r) bytes in \(size - frameHead) bytes after the head") }
            let (record, o) = try object(b.take(r), "FRAME's record")
            guard o["ts_ns"]?.intValue != nil else { throw StreamError.broken("FRAME: a record without an integer ts_ns") }
            return .frame(ptsUs: pts, flags: flags, record: record, accessUnit: b.rest())
        case codecConfig: return .codecConfig(payload)
        case imu:
            guard size % imuRecord == 0 else { throw StreamError.broken("IMU: \(size) bytes, not a whole number of 24-byte records") }
            var t: [Int64] = [], k: [Int32] = [], v: [Float] = []
            for _ in 0..<size / imuRecord {
                t.append(b.i64())
                k.append(Int32(bitPattern: b.u32()))
                for _ in 0..<3 { v.append(b.f32()) }
            }
            return .imu(tNs: t, kind: k, xyz: v)
        case clockPing:
            try need(12, "CLOCK_PING")
            return .clockPing(seq: b.u32(), t1Ns: b.i64())
        case clockDone:
            try need(40, "CLOCK_DONE")
            return .clockDone(seq: b.u32(), t1Ns: b.i64(), t2Us: b.i64(), t3Us: b.i64(), t4Ns: b.i64(), boot: b.u32())
        case still:
            try need(4, "STILL")
            let j = Int(b.u32())
            guard j <= size - 4 else { throw StreamError.broken("STILL: an object of \(j) bytes in \(size - 4) bytes after its length") }
            let text = try object(b.take(j), "STILL").0
            return .still(json: text, jpeg: b.rest())
        case clockPong:
            try need(32, "CLOCK_PONG")
            return .clockPong(seq: b.u32(), t1Ns: b.i64(), t2Us: b.i64(), t3Us: b.i64(), boot: b.u32())
        case keyFrame: return .keyFrame
        case result:
            try need(12, "RESULT")
            let ts = b.i64(), header = Int(b.u32()), left = size - 12
            guard left % 4 == 0 else { throw StreamError.broken("RESULT: \(left) bytes after the head, not a whole number of floats") }
            guard header <= left / 4 else { throw StreamError.broken("RESULT: \(left / 4) floats, fewer than its header of \(header)") }
            return .result(tsNs: ts, headerLen: header, floats: b.floats(left / 4))
        case cloud:
            try need(12, "CLOUD")
            let ts = b.i64(), n = Int(b.u32()), left = size - 12
            guard left == n * 16 else { throw StreamError.broken("CLOUD: \(n) dots, but \(left) bytes after the head") }
            var xyz: [Float] = [], levels: [UInt8] = []
            for _ in 0..<n {
                for _ in 0..<3 { xyz.append(b.f32()) }
                levels.append(UInt8(truncatingIfNeeded: b.u32()))
            }
            return .cloud(tsNs: ts, xyz: xyz, levels: levels)
        default: return nil
        }
    }

    private static func object(_ data: Data, _ what: String) throws -> (String, JSON) {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { throw StreamError.broken("\(what): JSON with a byte-order mark") }
        guard let text = String(data: data, encoding: .utf8) else { throw StreamError.broken("\(what): JSON that is not UTF-8") }
        let v: JSON
        do { v = try JSON.parse(text) } catch { throw StreamError.broken("\(what): JSON that does not parse (\(error))") }
        guard v.objectValue != nil else { throw StreamError.broken("\(what): JSON that is not an object") }
        return (text, v)
    }

    static func name(_ t: Int) -> String {
        switch t {
        case hello, hostHello: "HELLO"
        case frame: "FRAME"
        case codecConfig: "CODEC_CONFIG"
        case imu: "IMU"
        case clockPing: "CLOCK_PING"
        case clockDone: "CLOCK_DONE"
        case status: "STATUS"
        case still: "STILL"
        case config: "CONFIG"
        case command: "COMMAND"
        case end, hostEnd: "END"
        case clockPong: "CLOCK_PONG"
        case keyFrame: "KEY_FRAME"
        case result: "RESULT"
        case cloud: "CLOUD"
        case stillRequest: "STILL_REQUEST"
        case commandAnswer: "COMMAND_ANSWER"
        case messages: "MESSAGES"
        case calibration: "CALIBRATION"
        case hostStatus: "HOST_STATUS"
        default: "type \(t)"
        }
    }

    // MARK: HELLO

    static func validStreamId(_ s: String) -> Bool {
        s.utf8.count == 12 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// A shot's, a recording's or a still's id: a letter or digit, then up to
    /// 79 of A-Z a-z 0-9 _ -.
    static func validId(_ s: String) -> Bool {
        func alnum(_ c: UInt8) -> Bool { (48...57).contains(c) || (65...90).contains(c) || (97...122).contains(c) }
        guard (1...80).contains(s.utf8.count), let first = s.utf8.first, alnum(first) else { return false }
        return s.utf8.allSatisfy { alnum($0) || $0 == 95 || $0 == 45 }
    }

    static func newStreamId() -> String { hex((0..<6).map { _ in UInt8.random(in: 0...255) }) }

    static func phoneHello(streamId: String, accepts: [Int] = phoneAccepts, extra: JSON) -> String {
        var o = JSON.obj([
            "schema": schema, "role": StreamSide.phone.role, "stream_id": streamId,
            "app": "easyscanner", "app_version": AppFiles.version, "accepts": accepts,
        ])
        for k in extra.objectValue?.keys ?? [] { o.put(k, extra.objectValue?[k]) }
        return o.text
    }

    static func refusalHello(_ why: String) -> String {
        JSON.obj(["schema": schema, "role": StreamSide.phone.role, "refused": why]).text
    }

    static func checkHello(_ text: String, from: StreamSide, streamId: String?) throws -> StreamHello {
        guard let o = try? JSON.parse(text), o.objectValue != nil else { throw StreamError.refusal("a HELLO that is not a JSON object") }
        if let why = o["refused"] { throw StreamError(kind: .refused, description: why.stringValue ?? why.text) }
        guard let s = o["schema"]?.stringValue else { throw StreamError.refusal("a HELLO without a schema; this side speaks \(schema)") }
        guard s == schema else { throw StreamError.refusal("schema \(s) is unknown; this side speaks \(schema)") }
        guard o["role"]?.stringValue == from.role else { throw StreamError.refusal("the HELLO's role is \(o["role"]?.text ?? "missing"), not \(from.role)") }
        guard let id = o["stream_id"]?.stringValue, validStreamId(id) else {
            throw StreamError.refusal("stream_id \(o["stream_id"]?.text ?? "null") is not 12 lower-case hex digits")
        }
        if let streamId, id != streamId { throw StreamError.refusal("stream_id \(id) is another stream's; this one is \(streamId)") }
        var accepts = Set<Int>()
        if o.has("accepts") {
            guard let a = o["accepts"]?.arrayValue else { throw StreamError.refusal("accepts is not a list of message types") }
            for v in a {
                guard let t = v.intValue, (0...255).contains(t) else { throw StreamError.refusal("accepts holds \(v.text), not a message type") }
                accepts.insert(Int(t))
            }
        }
        return StreamHello(text: text, streamId: id, accepts: accepts, body: o)
    }
}

/// Reads one side's messages off a connection.
final class StreamReader {
    private let read: (Int) throws -> Data
    private let from: StreamSide
    private(set) var skipped = 0

    /// - Parameter read: as many of the asked bytes as come before the end.
    init(from: StreamSide, read: @escaping (Int) throws -> Data) {
        self.from = from
        self.read = read
    }

    /// The next message, nil at an end between two of them.
    func next(maxLength: Int = .max) throws -> StreamMessage? {
        while true {
            let head = try read(4)
            if head.isEmpty { return nil }
            guard head.count == 4 else { throw ended }
            let length = Int(ByteReader(head).peekU32())
            guard length > 0 else { throw StreamError.broken("a message of length 0") }
            let most = min(StreamProtocol.maxStillLength, maxLength)
            guard length <= most else { throw StreamError.broken("a message of length \(length), over \(most)") }
            guard let t = try read(1).first else { throw ended }
            let type = Int(t)
            let ours = from.sends(type)
            let limit = min(ours ? StreamProtocol.maxLength(type) : StreamProtocol.maxLength, maxLength)
            guard length <= limit else { throw StreamError.broken("a message of type \(type) and length \(length), over \(limit)") }
            if !ours || !StreamProtocol.known(type) {
                var left = length - 1
                while left > 0 {
                    let d = try read(min(left, 64 * 1024))
                    if d.isEmpty { throw ended }
                    left -= d.count
                }
                skipped += 1
                continue
            }
            let payload = try read(length - 1)
            guard payload.count == length - 1 else { throw ended }
            if let m = try StreamProtocol.decode(type, payload) { return m }
            skipped += 1
        }
    }

    private var ended: StreamError { StreamError(kind: .ended, description: "the connection ended inside a message") }
}

/// Little-endian fields, appended.
struct ByteWriter {
    private(set) var data: Data

    init(capacity: Int = 0) { data = Data(capacity: capacity) }

    mutating func u8(_ v: UInt8) { data.append(v) }
    mutating func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    mutating func i64(_ v: Int64) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    mutating func f32(_ v: Float) { u32(v.bitPattern) }
    mutating func bytes(_ d: Data) { data.append(d) }
}

/// Little-endian fields, read in order. The caller has checked the length.
struct ByteReader {
    private let data: Data
    private var at: Int

    init(_ data: Data, at offset: Int = 0) {
        self.data = data
        at = data.startIndex + offset
    }

    func peekU32() -> UInt32 {
        UInt32(data[at]) | UInt32(data[at + 1]) << 8 | UInt32(data[at + 2]) << 16 | UInt32(data[at + 3]) << 24
    }

    mutating func u32() -> UInt32 {
        defer { at += 4 }
        return peekU32()
    }

    mutating func i64() -> Int64 {
        let low = UInt64(u32()), high = UInt64(u32())
        return Int64(bitPattern: low | high << 32)
    }

    mutating func f32() -> Float { Float(bitPattern: u32()) }

    mutating func floats(_ n: Int) -> [Float] {
        defer { at += 4 * n }
        return data[at..<at + 4 * n].withUnsafeBytes { raw in
            (0..<n).map { Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 4 * $0, as: UInt32.self))) }
        }
    }

    mutating func take(_ n: Int) -> Data {
        defer { at += n }
        return Data(data[at..<at + n])
    }

    mutating func rest() -> Data { take(data.endIndex - at) }
}
