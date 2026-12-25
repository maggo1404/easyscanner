import Foundation

/// A stream that waits for its host: the hosted mode's side.
final class HostedStream: @unchecked Sendable {
    let session: StreamSession
    private let listener: TCPListener
    private let handshakes = Locked(0)

    private static let maxHandshakes = 4

    init(session: StreamSession, listener: TCPListener) {
        self.session = session
        self.listener = listener
    }

    func start() {
        session.onClose { [listener] in listener.close() }
        startThread("stream-accept") { [self] in accept() }
        startThread("stream-idle", qos: .utility) { [self] in watch() }
    }

    func close(_ reason: String = "") {
        session.end(reason)
        listener.close()
    }

    private func accept() {
        while !session.isClosed, let socket = listener.accept() {
            let taken = handshakes.with { n -> Bool in
                guard n < Self.maxHandshakes else { return false }
                n += 1
                return true
            }
            guard taken else {
                socket.close()
                continue
            }
            startThread("stream-read") { [self] in
                session.serve(socket, opener: false) { handshakes.with { $0 -= 1 } }
            }
        }
    }

    private func watch() {
        var lastHost = HostClock.ns()
        while !session.awaitClosed(ms: 250) {
            let now = HostClock.ns()
            if session.connected {
                lastHost = now
            } else if now - lastHost >= session.timing.giveUpMs * 1_000_000 {
                session.abandon("no host for \(Double(session.timing.giveUpMs) / 1000) s")
                return
            }
        }
    }
}

/// A stream that dials its host and dials again: the phone-led side.
final class StreamClient: @unchecked Sendable {
    static let defaultPort = 8090

    let session: StreamSession
    let host: String
    let port: Int

    init(session: StreamSession, host: String, port: Int) {
        self.session = session
        self.host = host
        self.port = port
    }

    static func refusal(host: String, port: Int) -> String? {
        if host.trimmingCharacters(in: .whitespaces).isEmpty { return "no PC address is set" }
        if !LocalAddress.isLocal(host) { return "\(host) is not a host on the local network" }
        return (1...65535).contains(port) ? nil : "port \(port)"
    }

    /// `host` or `host:port`.
    static func parse(_ text: String) -> (host: String, port: Int)? {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard let host = parts.first.map(String.init), LocalAddress.isLocal(host) else { return nil }
        guard parts.count == 2 else { return (host, defaultPort) }
        guard (1...5).contains(parts[1].count), parts[1].utf8.allSatisfy({ (48...57).contains($0) }), let p = Int(parts[1]), (1...65535).contains(p) else { return nil }
        return (host, p)
    }

    func start() { startThread("stream-connect") { [self] in run() } }

    private func run() {
        let t = session.timing
        var downSince = HostClock.ns()
        while !session.isClosed {
            let before = session.connections
            var why: String?
            do {
                let ip = host.lowercased().hasSuffix(".local") || host.lowercased() == "localhost" ? try LocalAddress.resolve(host) : host
                why = session.serve(try TCPSocket.connect(ip: ip, port: port, timeoutMs: t.connectTimeoutMs), opener: true)
            } catch {
                why = "cannot reach \(host):\(port) (\(error))"
            }
            if session.isClosed { return }
            let now = HostClock.ns()
            if session.connections != before { downSince = now }
            if now - downSince >= t.giveUpMs * 1_000_000 {
                session.abandon("no connection to the host at \(host):\(port) for \(Double(t.giveUpMs) / 1000) s: \(why ?? "lost")")
                return
            }
            _ = session.awaitClosed(ms: t.reconnectMs)
        }
    }
}
