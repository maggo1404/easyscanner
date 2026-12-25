import Foundation

struct SocketError: Error, CustomStringConvertible {
    enum Kind { case timeout, closed, other }
    var kind = Kind.other
    let description: String

    static func last(_ what: String) -> SocketError {
        let e = errno
        return SocketError(kind: e == EAGAIN || e == EWOULDBLOCK || e == ETIMEDOUT ? .timeout : .other, description: "\(what): \(String(cString: strerror(e)))")
    }
}

/// A TCP connection with blocking calls, for a thread of its own on each
/// side. `close` wakes both; the descriptor itself goes with the object, so
/// that no thread ever touches one that was given out again.
final class TCPSocket: @unchecked Sendable {
    private let fd: Int32
    private let isClosed = Locked(false)
    let peer: String

    init(fd: Int32, peer: String = "") {
        self.fd = fd
        self.peer = peer
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    deinit { Darwin.close(fd) }

    var closed: Bool { isClosed.value }

    func close() {
        let first = isClosed.with { c -> Bool in
            defer { c = true }
            return !c
        }
        if first { shutdown(fd, SHUT_RDWR) }
    }

    func finishWriting() { shutdown(fd, SHUT_WR) }

    func setSendBuffer(_ bytes: Int32) {
        var n = bytes
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &n, socklen_t(MemoryLayout<Int32>.size))
    }

    /// 0: a read waits for ever.
    func setReadTimeout(ms: Int) {
        var t = timeval(tv_sec: ms / 1000, tv_usec: Int32(ms % 1000) * 1000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &t, socklen_t(MemoryLayout<timeval>.size))
    }

    /// The bytes read, 0 at the end of the connection.
    func read(_ p: UnsafeMutableRawPointer, _ n: Int) throws -> Int {
        while true {
            if closed { throw SocketError(kind: .closed, description: "the connection was closed") }
            let r = Darwin.read(fd, p, n)
            if r >= 0 { return r }
            if errno == EINTR { continue }
            throw SocketError.last("read")
        }
    }

    func write(_ data: Data) throws {
        try data.withUnsafeBytes { raw in
            var at = 0
            while at < raw.count {
                if closed { throw SocketError(kind: .closed, description: "the connection was closed") }
                let r = Darwin.write(fd, raw.baseAddress! + at, raw.count - at)
                if r > 0 { at += r; continue }
                if errno == EINTR { continue }
                throw SocketError.last("write")
            }
        }
    }

    /// Connects to an IPv4 address.
    static func connect(ip: String, port: Int, timeoutMs: Int) throws -> TCPSocket {
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = in_port_t(UInt16(port)).bigEndian
        guard inet_pton(AF_INET, ip, &a.sin_addr) == 1 else { throw SocketError(description: "\(ip) is not an IPv4 address") }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketError.last("socket") }
        let s = TCPSocket(fd: fd, peer: "\(ip):\(port)")
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let r = withUnsafePointer(to: &a) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if r != 0 {
            guard errno == EINPROGRESS else { throw SocketError.last("connect") }
            var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&p, 1, Int32(timeoutMs)) > 0 else { throw SocketError(kind: .timeout, description: "connection timed out") }
            var e: Int32 = 0
            var n = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &e, &n)
            guard e == 0 else { throw SocketError(description: String(cString: strerror(e))) }
        }
        _ = fcntl(fd, F_SETFL, flags)
        return s
    }

    /// Buffered reading of whole pieces.
    final class Reader {
        private let socket: TCPSocket
        private var buf = [UInt8](repeating: 0, count: 64 * 1024)
        private var from = 0
        private var to = 0

        init(_ socket: TCPSocket) { self.socket = socket }

        /// One byte, nil at the end.
        func byte() throws -> UInt8? {
            if from == to, try !fill() { return nil }
            defer { from += 1 }
            return buf[from]
        }

        func peek() throws -> UInt8? {
            if from == to, try !fill() { return nil }
            return buf[from]
        }

        private func fill() throws -> Bool {
            from = 0
            to = 0
            to = try buf.withUnsafeMutableBytes { try socket.read($0.baseAddress!, $0.count) }
            return to > 0
        }

        /// As many of `n` bytes as come before the end.
        func upTo(_ n: Int) throws -> Data {
            var out = Data()
            out.reserveCapacity(min(n, 4 << 20))
            while out.count < n {
                if from == to, try !fill() { break }
                let k = min(n - out.count, to - from)
                out.append(contentsOf: buf[from..<from + k])
                from += k
            }
            return out
        }
    }
}

/// A listening socket for the local network. It is bound to every address, so
/// that it lives on when the phone's own changes, but takes only connections
/// made to the address of `LocalAddress.own()` (or from the phone itself):
/// nothing that comes over a VPN or the cellular network.
final class TCPListener: @unchecked Sendable {
    private let lock = NSLock()
    private let fd: Int32
    private var closed = false
    let port: Int

    init(port: Int, backlog: Int32 = 16) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketError.last("socket") }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = in_port_t(UInt16(port)).bigEndian
        a.sin_addr.s_addr = INADDR_ANY
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &a) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, size) }
        }
        guard bound == 0, listen(fd, backlog) == 0 else {
            let e = SocketError.last("port \(port)")
            Darwin.close(fd)
            throw e
        }
        _ = withUnsafeMutablePointer(to: &a) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
        }
        self.fd = fd
        self.port = Int(UInt16(bigEndian: a.sin_port))
    }

    deinit { close() }

    func close() {
        lock.withLock {
            guard !closed else { return }
            closed = true
            Darwin.close(fd)
        }
    }

    /// The next connection, or nil once the listener was closed.
    func accept() -> TCPSocket? {
        while true {
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let n = poll(&p, 1, 100)
            lock.lock()
            if closed { lock.unlock(); return nil }
            guard n > 0 else { lock.unlock(); continue }
            var a = sockaddr_in()
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let c = withUnsafeMutablePointer(to: &a) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(fd, $0, &size) }
            }
            lock.unlock()
            if c >= 0 {
                if Self.wanted(c) { return TCPSocket(fd: c, peer: LocalAddress.text(a.sin_addr)) }
                Darwin.close(c)
                continue
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    /// The connection was made to the phone's address on the local network.
    private static func wanted(_ connection: Int32) -> Bool {
        var a = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let r = withUnsafeMutablePointer(to: &a) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(connection, $0, &size) }
        }
        guard r == 0 else { return false }
        let to = LocalAddress.text(a.sin_addr)
        return to.hasPrefix("127.") || to == LocalAddress.own()
    }
}

/// Which hosts are on the local network: private and link-local IPv4
/// addresses, localhost and `.local` names. Nothing else is ever dialled.
enum LocalAddress {
    static func isLocal(_ host: String) -> Bool {
        let h = host.lowercased()
        let parts = h.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count == 4, parts.allSatisfy({ (1...3).contains($0.count) && $0.utf8.allSatisfy { (48...57).contains($0) } }) {
            let o = parts.compactMap { Int($0) }
            if o.contains(where: { $0 > 255 }) || parts.contains(where: { $0.count > 1 && $0.first == "0" }) { return false }
            return o[0] == 10 || o[0] == 127 || (o[0] == 172 && (16...31).contains(o[1])) || (o[0] == 192 && o[1] == 168) || (o[0] == 169 && o[1] == 254)
        }
        if h == "localhost" { return true }
        guard h.hasSuffix(".local") else { return false }
        return h.dropLast(6).split(separator: ".", omittingEmptySubsequences: false).allSatisfy(isLabel)
    }

    private static func isLabel(_ s: Substring) -> Bool {
        func alnum(_ c: UInt8) -> Bool { (97...122).contains(c) || (48...57).contains(c) }
        guard let first = s.utf8.first, let last = s.utf8.last, alnum(first), alnum(last) else { return false }
        return s.utf8.allSatisfy { alnum($0) || $0 == 45 }
    }

    /// The text back if it is an `http://` URL of a host on the local network.
    static func httpURL(_ text: String) -> String? {
        guard text.lowercased().hasPrefix("http://"), text.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F }) else { return nil }
        let rest = text.dropFirst(7)
        guard !rest.contains("#") else { return nil }
        let authority = rest.prefix { $0 != "/" && $0 != "?" }
        guard !authority.contains("@") else { return nil }
        let split = authority.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        if split.count == 2 {
            let port = split[1]
            guard (1...5).contains(port.count), port.utf8.allSatisfy({ (48...57).contains($0) }), let p = Int(port), (1...65535).contains(p) else { return nil }
        }
        return isLocal(String(split.first ?? "")) ? text : nil
    }

    static func text(_ a: in_addr) -> String {
        var a = a
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &a, &buf, socklen_t(INET_ADDRSTRLEN))
        return String(cString: buf)
    }

    /// The local IPv4 address of a host.
    static func resolve(_ host: String) throws -> String {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        let r = getaddrinfo(host, nil, &hints, &list)
        guard r == 0 else { throw SocketError(description: "cannot resolve \(host) (\(String(cString: gai_strerror(r))))") }
        defer { freeaddrinfo(list) }
        var at = list
        while let i = at {
            if let sa = i.pointee.ai_addr {
                let ip = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { text($0.pointee.sin_addr) }
                if isLocal(ip) { return ip }
            }
            at = i.pointee.ai_next
        }
        throw SocketError(description: "\(host) does not resolve to an IPv4 address on the local network")
    }

    /// The phone's own address on Wi-Fi (or on a cable or its own hotspot).
    static func own() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var found: [String: String] = [:]
        var at = list
        while let i = at {
            defer { at = i.pointee.ifa_next }
            guard let sa = i.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let flags = Int32(i.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            let ip = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { text($0.pointee.sin_addr) }
            let name = String(cString: i.pointee.ifa_name)
            if isLocal(ip), found[name] == nil { found[name] = ip }
        }
        if let wifi = found["en0"], !wifi.hasPrefix("169.254.") { return wifi }
        return found.filter { $0.key.hasPrefix("en") || $0.key.hasPrefix("bridge") }.sorted { $0.key < $1.key }.first?.value
    }
}
