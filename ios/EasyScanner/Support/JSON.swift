import Foundation

/// A JSON value that keeps whole numbers whole (a timestamp in nanoseconds
/// does not fit a Double) and keeps the order of an object's keys.
enum JSON: Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSON])
    case object(JSONObject)

    /// An object from its pairs. A `nil` is written as `null`.
    static func obj(_ pairs: KeyValuePairs<String, (any JSONConvertible)?>) -> JSON {
        var o = JSONObject()
        for (k, v) in pairs { o[k] = v?.json ?? .null }
        return .object(o)
    }

    static func list(_ values: [any JSONConvertible]) -> JSON { .array(values.map(\.json)) }

    // MARK: Reading

    var isNull: Bool { self == .null }
    var objectValue: JSONObject? { if case .object(let o) = self { o } else { nil } }
    var arrayValue: [JSON]? { if case .array(let a) = self { a } else { nil } }
    var stringValue: String? { if case .string(let s) = self { s } else { nil } }
    var boolValue: Bool? { if case .bool(let b) = self { b } else { nil } }
    /// A whole number written as one: 1.0 is not.
    var intValue: Int64? { if case .int(let i) = self { i } else { nil } }
    var doubleValue: Double? {
        switch self {
        case .int(let i): Double(i)
        case .double(let d): d
        default: nil
        }
    }

    /// The value of a key, or nil where there is none, it is null or this is
    /// no object. Setting makes an object of anything else.
    subscript(key: String) -> JSON? {
        get {
            guard let v = objectValue?[key], !v.isNull else { return nil }
            return v
        }
        set {
            var o = objectValue ?? JSONObject()
            o[key] = newValue
            self = .object(o)
        }
    }

    /// Whether the key is there, null or not.
    func has(_ key: String) -> Bool { objectValue?[key] != nil }

    mutating func put(_ key: String, _ value: (any JSONConvertible)?) { self[key] = value?.json ?? .null }
    mutating func remove(_ key: String) { self[key] = nil }

    func string(_ key: String, _ fallback: String = "") -> String { self[key]?.stringValue ?? fallback }
    func double(_ key: String) -> Double? { self[key]?.doubleValue }
    func int(_ key: String) -> Int64? {
        guard let v = self[key] else { return nil }
        if let i = v.intValue { return i }
        guard let d = v.doubleValue, d.isFinite, abs(d) < 9e18 else { return nil }
        return Int64(d)
    }

    // MARK: Writing

    var text: String {
        var s = ""
        write(to: &s, indent: nil)
        return s
    }

    var prettyText: String {
        var s = ""
        write(to: &s, indent: 0)
        return s
    }

    private func write(to s: inout String, indent: Int?) {
        switch self {
        case .null: s += "null"
        case .bool(let b): s += b ? "true" : "false"
        case .int(let i): s += String(i)
        case .double(let d): s += d.isFinite ? "\(d)" : "null"
        case .string(let t): JSON.quote(t, to: &s)
        case .array(let a):
            s += "["
            for (i, v) in a.enumerated() {
                if i > 0 { s += "," }
                v.write(to: &s, indent: indent.map { $0 + 1 })
            }
            s += "]"
        case .object(let o):
            s += "{"
            for (i, k) in o.keys.enumerated() {
                if i > 0 { s += "," }
                if let indent { s += "\n" + String(repeating: "  ", count: indent + 1) }
                JSON.quote(k, to: &s)
                s += indent == nil ? ":" : ": "
                (o[k] ?? .null).write(to: &s, indent: indent.map { $0 + 1 })
            }
            if let indent, !o.keys.isEmpty { s += "\n" + String(repeating: "  ", count: indent) }
            s += "}"
        }
    }

    static func quote(_ t: String) -> String {
        var s = ""
        quote(t, to: &s)
        return s
    }

    private static func quote(_ t: String, to s: inout String) {
        s += "\""
        for u in t.unicodeScalars {
            switch u {
            case "\"": s += "\\\""
            case "\\": s += "\\\\"
            case "\n": s += "\\n"
            case "\r": s += "\\r"
            case "\t": s += "\\t"
            default:
                if u.value < 0x20 { s += String(format: "\\u%04x", u.value) } else { s.unicodeScalars.append(u) }
            }
        }
        s += "\""
    }

    // MARK: Parsing

    struct ParseError: Error, CustomStringConvertible {
        let description: String
    }

    static func parse(_ text: String) throws -> JSON {
        var text = text
        return try text.withUTF8 { try parse(bytes: $0) }
    }

    /// Exactly one value, in UTF-8 without a byte-order mark.
    static func parse(_ data: Data) throws -> JSON {
        guard String(data: data, encoding: .utf8) != nil else { throw ParseError(description: "not UTF-8") }
        return try [UInt8](data).withUnsafeBufferPointer { try parse(bytes: $0) }
    }

    private static func parse(bytes: UnsafeBufferPointer<UInt8>) throws -> JSON {
        var p = Parser(b: bytes)
        let v = try p.value(depth: 0)
        p.space()
        guard p.i == bytes.count else { throw ParseError(description: "more than one JSON value") }
        return v
    }

    private struct Parser {
        let b: UnsafeBufferPointer<UInt8>
        var i = 0

        func fail(_ why: String) -> ParseError { ParseError(description: "\(why) at \(i)") }

        mutating func space() {
            while i < b.count, b[i] == 0x20 || b[i] == 0x0A || b[i] == 0x0D || b[i] == 0x09 { i += 1 }
        }

        mutating func value(depth: Int) throws -> JSON {
            guard depth < 64 else { throw fail("nested too deeply") }
            space()
            guard i < b.count else { throw fail("no value") }
            switch b[i] {
            case UInt8(ascii: "{"):
                i += 1
                var o = JSONObject()
                space()
                if i < b.count, b[i] == UInt8(ascii: "}") { i += 1; return .object(o) }
                while true {
                    space()
                    let k = try string()
                    space()
                    try expect(UInt8(ascii: ":"))
                    o[k] = try value(depth: depth + 1)
                    space()
                    guard i < b.count else { throw fail("an object without an end") }
                    if b[i] == UInt8(ascii: ",") { i += 1; continue }
                    try expect(UInt8(ascii: "}"))
                    return .object(o)
                }
            case UInt8(ascii: "["):
                i += 1
                var a: [JSON] = []
                space()
                if i < b.count, b[i] == UInt8(ascii: "]") { i += 1; return .array(a) }
                while true {
                    a.append(try value(depth: depth + 1))
                    space()
                    guard i < b.count else { throw fail("an array without an end") }
                    if b[i] == UInt8(ascii: ",") { i += 1; continue }
                    try expect(UInt8(ascii: "]"))
                    return .array(a)
                }
            case UInt8(ascii: "\""): return .string(try string())
            case UInt8(ascii: "t"): try word("true"); return .bool(true)
            case UInt8(ascii: "f"): try word("false"); return .bool(false)
            case UInt8(ascii: "n"): try word("null"); return .null
            default: return try number()
            }
        }

        mutating func expect(_ c: UInt8) throws {
            guard i < b.count, b[i] == c else { throw fail("no \(Character(UnicodeScalar(c)))") }
            i += 1
        }

        mutating func word(_ w: String) throws {
            for c in w.utf8 { try expect(c) }
        }

        mutating func number() throws -> JSON {
            let start = i
            var whole = true
            if i < b.count, b[i] == UInt8(ascii: "-") { i += 1 }
            while i < b.count {
                switch b[i] {
                case UInt8(ascii: "0")...UInt8(ascii: "9"): i += 1
                case UInt8(ascii: "."), UInt8(ascii: "e"), UInt8(ascii: "E"), UInt8(ascii: "+"), UInt8(ascii: "-"):
                    whole = false
                    i += 1
                default:
                    return try number(start, whole)
                }
            }
            return try number(start, whole)
        }

        private func number(_ start: Int, _ whole: Bool) throws -> JSON {
            let t = String(decoding: b[start..<i], as: UTF8.self)
            if whole, let v = Int64(t) { return .int(v) }
            guard let last = t.utf8.last, last >= UInt8(ascii: "0"), last <= UInt8(ascii: "9"), let d = Double(t) else { throw fail("no JSON value") }
            return .double(d)
        }

        mutating func string() throws -> String {
            try expect(UInt8(ascii: "\""))
            var out: [UInt8] = []
            while i < b.count {
                let c = b[i]
                i += 1
                switch c {
                case UInt8(ascii: "\""): return String(decoding: out, as: UTF8.self)
                case UInt8(ascii: "\\"):
                    guard i < b.count else { throw fail("a string without an end") }
                    let e = b[i]
                    i += 1
                    switch e {
                    case UInt8(ascii: "n"): out.append(0x0A)
                    case UInt8(ascii: "r"): out.append(0x0D)
                    case UInt8(ascii: "t"): out.append(0x09)
                    case UInt8(ascii: "b"): out.append(0x08)
                    case UInt8(ascii: "f"): out.append(0x0C)
                    case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): out.append(e)
                    case UInt8(ascii: "u"):
                        var u = UInt32(try hex4())
                        if (0xD800..<0xDC00).contains(u), i + 1 < b.count, b[i] == UInt8(ascii: "\\"), b[i + 1] == UInt8(ascii: "u") {
                            i += 2
                            let low = UInt32(try hex4())
                            u = (0xDC00..<0xE000).contains(low) ? 0x10000 + ((u - 0xD800) << 10) + (low - 0xDC00) : 0xFFFD
                        }
                        out.append(contentsOf: String(UnicodeScalar(u) ?? "\u{FFFD}").utf8)
                    default: throw fail("an unknown escape")
                    }
                case 0..<0x20: throw fail("a control character in a string")
                default: out.append(c)
                }
            }
            throw fail("a string without an end")
        }

        mutating func hex4() throws -> UInt16 {
            guard i + 4 <= b.count, let v = UInt16(String(decoding: b[i..<i + 4], as: UTF8.self), radix: 16) else { throw fail("a bad \\u escape") }
            i += 4
            return v
        }
    }
}

/// The pairs of a JSON object in the order they were written.
struct JSONObject: Equatable {
    private(set) var keys: [String] = []
    private var values: [String: JSON] = [:]

    subscript(key: String) -> JSON? {
        get { values[key] }
        set {
            if let newValue {
                if values.updateValue(newValue, forKey: key) == nil { keys.append(key) }
            } else if values.removeValue(forKey: key) != nil {
                keys.removeAll { $0 == key }
            }
        }
    }
}

protocol JSONConvertible {
    var json: JSON { get }
}

extension JSON: JSONConvertible { var json: JSON { self } }
extension Int: JSONConvertible { var json: JSON { .int(Int64(self)) } }
extension Int32: JSONConvertible { var json: JSON { .int(Int64(self)) } }
extension Int64: JSONConvertible { var json: JSON { .int(self) } }
extension UInt32: JSONConvertible { var json: JSON { .int(Int64(self)) } }
extension Double: JSONConvertible { var json: JSON { isFinite ? .double(self) : .null } }
/// Through its shortest text: 0.1 stays 0.1.
extension Float: JSONConvertible { var json: JSON { isFinite ? .double(Double("\(self)") ?? Double(self)) : .null } }
extension Bool: JSONConvertible { var json: JSON { .bool(self) } }
extension String: JSONConvertible { var json: JSON { .string(self) } }
extension Array: JSONConvertible where Element: JSONConvertible { var json: JSON { .array(map(\.json)) } }
