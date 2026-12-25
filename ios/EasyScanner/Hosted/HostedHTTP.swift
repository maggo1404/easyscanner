import Foundation

// A small HTTP/1.1 server for the hosted mode (docs/HOSTED.md, "Transport"):
// a request line, headers, a body with a length, JSON and JPEG answers, files
// and one endless multipart stream. Connections are kept alive: a host holds
// one open, and a new one costs a Wi-Fi round trip.

/// One request as the handler sees it.
struct HostedRequest {
    var method: String
    /// The path without the query, percent-decoded.
    var path: String
    var query: [String: String]
    /// Header names in lower case.
    var headers: [String: String]
    var body: Data

    var text: String { String(decoding: body, as: UTF8.self) }
}

/// Where an endless answer writes; a write throws once the client is gone.
final class HostedOutput {
    private let socket: TCPSocket
    /// Since when a write has been standing, 0 while none is.
    fileprivate let since: Locked<Int64>

    fileprivate init(_ socket: TCPSocket, since: Locked<Int64>) {
        self.socket = socket
        self.since = since
    }

    func write(_ data: Data) throws {
        since.value = HostClock.ns()
        defer { since.value = 0 }
        try socket.write(data)
    }
}

/// What a handler answers.
enum HostedResponse {
    /// A whole answer with a known length.
    case bytes(status: Int, contentType: String, body: Data, headers: [(String, String)])
    /// An answer without an end: runs until the client goes away (the write
    /// throws) or `open` says no.
    case stream(contentType: String, write: (HostedOutput, () -> Bool) throws -> Void)
    /// A file, sent from the disk as it is read, with its length.
    case file(status: Int, contentType: String, url: URL, headers: [(String, String)])

    static func json(_ status: Int, _ value: JSON, headers: [(String, String)] = []) -> HostedResponse {
        .bytes(status: status, contentType: "application/json", body: Data(value.text.utf8), headers: headers)
    }

    static func error(_ status: Int, _ message: String) -> HostedResponse {
        json(status, JSON.obj(["error": message]))
    }
}

/// Hands every request to `handler`, each connection on a thread of its own.
/// A handler that throws answers 500; it never takes the server down.
///
/// Whoever is on the network can connect, so what one of them can cost is
/// bounded: only peers of the local network, at most `maxConnections` at a
/// time (the next is told 503 and closed), a request that has begun must be
/// whole within `requestTimeoutMs`, and a body takes memory only as it arrives.
final class HostedHTTPServer: @unchecked Sendable {
    static let idleTimeoutMs = 30_000
    static let requestTimeoutMs = 10_000
    /// A host holds a handful: its client's pool, a preview, the waits for stills.
    static let maxConnections = 32
    static let refuseDrainMs = 200
    static let streamWriteTimeoutMs = 10_000
    static let maxHead = 16 * 1024
    /// Bodies are small JSON objects.
    static let maxBody = 256 * 1024

    private struct BadRequest: Error { let message: String }

    private final class Conn: @unchecked Sendable {
        let socket: TCPSocket
        let writingSince = Locked<Int64>(0)
        init(_ socket: TCPSocket) { self.socket = socket }
    }

    private let listener: TCPListener
    private let on: ListenOn
    private let maxConnections: Int
    private let requestTimeoutMs: Int
    private let idleTimeoutMs: Int
    private let streamWriteTimeoutMs: Int
    private let handler: (HostedRequest) throws -> HostedResponse
    private let connections = Locked<[ObjectIdentifier: Conn]>([:])
    private let open = Locked(true)

    var port: Int { listener.port }

    init(port: Int,
         on: ListenOn = .automatic,
         maxConnections: Int = HostedHTTPServer.maxConnections,
         requestTimeoutMs: Int = HostedHTTPServer.requestTimeoutMs,
         idleTimeoutMs: Int = HostedHTTPServer.idleTimeoutMs,
         streamWriteTimeoutMs: Int = HostedHTTPServer.streamWriteTimeoutMs,
         handler: @escaping (HostedRequest) throws -> HostedResponse) throws {
        self.on = on
        listener = try TCPListener(port: port, on: on)
        self.maxConnections = maxConnections
        self.requestTimeoutMs = requestTimeoutMs
        self.idleTimeoutMs = idleTimeoutMs
        self.streamWriteTimeoutMs = streamWriteTimeoutMs
        self.handler = handler
        startThread("node-http") { [self] in accept() }
    }

    /// Stops listening and drops every connection, also a preview in full flow.
    func close() {
        open.value = false
        listener.close()
        let all = connections.with { c -> [Conn] in
            defer { c.removeAll() }
            return Array(c.values)
        }
        for c in all { c.socket.close() }
    }

    private func accept() {
        while open.value, let socket = listener.accept() {
            guard on.accepts(peer: socket.peer) else {
                socket.close()
                continue
            }
            dropStalledStreams()
            if connections.value.count >= maxConnections {
                refuse(socket)
                continue
            }
            let c = Conn(socket)
            connections.with { $0[ObjectIdentifier(c)] = c }
            startThread("node-http-connection") { [self] in serve(c) }
        }
    }

    /// One connection too many: told so, and closed.
    private func refuse(_ socket: TCPSocket) {
        do {
            try writeBytes(socket, status: 503, contentType: "application/json",
                           body: Data(JSON.obj(["error": "too many connections"]).text.utf8), headers: [], keepAlive: false, head: false)
        } catch {
            // it went away by itself
        }
        drain(socket)
        socket.close()
    }

    /// A socket closed over unread data is reset, and the reset can overtake
    /// the last answer: what the client sent is read away for a moment first.
    private func drain(_ socket: TCPSocket) {
        socket.finishWriting()
        socket.setReadTimeout(ms: Self.refuseDrainMs)
        var scrap = [UInt8](repeating: 0, count: 1024)
        let giveUp = HostClock.ns() + Int64(Self.refuseDrainMs) * 1_000_000
        while HostClock.ns() < giveUp {
            let n = (try? scrap.withUnsafeMutableBytes { try socket.read($0.baseAddress!, $0.count) }) ?? 0
            if n <= 0 { break }
        }
    }

    /// A viewer that stopped reading leaves its stream standing in a write.
    /// Looked for whenever somebody new connects: that is when the room matters.
    private func dropStalledStreams() {
        let now = HostClock.ns()
        let limit = Int64(streamWriteTimeoutMs) * 1_000_000
        let stalled = connections.with { all -> [Conn] in
            var out: [Conn] = []
            for (key, c) in all {
                let since = c.writingSince.value
                if since != 0, now - since > limit {
                    out.append(c)
                    all[key] = nil
                }
            }
            return out
        }
        for c in stalled { c.socket.close() }
    }

    private func serve(_ c: Conn) {
        let socket = c.socket
        defer {
            connections.with { $0[ObjectIdentifier(c)] = nil }
            socket.close()
        }
        let input = TCPSocket.Reader(socket)
        do {
            while open.value {
                let request: HostedRequest
                do {
                    guard let r = try read(socket, input) else { break }
                    request = r
                } catch let e as BadRequest {
                    try writeBytes(socket, status: 400, contentType: "application/json",
                                   body: Data(JSON.obj(["error": e.message]).text.utf8), headers: [], keepAlive: false, head: false)
                    drain(socket)
                    break
                }
                // a HEAD is its GET without the body
                let head = request.method == "HEAD"
                var seen = request
                if head { seen.method = "GET" }
                let response: HostedResponse
                do {
                    response = try handler(seen)
                } catch {
                    response = .error(500, "\(error)")
                }
                let keepAlive = request.headers["connection"]?.lowercased() != "close"
                switch response {
                case .bytes(let status, let type, let body, let headers):
                    try writeBytes(socket, status: status, contentType: type, body: body, headers: headers, keepAlive: keepAlive, head: head)
                case .file(let status, let type, let url, let headers):
                    if try !writeFile(socket, status: status, contentType: type, url: url, headers: headers, keepAlive: keepAlive, head: head) { return }
                case .stream(let type, let write):
                    try socket.write(Data("HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8))
                    if !head {
                        let out = HostedOutput(socket, since: c.writingSince)
                        let running = open
                        try write(out, { running.value && !socket.closed })
                    }
                    return
                }
                if !keepAlive { break }
            }
        } catch {
            // idle too long, or the client went away
        }
    }

    /// The next request, or nil when the client closed. An idle connection may
    /// wait `idleTimeoutMs`; once the first byte is there the whole request
    /// has `requestTimeoutMs`.
    private func read(_ socket: TCPSocket, _ input: TCPSocket.Reader) throws -> HostedRequest? {
        socket.setReadTimeout(ms: idleTimeoutMs)
        guard try input.peek() != nil else { return nil }
        socket.setReadTimeout(ms: requestTimeoutMs)
        let deadline = HostClock.ns() + Int64(requestTimeoutMs) * 1_000_000
        let slow = SocketError(kind: .timeout, description: "request too slow")

        var head: [UInt8] = []
        var tail: UInt32 = 0
        while tail != 0x0D0A_0D0A {
            guard let b = try input.byte() else { return nil }
            head.append(b)
            if head.count > Self.maxHead { throw BadRequest(message: "request head too large") }
            if HostClock.ns() > deadline { throw slow }
            tail = (tail << 8) | UInt32(b)
        }
        let text = String(bytes: head.dropLast(4), encoding: .isoLatin1) ?? ""
        let lines = text.components(separatedBy: "\r\n")
        let first = lines[0].components(separatedBy: " ")
        if first.count < 2 { throw BadRequest(message: "malformed request line") }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            headers[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        if headers["transfer-encoding"] != nil { throw BadRequest(message: "a body needs a Content-Length") }
        var length = 0
        // a length that is not a number would leave the body to be read as the next request
        if let value = headers["content-length"] {
            guard let n = Int(value) else { throw BadRequest(message: "malformed Content-Length") }
            length = n
        }
        if length < 0 || length > Self.maxBody { throw BadRequest(message: "body too large") }
        // memory as the body arrives, not as it is announced
        var body = Data()
        while body.count < length {
            guard let b = try input.byte() else { return nil }
            body.append(b)
            if HostClock.ns() > deadline { throw slow }
        }

        let target = first[1]
        var rawPath = target
        var query: [String: String] = [:]
        if let mark = target.firstIndex(of: "?") {
            rawPath = String(target[..<mark])
            for pair in target[target.index(after: mark)...].split(separator: "&") {
                let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let value = parts.count > 1 ? String(parts[1]) : ""
                query[try decode(String(parts[0]))] = try decode(value)
            }
        }
        return HostedRequest(method: first[0].uppercased(), path: try decode(rawPath), query: query, headers: headers, body: body)
    }

    private func decode(_ s: String) throws -> String {
        guard let out = s.replacingOccurrences(of: "+", with: " ").removingPercentEncoding else {
            throw BadRequest(message: "malformed percent-encoding")
        }
        return out
    }

    private func header(_ status: Int, _ contentType: String, _ length: Int64, _ headers: [(String, String)], _ keepAlive: Bool) -> Data {
        var s = "HTTP/1.1 \(status) \(Self.reason(status))\r\nContent-Type: \(contentType)\r\nContent-Length: \(length)\r\n"
        for (k, v) in headers { s += "\(k): \(v)\r\n" }
        s += keepAlive ? "Connection: keep-alive\r\n\r\n" : "Connection: close\r\n\r\n"
        return Data(s.utf8)
    }

    private func writeBytes(_ socket: TCPSocket, status: Int, contentType: String, body: Data, headers: [(String, String)], keepAlive: Bool, head: Bool) throws {
        var out = header(status, contentType, Int64(body.count), headers, keepAlive)
        if !head { out.append(body) }
        try socket.write(out)
    }

    /// The file as it is now, with its length. False when it shrank while it
    /// was sent: the connection must go, so the client sees a short body.
    private func writeFile(_ socket: TCPSocket, status: Int, contentType: String, url: URL, headers: [(String, String)], keepAlive: Bool, head: Bool) throws -> Bool {
        let file: FileHandle
        let length: UInt64
        do {
            file = try FileHandle(forReadingFrom: url)
            length = try file.seekToEnd()
            try file.seek(toOffset: 0)
        } catch {
            try writeBytes(socket, status: 404, contentType: "application/json",
                           body: Data(JSON.obj(["error": "\(url.lastPathComponent) is gone"]).text.utf8), headers: [], keepAlive: keepAlive, head: head)
            return true
        }
        defer { try? file.close() }
        try socket.write(header(status, contentType, Int64(length), headers, keepAlive))
        if head { return true }
        var left = Int64(length)
        while left > 0 {
            guard let chunk = try file.read(upToCount: Int(min(left, 256 * 1024))), !chunk.isEmpty else { return false }
            try socket.write(chunk)
            left -= Int64(chunk.count)
        }
        return true
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: "OK"
        case 201: "Created"
        case 202: "Accepted"
        case 400: "Bad Request"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 409: "Conflict"
        case 500: "Internal Server Error"
        case 501: "Not Implemented"
        case 502: "Bad Gateway"
        case 503: "Service Unavailable"
        case 504: "Gateway Timeout"
        case 507: "Insufficient Storage"
        default: "Status"
        }
    }
}
