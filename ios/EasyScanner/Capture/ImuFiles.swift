import Foundation

struct ImuSensor {
    let kind: Int
    let name: String
    let resolution: Float
    let maxRange: Float
    let minDelayUs: Int

    var json: JSON {
        .obj(["kind": kind, "name": name, "vendor": "Apple", "resolution": resolution, "max_range": maxRange, "min_delay_us": minDelayUs])
    }
}

/// `easyscanner.imu.v1` files (docs/HOSTED.md).
enum ImuFiles {
    static func header(chunk: Int?, requestedHz: Int, sensors: [ImuSensor], dropped: Int64?) -> JSON {
        var o = JSON.obj(["schema": "easyscanner.imu.v1"])
        if let chunk { o.put("chunk", chunk) }
        o.put("clock", "boottime")
        o.put("requested_hz", requestedHz)
        o.put("camera_timestamp_source", HostClock.timestampSource)
        o.put("boot_minus_mono_ns", 0)
        o.put("sensors", sensors.map(\.json))
        if let dropped { o.put("dropped", dropped) }
        return o
    }

    static func preamble(_ header: String) -> Data {
        let magic = Data("ESIMU01\n".utf8)
        var bytes = Data(header.utf8)
        while (magic.count + 4 + bytes.count) % 8 != 0 { bytes.append(0x20) }
        var w = ByteWriter(capacity: magic.count + 4 + bytes.count)
        w.bytes(magic)
        w.u32(UInt32(bytes.count))
        w.bytes(bytes)
        return w.data
    }
}

/// Writes imu_NNNN.bin, one after another. The caller keeps to one thread.
final class ImuChunks {
    private let dir: URL
    private let chunkNs: Int64
    private let header: (Int) -> JSON
    private var out: FileHandle?
    private var part: URL?
    private var firstNs: Int64 = 0
    private var lastNs: Int64 = 0
    private(set) var chunks = 0
    private(set) var samples: Int64 = 0

    init(dir: URL, chunkNs: Int64, header: @escaping (Int) -> JSON) {
        self.dir = dir
        self.chunkNs = chunkNs
        self.header = header
    }

    func add(_ b: MotionBatch) throws {
        guard let first = b.ts.first else { return }
        let o = try out ?? begin(first)
        var w = ByteWriter(capacity: 24 * b.ts.count)
        for i in b.ts.indices {
            w.i64(b.ts[i])
            w.u32(UInt32(b.kind))
            for k in 0..<3 { w.f32(b.xyz[3 * i + k]) }
            lastNs = max(lastNs, b.ts[i])
        }
        try o.write(contentsOf: w.data)
        samples += Int64(b.ts.count)
    }

    /// Between two drains, where every kind is as far as the others.
    func drained() throws { if out != nil, lastNs - firstNs >= chunkNs { try finish() } }
    func close() throws { if out != nil { try finish() } }

    func abandon() {
        try? out?.close()
        part?.delete()
        out = nil
        part = nil
    }

    private func begin(_ t: Int64) throws -> FileHandle {
        let n = chunks + 1
        let f = dir.appending(path: FilmFiles.partName(FilmFiles.name("imu", n, "bin")))
        try ImuFiles.preamble(header(n).text).write(to: f)
        let o = try FileHandle(forWritingTo: f)
        try o.seekToEnd()
        part = f
        out = o
        firstNs = t
        lastNs = t
        return o
    }

    private func finish() throws {
        guard let o = out, let f = part else { return }
        do {
            try o.synchronize()
            try o.close()
            try FilmFiles.publish(f, FilmFiles.name("imu", chunks + 1, "bin"))
        } catch {
            abandon()
            throw error
        }
        out = nil
        part = nil
        chunks += 1
    }
}
