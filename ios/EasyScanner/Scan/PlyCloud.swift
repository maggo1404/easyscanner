import Foundation
import simd

struct PlyError: Error, CustomStringConvertible, LocalizedError {
    let description: String
    var errorDescription: String? { description }

    init(_ description: String) { self.description = description }
}

/// A point cloud of the viewer: read from a PLY as the engine writes it
/// (binary little-endian, float x y z, uchar red green blue), tolerant of
/// ascii, other property orders, types and extra properties, or made from a
/// stream's live dots. Larger clouds are thinned by a stride.
struct PlyCloud {
    /// Points looked at for the bounds and the height range.
    static let sample = 20_000
    private static let grey = SIMD4<UInt8>(0xB0, 0xB0, 0xB0, 255)
    private static let maxHeader = 64 * 1024
    private static let maxAsciiLine = 4096

    /// Tells one cloud from another; the viewer uploads when it changes.
    let id = UUID()
    let positions: [SIMD3<Float>]
    /// The cloud's own colours; nil where the file had none.
    let colors: [SIMD4<UInt8>]?
    /// The confirmation level of each point (0...3), where the cloud has one.
    let levels: [UInt8]?
    /// The points of the source, before thinning.
    let total: Int
    /// A robust centre (per-axis median) and radius (90th-percentile
    /// distance), so that stray stripes do not frame the view.
    let centre: SIMD3<Float>
    let radius: Float

    var count: Int { positions.count }
    var hasColour: Bool { colors != nil }

    init(positions: [SIMD3<Float>], colors: [SIMD4<UInt8>]?, total: Int? = nil, levels: [UInt8]? = nil) {
        self.positions = positions
        self.colors = colors?.count == positions.count ? colors : nil
        self.levels = levels?.count == positions.count ? levels : nil
        self.total = total ?? positions.count
        (centre, radius) = PlyCloud.bounds(positions)
    }

    /// A stream's live cloud: three floats a dot (board frame, mm) and its level.
    init(xyz: [Float], levels: [UInt8]) {
        let palette: [SIMD4<UInt8>] = [
            SIMD4<UInt8>(0x8C, 0x8C, 0x8C, 255), SIMD4<UInt8>(0xF5, 0x93, 0x00, 255),
            SIMD4<UInt8>(0xAB, 0xD6, 0x4D, 255), SIMD4<UInt8>(0x31, 0xAA, 0x40, 255),
        ]
        let n = min(xyz.count / 3, levels.count)
        var points: [SIMD3<Float>] = []
        var colours: [SIMD4<UInt8>] = []
        var kept: [UInt8] = []
        points.reserveCapacity(n)
        colours.reserveCapacity(n)
        kept.reserveCapacity(n)
        for i in 0..<n {
            let p = SIMD3<Float>(xyz[3 * i], xyz[3 * i + 1], xyz[3 * i + 2])
            guard PlyCloud.finite(p) else { continue }
            let level = min(levels[i], 3)
            points.append(p)
            colours.append(palette[Int(level)])
            kept.append(level)
        }
        self.init(positions: points, colors: colours, levels: kept)
    }

    private static func finite(_ p: SIMD3<Float>) -> Bool {
        p.x.isFinite && p.y.isFinite && p.z.isFinite
    }

    private static func bounds(_ points: [SIMD3<Float>]) -> (SIMD3<Float>, Float) {
        if points.isEmpty { return (SIMD3<Float>(0, 0, 0), 1) }
        let step = max(1, points.count / sample)
        var picked: [SIMD3<Float>] = []
        picked.reserveCapacity(points.count / step + 1)
        for i in stride(from: 0, to: points.count, by: step) { picked.append(points[i]) }
        var centre = SIMD3<Float>(0, 0, 0)
        for axis in 0..<3 {
            let values = picked.map { $0[axis] }.sorted()
            centre[axis] = values[values.count / 2]
        }
        let distances = picked.map { simd_distance($0, centre) }.sorted()
        let r = distances[(distances.count * 9) / 10]
        return (centre, r.isFinite ? max(r, 1e-3) : 1)
    }

    // MARK: - Reading

    /// The vertex count from the header alone, or nil when it is not a PLY.
    static func vertexCount(_ url: URL) -> Int? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let data = try? h.read(upToCount: 4096) else { return nil }
        var head = String(decoding: data, as: UTF8.self)
        guard head.hasPrefix("ply") else { return nil }
        if let end = head.range(of: "end_header") { head = String(head[..<end.lowerBound]) }
        for line in head.split(whereSeparator: { $0.isNewline }) {
            let t = line.split(separator: " ")
            if t.count >= 3, t[0] == "element", t[1] == "vertex", let n = Int(t[2]), n >= 0 { return n }
        }
        return nil
    }

    /// Reads `url` (mapped, not copied), thinned to at most `maxPoints`.
    static func read(_ url: URL, maxPoints: Int) throws -> PlyCloud {
        try parse(Data(contentsOf: url, options: .mappedIfSafe), maxPoints: maxPoints)
    }

    private enum Kind {
        case i8, u8, i16, u16, i32, u32, f32, f64

        init?(_ name: String) {
            switch name {
            case "char", "int8": self = .i8
            case "uchar", "uint8": self = .u8
            case "short", "int16": self = .i16
            case "ushort", "uint16": self = .u16
            case "int", "int32": self = .i32
            case "uint", "uint32": self = .u32
            case "float", "float32": self = .f32
            case "double", "float64": self = .f64
            default: return nil
            }
        }

        var size: Int {
            switch self {
            case .i8, .u8: return 1
            case .i16, .u16: return 2
            case .i32, .u32, .f32: return 4
            case .f64: return 8
            }
        }

        var isFloat: Bool { self == .f32 || self == .f64 }
    }

    private struct Property {
        let index: Int
        let kind: Kind
        let offset: Int
    }

    private struct Header {
        var ascii = false
        var vertices = 0
        var stride = 0
        var propertyCount = 0
        var bodyStart = 0
        var x, y, z: Property?
        var r, g, b: Property?
    }

    static func parse(_ data: Data, maxPoints: Int) throws -> PlyCloud {
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> PlyCloud in
            let header = try readHeader(raw)
            guard let px = header.x, let py = header.y, let pz = header.z else { throw PlyError(String(localized: "no x, y and z")) }
            let n = header.vertices
            let most = max(maxPoints, 1)
            let step = max(1, n / most + (n % most == 0 ? 0 : 1))
            let kept = n / step + (n % step == 0 ? 0 : 1)
            let coloured = header.r != nil && header.g != nil && header.b != nil

            var points: [SIMD3<Float>] = []
            var colours: [SIMD4<UInt8>] = []
            points.reserveCapacity(kept)
            if coloured { colours.reserveCapacity(kept) }

            func add(_ value: (Property) -> Double) {
                let p = SIMD3<Float>(Float(value(px)), Float(value(py)), Float(value(pz)))
                guard finite(p) else { return }
                points.append(p)
                if coloured, let r = header.r, let g = header.g, let b = header.b {
                    colours.append(SIMD4<UInt8>(channel(value(r), r.kind), channel(value(g), g.kind), channel(value(b), b.kind), 255))
                }
            }

            if header.ascii {
                var at = header.bodyStart
                var values = [Double](repeating: 0, count: header.propertyCount)
                for i in 0..<n {
                    guard at < raw.count else { throw PlyError(String(localized: "file is shorter than its \(n) vertices")) }
                    var end = at
                    while end < raw.count && raw[end] != 0x0A {
                        end += 1
                        if end - at > maxAsciiLine { throw PlyError(String(localized: "a vertex line is too long")) }
                    }
                    if i % step == 0 {
                        let line = String(decoding: raw[at..<end], as: UTF8.self)
                        let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\r" })
                        guard tokens.count >= values.count else { throw PlyError(String(localized: "vertex \(i) has too few values")) }
                        for k in 0..<values.count {
                            guard let v = Double(tokens[k]) else { throw PlyError(String(localized: "vertex \(i) holds something that is no number")) }
                            values[k] = v
                        }
                        add { values[$0.index] }
                    }
                    at = end + 1
                }
            } else {
                for k in 0..<kept {
                    let at = header.bodyStart + k * step * header.stride
                    add { number(raw, at + $0.offset, $0.kind) }
                }
            }
            return PlyCloud(positions: points, colors: coloured ? colours : nil, total: n)
        }
    }

    private static func readHeader(_ raw: UnsafeRawBufferPointer) throws -> Header {
        var lines: [String] = []
        var start = 0
        var bodyStart: Int?
        let limit = min(raw.count, maxHeader)
        for i in 0..<limit where raw[i] == 0x0A {
            let line = String(decoding: raw[start..<i], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            start = i + 1
            if lines.isEmpty && line != "ply" { throw PlyError(String(localized: "not a PLY file")) }
            if line == "end_header" {
                bodyStart = i + 1
                break
            }
            if !line.isEmpty { lines.append(line) }
        }
        guard let body = bodyStart else {
            if raw.count < 3 || String(decoding: raw[0..<3], as: UTF8.self) != "ply" { throw PlyError(String(localized: "not a PLY file")) }
            throw PlyError(String(localized: "no end_header"))
        }

        var h = Header()
        h.bodyStart = body
        var format: String?
        var elements = 0
        var inVertex = false
        for line in lines.dropFirst() {
            let t = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            switch t.first ?? "" {
            case "format":
                format = t.count > 1 ? t[1] : ""
            case "element":
                inVertex = t.count > 2 && t[1] == "vertex"
                // the vertex element must come first: what follows it is not read
                if elements == 0 {
                    guard inVertex, let n = Int(t[2]), n >= 0 else { throw PlyError(String(localized: "no vertex element first")) }
                    h.vertices = n
                }
                elements += 1
            case "property" where inVertex:
                if t.count > 1 && t[1] == "list" { throw PlyError(String(localized: "list properties on vertices are not supported")) }
                guard t.count > 2, let kind = Kind(t[1]) else { throw PlyError(String(localized: "unknown property type")) }
                guard h.propertyCount < 256 else { throw PlyError(String(localized: "too many vertex properties")) }
                let p = Property(index: h.propertyCount, kind: kind, offset: h.stride)
                switch t[2] {
                case "x": h.x = p
                case "y": h.y = p
                case "z": h.z = p
                case "red", "r": h.r = p
                case "green", "g": h.g = p
                case "blue", "b": h.b = p
                default: break
                }
                h.propertyCount += 1
                h.stride += kind.size
            default:
                break
            }
        }
        switch format {
        case "binary_little_endian": h.ascii = false
        case "ascii": h.ascii = true
        default: throw PlyError(String(localized: "only binary little-endian and ascii PLY are supported (this one is \(format ?? String(localized: "unnamed")))"))
        }
        if elements == 0 { throw PlyError(String(localized: "no vertex element first")) }
        if h.x == nil || h.y == nil || h.z == nil { throw PlyError(String(localized: "no x, y and z")) }
        // a hostile count must not overflow or allocate more than the file can hold
        let rest = raw.count - body
        let fits = h.ascii ? h.vertices <= rest : h.vertices <= rest / h.stride
        if !fits { throw PlyError(String(localized: "file is shorter than its \(h.vertices) vertices")) }
        return h
    }

    private static func number(_ raw: UnsafeRawBufferPointer, _ at: Int, _ kind: Kind) -> Double {
        func word<T: FixedWidthInteger & BitwiseCopyable>(_ type: T.Type) -> T {
            T(littleEndian: raw.loadUnaligned(fromByteOffset: at, as: T.self))
        }
        switch kind {
        case .i8: return Double(Int8(bitPattern: raw[at]))
        case .u8: return Double(raw[at])
        case .i16: return Double(word(Int16.self))
        case .u16: return Double(word(UInt16.self))
        case .i32: return Double(word(Int32.self))
        case .u32: return Double(word(UInt32.self))
        case .f32: return Double(Float(bitPattern: word(UInt32.self)))
        case .f64: return Double(bitPattern: word(UInt64.self))
        }
    }

    /// A colour channel as an unsigned byte; float channels are taken as 0...1.
    private static func channel(_ v: Double, _ kind: Kind) -> UInt8 {
        guard v.isFinite else { return grey.x }
        // signed bytes are the same bits as unsigned ones
        if kind == .i8 && v < 0 { return UInt8(min(max(v + 256, 0), 255)) }
        let scaled = kind.isFloat ? min(max(v, 0), 1) * 255 + 0.5 : v
        return UInt8(min(max(scaled, 0), 255))
    }
}
