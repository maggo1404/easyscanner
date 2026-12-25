import Foundation

struct ClockError: Error, CustomStringConvertible { let description: String }

/// One question to the PC's clock: phone, PC, PC, phone.
struct ClockExchange {
    let t1Ns: Int64
    let t2Us: Int64
    let t3Us: Int64
    let t4Ns: Int64
    let boot: Int64?

    var delayNs: Int64 { (t4Ns - t1Ns) - (t3Us - t2Us) * 1000 }

    var line: String {
        "{\"k\":\"x\",\"t1_ns\":\(t1Ns),\"t2_us\":\(t2Us),\"t3_us\":\(t3Us),\"t4_ns\":\(t4Ns)" + (boot.map { ",\"boot\":\($0)" } ?? "") + "}"
    }

    static func parse(_ body: Data, t1Ns: Int64, t4Ns: Int64) throws -> ClockExchange {
        guard let o = try? JSON.parse(body), o.objectValue != nil else { throw ClockError(description: "the answer is not a JSON object") }
        func whole(_ key: String) throws -> Int64 {
            guard let v = o[key] else { throw ClockError(description: "the answer has no \(key)") }
            guard let i = v.intValue else { throw ClockError(description: "\(key) is not an integer: \(v.text)") }
            return i
        }
        return ClockExchange(t1Ns: t1Ns, t2Us: try whole("t2_us"), t3Us: try whole("t3_us"), t4Ns: t4Ns, boot: o["boot"] == nil ? nil : try whole("boot"))
    }

    /// Asks the clock at an `http://` URL on the local network, over a
    /// connection of its own so that only the question's way is timed.
    static func ask(_ url: String) throws -> ClockExchange {
        guard let u = URLComponents(string: url), let host = u.host else { throw ClockError(description: "\(url) is no URL") }
        let port = u.port ?? 80
        let s: TCPSocket
        do {
            s = try TCPSocket.connect(ip: host.hasSuffix(".local") || host == "localhost" ? try LocalAddress.resolve(host) : host, port: port, timeoutMs: 2500)
        } catch {
            throw ClockError(description: "cannot reach \(url) (\(error))")
        }
        defer { s.close() }
        s.setReadTimeout(ms: 3000)
        let path = (u.percentEncodedPath.isEmpty ? "/" : u.percentEncodedPath) + (u.percentEncodedQuery.map { "?" + $0 } ?? "")
        let request = "GET \(path) HTTP/1.1\r\nHost: \(host):\(port)\r\nAccept: application/json\r\nConnection: close\r\n\r\n"
        var answer = Data()
        let t1 = HostClock.ns()
        var t4 = t1
        do {
            try s.write(Data(request.utf8))
            var buf = [UInt8](repeating: 0, count: 8192)
            var need = Int.max
            while answer.count < need {
                let n = try buf.withUnsafeMutableBytes { try s.read($0.baseAddress!, $0.count) }
                t4 = HostClock.ns()
                if n == 0 { break }
                answer.append(contentsOf: buf[0..<n])
                guard answer.count <= 64 * 1024 else { throw ClockError(description: "answer too large") }
                guard t4 - t1 < 3_000_000_000 else { throw ClockError(description: "the answer did not finish in time") }
                if need == .max, let end = answer.range(of: Data("\r\n\r\n".utf8)) {
                    let head = String(decoding: answer[..<end.lowerBound], as: UTF8.self).lowercased()
                    if let l = head.split(separator: "\r\n").first(where: { $0.hasPrefix("content-length:") }), let n = Int(l.dropFirst(15).trimmingCharacters(in: .whitespaces)) {
                        need = end.upperBound + n
                    }
                }
            }
        } catch {
            throw ClockError(description: "the clock at \(url): \(error)")
        }
        guard let end = answer.range(of: Data("\r\n\r\n".utf8)) else { throw ClockError(description: "the clock at \(url) gave no answer") }
        let status = String(decoding: answer.prefix(64), as: UTF8.self).split(separator: " ").dropFirst().first ?? ""
        guard status == "200" else { throw ClockError(description: "the clock at \(url) answered HTTP \(status)") }
        do {
            return try parse(Data(answer[end.upperBound...]), t1Ns: t1, t4Ns: t4)
        } catch {
            throw ClockError(description: "the clock at \(url): \(error)")
        }
    }
}

/// clock_NNNN.jsonl, one exchange a line.
final class ClockLog: @unchecked Sendable {
    private let dir: URL
    private let fileNs: Int64
    private let lock = NSLock()
    private var out: FileHandle?
    private var part: URL?
    private var openedNs: Int64 = 0
    private var shut = false
    private var done = 0
    private var count: Int64 = 0
    private var delay: Int64?

    init(dir: URL, fileNs: Int64) {
        self.dir = dir
        self.fileNs = fileNs
    }

    var files: Int { lock.withLock { done } }
    var exchanges: Int64 { lock.withLock { count } }
    var lastDelayNs: Int64? { lock.withLock { delay } }
    var closed: Bool { lock.withLock { shut } }

    func add(_ x: ClockExchange) throws {
        try lock.withLock {
            guard !shut else { return }
            if out != nil, x.t4Ns - openedNs >= fileNs { try finish() }
            if out == nil {
                let f = dir.appending(path: FilmFiles.partName(FilmFiles.name("clock", done + 1, "jsonl")))
                try Data().write(to: f)
                out = try FileHandle(forWritingTo: f)
                part = f
                openedNs = x.t4Ns
            }
            try out?.write(contentsOf: Data((x.line + "\n").utf8))
            count += 1
            delay = x.delayNs
        }
    }

    func rotateIfDue(_ now: Int64) throws { try lock.withLock { if out != nil, now - openedNs >= fileNs { try finish() } } }

    func close() throws {
        try lock.withLock {
            shut = true
            try finish()
        }
    }

    private func finish() throws {
        guard let o = out, let f = part else { return }
        out = nil
        part = nil
        try o.close()
        try FilmFiles.publish(f, FilmFiles.name("clock", done + 1, "jsonl"))
        done += 1
    }
}

/// Asks the PC's clock ten times a second, at the start faster.
final class ClockLogger: @unchecked Sendable {
    private let log: ClockLog
    private let exchange: () throws -> ClockExchange
    private let running = Locked(true)
    private let ended = Latch()
    private var burst = 20
    let failed = Locked<Int64>(0)
    let lastError = Locked<String?>(nil)
    let fatal = Locked<String?>(nil)

    init(log: ClockLog, exchange: @escaping () throws -> ClockExchange) {
        self.log = log
        self.exchange = exchange
        startThread("clock-exchanges") { [self] in
            while running.value {
                let began = HostClock.ns()
                once()
                let wait = Double(burst > 0 ? 25 : 100) / 1000 - Double(HostClock.ns() - began) / 1e9
                if wait > 0 { Thread.sleep(forTimeInterval: wait) }
            }
            ended.fire()
        }
    }

    func stop() {
        running.value = false
        ended.wait(ms: 5000)
        if fatal.value == nil, !log.closed { once() }
    }

    private func once() {
        if burst > 0 { burst -= 1 }
        do {
            let x: ClockExchange
            do {
                x = try exchange()
            } catch {
                failed.with { $0 += 1 }
                lastError.value = "\(error)"
                try log.rotateIfDue(HostClock.ns())
                return
            }
            try log.add(x)
            lastError.value = nil
        } catch {
            let why = "the clock log cannot be written (\(error))"
            fatal.value = why
            lastError.value = why
            running.value = false
        }
    }
}
