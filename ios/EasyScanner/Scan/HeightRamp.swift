import simd

/// Height colours for a Z-up cloud: viridis over the cloud's own Z range.
/// The cloud's RGB is the camera's colour at the laser pixel, tinted by the
/// laser itself, so it rarely shows the shape; the height does. Viridis
/// because it is perceptually uniform, also for colour-blind eyes. On the dark
/// canvas its darkest quarter is left out, on a light one its brightest.
enum HeightRamp {
    /// matplotlib's viridis at 0, 0.1, … 1.
    private static let stops: [UInt32] = [
        0x440154, 0x482475, 0x414487, 0x355F8D, 0x2A788E, 0x21918C,
        0x22A884, 0x44BF70, 0x7AD151, 0xBDDF26, 0xFDE725,
    ]

    /// The share of viridis at one end that the canvas would swallow.
    static let start: Float = 0.25

    /// A few stray points above or below must not squeeze the object into one colour.
    static let lowPercentile: Float = 0.01
    static let highPercentile: Float = 0.99
    /// The narrowest range spread over the ramp, mm: below it, scan noise would be coloured as shape.
    static let minSpanMm: Float = 5
    /// Finer than the eye separates along the ramp, and one table lookup a point.
    private static let lutSize = 256

    struct ZRange: Equatable {
        let lo: Float
        let hi: Float
    }

    /// The colour at `t` in 0...1 along the used part of the ramp.
    static func rgb(_ t: Float, onLight: Bool = false) -> SIMD4<UInt8> {
        let c = t.isFinite ? min(max(t, 0), 1) : 0
        let used = (1 - start) * c
        let v = (onLight ? used : start + used) * Float(stops.count - 1)
        let i = min(Int(v), stops.count - 2)
        let f = v - Float(i)
        let a = stops[i]
        let b = stops[i + 1]
        func mix(_ shift: UInt32) -> UInt8 {
            let ca = Float((a >> shift) & 0xFF)
            let cb = Float((b >> shift) & 0xFF)
            return UInt8(min(max(ca + (cb - ca) * f + 0.5, 0), 255))
        }
        return SIMD4<UInt8>(mix(16), mix(8), mix(0), 255)
    }

    /// The Z range, robust to strays: the 1st and 99th percentile of (a sample of) the points.
    static func range(_ positions: [SIMD3<Float>], sample: Int = PlyCloud.sample) -> ZRange {
        let n = positions.count
        if n == 0 { return ZRange(lo: 0, hi: 1) }
        let step = max(1, n / max(sample, 1))
        var z: [Float] = []
        z.reserveCapacity(n / step + 1)
        for i in stride(from: 0, to: n, by: step) where positions[i].z.isFinite {
            z.append(positions[i].z)
        }
        if z.isEmpty { return ZRange(lo: 0, hi: 1) }
        z.sort()
        let lo = z[Int(Float(z.count - 1) * lowPercentile)]
        let hi = z[min(z.count - 1, Int(Float(z.count - 1) * highPercentile + 0.5))]
        // a flat cloud (a sheet of paper) still gets a ramp, centred on it
        if hi - lo < minSpanMm {
            let mid = (lo + hi) / 2
            return ZRange(lo: mid - minSpanMm / 2, hi: mid + minSpanMm / 2)
        }
        return ZRange(lo: lo, hi: hi)
    }

    /// One colour a point; points outside the range take the end colours.
    static func colours(_ positions: [SIMD3<Float>], _ range: ZRange, onLight: Bool = false) -> [SIMD4<UInt8>] {
        let top = Float(lutSize - 1)
        let lut: [SIMD4<UInt8>] = (0..<lutSize).map { rgb(Float($0) / top, onLight: onLight) }
        let k = top / max(range.hi - range.lo, 1e-6)
        return positions.map { p in
            let v = (p.z - range.lo) * k + 0.5
            let i = v.isFinite ? Int(min(max(v, 0), top)) : 0
            return lut[i]
        }
    }

    /// Colours for a legend bar, low to high.
    static func legend(steps: Int = 8, onLight: Bool = false) -> [SIMD4<UInt8>] {
        let n = max(steps, 2)
        return (0..<n).map { rgb(Float($0) / Float(n - 1), onLight: onLight) }
    }
}
