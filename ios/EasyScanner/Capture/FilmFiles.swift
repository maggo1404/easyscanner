import Foundation

/// What the camera reports of one frame.
struct FilmFrame {
    var tsNs: Int64
    var frameNumber: Int64?
    var exposureNs: Int64?
    var iso: Int?
    var durationNs: Int64?
    var focusDiopters: Float?
    var lensPosition: Float?
    var focalLengthMm: Float?
    var lensMoving: Bool?
    /// fx, fy, cx, cy, skew in the frame's own pixels.
    var intrinsic: [Float]?

    /// The record of docs/HOSTED.md, with `lens_position` as iOS's own key.
    /// `skew_ns` stays null: iOS does not give the sensor's readout time.
    var json: JSON {
        .obj([
            "ts_ns": tsNs, "frame_number": frameNumber, "exposure_ns": exposureNs, "iso": iso,
            "skew_ns": nil, "duration_ns": durationNs, "focus_diopters": focusDiopters, "physical_id": nil,
            "focal_length_mm": focalLengthMm, "lens_state": lensMoving.map { $0 ? "moving" : "stationary" },
            "intrinsic": intrinsic, "lens_position": lensPosition,
        ])
    }
}

/// Frames' records by time. The caller locks.
struct FrameRecords {
    private var all: [(key: Int64, frame: FilmFrame)] = []
    private(set) var newest = Int64.min

    var count: Int { all.count }

    mutating func add(_ key: Int64, _ f: FilmFrame) {
        let i = firstIndex(notBefore: key)
        if i < all.count, all[i].key == key { all[i].frame = f } else { all.insert((key, f), at: i) }
        newest = max(newest, key)
    }

    func nearest(_ key: Int64, within: Int64) -> FilmFrame? {
        let i = firstIndex(notBefore: key)
        let above = i < all.count ? all[i] : nil
        let below = i > 0 ? all[i - 1] : nil
        let candidates = [below, above].compactMap { $0 }.filter { abs($0.key - key) <= within }
        return candidates.min { abs($0.key - key) < abs($1.key - key) }?.frame
    }

    mutating func forget(before key: Int64) { all.removeFirst(firstIndex(notBefore: key)) }

    private func firstIndex(notBefore key: Int64) -> Int {
        var lo = 0, hi = all.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if all[mid].key < key { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }
}

/// A film as it was set up: docs/HOSTED.md's camera block.
struct FilmSpec {
    var cameraId: String
    var activeArray: (Int, Int)
    var size: (Int, Int)
    var fps: Int
    var codec: String
    var encoder: String
    var bitrate: Int
    var bitrateMode: String
    var quality: Int?
    var keyFrameIntervalS: Int
    var chunkS: Double?
    var sensorOrientation = 90
    var exposureNs: Int64?
    var iso: Int?
    var focusDiopters: Double?
    var lensPosition: Float?

    func json(intrinsics: JSON?, color: JSON? = nil) -> JSON {
        var c = JSON.obj([
            "camera_id": cameraId, "timestamp_source": HostClock.timestampSource, "video_pts": "sensor_timestamp_us",
            "active_array": [activeArray.0, activeArray.1], "video_size": [size.0, size.1], "fps": fps,
            "codec": codec, "bitrate": bitrate, "bitrate_mode": bitrateMode,
        ])
        if let quality { c.put("quality", quality) }
        c.put("key_frame_interval_s", keyFrameIntervalS)
        c.put("chunk_s", chunkS)
        c.put("sensor_orientation", sensorOrientation)
        c.put("exposure_ns", exposureNs)
        c.put("iso", iso)
        c.put("focus_diopters", focusDiopters)
        c.put("lens_position", lensPosition)
        c.put("ois", false)
        c.put("zoom", 1.0)
        c.put("intrinsics", HostedCalibration.at(intrinsics, focusDiopters: focusDiopters))
        c.put("geometry", JSON.obj([
            "calibration": nil, "distortion": nil, "pose_rotation": nil, "pose_translation": nil, "pose_reference": nil,
            "pixel_array": [activeArray.0, activeArray.1], "pre_correction_active_array": nil, "active_array_rect": nil,
            "physical_size_mm": nil, "crop_region": nil, "distortion_correction": "off", "video_stabilization": "off",
        ]))
        if let color { c.put("video_color", color) }
        return c
    }
}

enum FilmFiles {
    static let runJSON = "run.json"
    static let vbr = "vbr"
    static let cq = "cq"

    static func name(_ prefix: String, _ n: Int, _ ext: String) -> String { fmt("%@_%04d.%@", prefix as NSString, n, ext as NSString) }
    static func partName(_ name: String) -> String { ".\(name).part" }

    /// Gives a finished file its name.
    @discardableResult
    static func publish(_ part: URL, _ name: String) throws -> URL {
        let done = part.deletingLastPathComponent().appending(path: name)
        guard rename(part.plainPath, done.plainPath) == 0 else {
            throw SocketError.last("\(part.lastPathComponent) cannot be renamed to \(name)")
        }
        return done
    }

    static func writeAtomically(_ dir: URL, _ name: String, _ data: Data) throws {
        let part = dir.appending(path: partName(name))
        try data.write(to: part)
        try publish(part, name)
    }

    static func writeAtomically(_ dir: URL, _ name: String, _ text: String) throws {
        try writeAtomically(dir, name, Data(text.utf8))
    }

    /// video_NNNN.mp4/json, clock_NNNN.jsonl, rig_NNNN.jsonl, imu_NNNN.bin or run.json.
    static func isFinal(_ name: String) -> Bool {
        name.wholeMatch(of: /video_\d{4,6}\.(mp4|json)|clock_\d{4,6}\.jsonl|rig_\d{4,6}\.jsonl|run\.json|imu_\d{4,6}\.bin/) != nil
    }

    struct ImuTotals {
        var chunks: Int
        var samples: Int64
        var dropped: Int64
    }

    static func runJson(
        outcome: String, reason: String, videoChunks: Int, clockChunks: Int,
        film: [(Int64, Int64)], imu: ImuTotals?
    ) -> JSON {
        var o = JSON.obj([
            "ended_utc": utcText(), "outcome": outcome, "reason": reason, "video_chunks": videoChunks,
            "clock_chunks": clockChunks, "physical_ids": [String](),
            "film": film.map { JSON.obj(["t_start_ns": $0.0, "t_end_ns": $0.1]) },
        ])
        if let imu {
            o.put("imu_chunks", imu.chunks)
            o.put("imu_samples", imu.samples)
            o.put("imu_dropped", imu.dropped)
        }
        return o
    }

    /// A chunk's sidecar: one line per frame of it, in the film's order.
    static func sidecar(chunk: Int, file: String, codec: String, size: (Int, Int), frames: [FilmFrame]) -> String {
        "{\"chunk\":\(chunk),\"file\":\(JSON.quote(file)),\"codec\":\(JSON.quote(codec)),\"size\":[\(size.0),\(size.1)],\"frames\":[\n"
            + frames.map(\.json.text).joined(separator: ",\n") + "\n]}\n"
    }
}

/// A photograph's record, as a capture's stills.jsonl and a stream's STILL
/// have it.
struct StillRecord {
    var id: String?
    var tsNs: Int64?
    var w: Int?
    var h: Int?
    var bytes: Int?
    var sha256: String?
    var exposureNs: Int64?
    var iso: Int?
    var focusDiopters: Float?
    var intrinsics: JSON?
    var error: String?

    static func of(id: String?, _ s: StillPhoto, calibration: JSON?) -> StillRecord {
        StillRecord(
            id: id, tsNs: s.timestampNs, w: s.width, h: s.height, bytes: s.jpeg.count, sha256: sha256Hex(s.jpeg),
            exposureNs: s.exposureNs, iso: s.iso, focusDiopters: s.focusDiopters,
            intrinsics: HostedCalibration.at(calibration, focusDiopters: s.focusDiopters.map(Double.init))
        )
    }

    /// On Android a still and a film frame come from one capture request and
    /// share `ts_ns` (docs/STREAM.md, "STILL_REQUEST and STILL"). A full-size
    /// photograph of AVCapturePhotoOutput is an exposure of its own beside the
    /// video, so `false`, "taken on its own" (docs/CAPTURE.md). Nothing needs a
    /// twin frame: the engine interpolates the still's pose by its own `ts_ns`
    /// between the frames around it (`engine.rs` `resolve_stills`), and the
    /// stream sends a STILL after the first frame at or past it. A video frame
    /// cut out as a JPEG would pair exactly, at video resolution only.
    private static let sameRequest = false

    static func failed(id: String?, _ why: String) -> StillRecord { StillRecord(id: id, error: why) }

    /// STILL's object.
    var json: JSON {
        var o = JSON.obj([
            "id": id, "ts_ns": tsNs, "w": w, "h": h, "bytes": bytes, "sha256": sha256, "exposure_ns": exposureNs, "iso": iso,
            "focus_diopters": focusDiopters, "physical_id": nil, "paired": error == nil ? "timestamp" : nil,
            "same_request": Self.sameRequest, "error": error,
        ])
        if let intrinsics { o.put("intrinsics", intrinsics) }
        return o
    }

    /// A line of stills.jsonl.
    func line(_ n: Int, file: String) -> String {
        var o = JSON.obj([
            "n": n, "file": file, "ts_ns": tsNs, "w": w, "h": h, "bytes": bytes, "sha256": sha256, "exposure_ns": exposureNs,
            "iso": iso, "focus_diopters": focusDiopters, "physical_id": nil, "paired": "timestamp", "same_request": Self.sameRequest, "id": id,
        ])
        if let intrinsics { o.put("intrinsics", intrinsics) }
        return o.text + "\n"
    }
}

/// The calibration of a camera, as it goes with its pictures.
enum HostedCalibration {
    private static let keys = ["fx", "fy", "cx", "cy", "width", "height", "dist", "rms_px", "focus_diopters", "calibrated", "camera_id"]
    private static let optional: Set = ["rms_px", "focus_diopters"]
    static let focusTolerance = 0.1

    /// The part of live_intrinsics.json that others get; nil where the file is
    /// missing or another camera's.
    static func block(cameraId: String) -> JSON? {
        guard let k = AppFiles.engine.appending(path: CaptureFiles.calibrationFiles[0]).readJSON(), k.objectValue != nil else { return nil }
        guard k.string("camera_id", cameraId) == cameraId else { return nil }
        var o = JSON.object(JSONObject())
        for key in keys where k.has(key) && !(k[key] == nil && optional.contains(key)) { o.put(key, k[key]) }
        o.put("camera_id", cameraId)
        return o
    }

    /// The calibration if it was made at this focus.
    static func at(_ k: JSON?, focusDiopters: Double?) -> JSON? {
        guard let k, let focusDiopters, let solved = k.double("focus_diopters"), abs(solved - focusDiopters) <= focusTolerance else { return nil }
        return k
    }

    /// The calibration files as they stand, for a HELLO.
    static func files() -> JSON {
        var o = JSON.object(JSONObject())
        for name in CaptureFiles.calibrationFiles {
            if let c = AppFiles.engine.appending(path: name).readJSON() { o.put(name, c) }
        }
        return o
    }

    /// Keeps a calibration file that the PC's engine made; nil deletes it.
    static func keep(_ name: String, _ content: JSON?) {
        guard CaptureFiles.calibrationFiles.contains(name) else { return }
        if let content {
            try? FilmFiles.writeAtomically(AppFiles.engine, name, content.text)
        } else {
            AppFiles.engine.appending(path: name).delete()
        }
    }
}
