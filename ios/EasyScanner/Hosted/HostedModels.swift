import CryptoKit
import Foundation

// The hosted mode's words (docs/HOSTED.md, protocol easyscanner.hosted 1) and
// the camera as its API sees it.

struct HostedCameraError: Error, CustomStringConvertible { let description: String }
/// The request is at fault: HTTP 400.
struct HostedRequestError: Error, CustomStringConvertible { let description: String }
/// A refusal with its HTTP status.
struct HostedStatusError: Error, CustomStringConvertible {
    let status: Int
    let description: String
}

struct HostedProfile {
    var exposureNs: Int64
    var iso: Int
    var focusDiopters: Float
    /// "manual" or "auto_locked".
    var wbMode: String
    var torch: Bool
    var wbGains: [Float] = []
    var focusFixed = false

    static let exposureTolerance = 0.03
    static let isoTolerance = 0.03
    static let focusTolerance = 0.05
    static let focusSlack = 0.1

    var fingerprint: String {
        let gains = wbGains.map { fmt("%.4f", $0) }.joined(separator: ",")
        let text = "\(exposureNs)/\(iso)/\(fmt("%.3f", focusDiopters))/\(wbMode)/\(torch)/\(gains)"
        return hex(SHA256.hash(data: Data(text.utf8)).prefix(6))
    }

    var json: JSON {
        .obj([
            "exposure_ns": exposureNs, "iso": iso, "focus_diopters": focusDiopters, "focus_fixed": focusFixed,
            "wb_mode": wbMode, "wb_gains": wbGains.isEmpty ? nil : wbGains, "torch": torch,
        ])
    }

    static func near(_ want: Double, _ actual: Double?, relative: Double, slack: Double) -> Bool {
        guard let actual else { return true }
        return abs(actual - want) <= max(abs(want) * relative, slack)
    }
}

/// What a camera's profile may hold, and how a request changes it.
struct HostedControls {
    let cameraId: String
    let manualSensor: Bool
    let focusMinDiopters: Float
    let isoRange: ClosedRange<Int>?
    let exposureRangeNs: ClosedRange<Int64>?
    let focusFixed: Bool

    static let profileKeys: Set = ["exposure_ns", "iso", "focus_diopters", "torch"]

    var refusal: String? {
        if !manualSensor { return "camera \(cameraId) has no manual exposure control" }
        if !focusFixed, focusMinDiopters <= 0 { return "camera \(cameraId) has autofocus but no manual focus control" }
        return nil
    }

    func clampIso(_ v: Int) -> Int { isoRange.map { min(max(v, $0.lowerBound), $0.upperBound) } ?? v }
    func clampExposure(_ v: Int64) -> Int64 { exposureRangeNs.map { min(max(v, $0.lowerBound), $0.upperBound) } ?? v }

    /// The profile from what the camera metered, bent to the hint's ISO or exposure.
    func metered(exposureNs: Int64, iso: Int, focus: Float?, hint: JSON, wbMode: String, torch: Bool, wbGains: [Float]) throws -> HostedProfile {
        try Self.checkHint(hint)
        guard let at = focusFixed ? 0 : focus else { throw HostedCameraError(description: "the camera reports no focus distance") }
        var e = exposureNs, i = iso
        if let v = hint.int("iso") {
            let want = clampIso(Int(v))
            e = clampExposure(e * Int64(i) / Int64(max(want, 1)))
            i = want
        } else if let v = hint.int("exposure_ns") {
            let want = clampExposure(v)
            i = clampIso(Int(e * Int64(i) / max(want, 1)))
            e = want
        }
        return HostedProfile(exposureNs: e, iso: i, focusDiopters: at, wbMode: wbMode, torch: torch, wbGains: wbGains, focusFixed: focusFixed)
    }

    func patched(_ base: HostedProfile?, _ patch: JSON) throws -> HostedProfile {
        try Self.checkPatch(patch)
        let whole = patch.has("exposure_ns") && patch.has("iso") && (focusFixed || patch.has("focus_diopters"))
        guard var p = base ?? (whole ? HostedProfile(exposureNs: 0, iso: 0, focusDiopters: 0, wbMode: "auto_locked", torch: false) : nil) else {
            throw HostedRequestError(description: "no profile yet: send exposure_ns" + (focusFixed ? " and iso" : ", iso and focus_diopters") + ", or POST /lock")
        }
        p.exposureNs = clampExposure(patch.int("exposure_ns") ?? p.exposureNs)
        p.iso = clampIso(patch.int("iso").map { Int($0) } ?? p.iso)
        p.focusDiopters = focusFixed ? 0 : min(max(patch.double("focus_diopters").map { Float($0) } ?? p.focusDiopters, 0), focusMinDiopters)
        p.torch = patch["torch"]?.boolValue ?? p.torch
        p.focusFixed = focusFixed
        return p
    }

    static func checkHint(_ hint: JSON) throws {
        if hint.has("iso"), hint.has("exposure_ns") { throw HostedRequestError(description: "give iso or exposure_ns, not both") }
        try checkPositive(hint)
    }

    static func checkPatch(_ patch: JSON) throws {
        let unknown = (patch.objectValue?.keys ?? []).filter { !profileKeys.contains($0) }
        if !unknown.isEmpty { throw HostedRequestError(description: "unknown profile keys: [\(unknown.joined(separator: ", "))]") }
        try checkPositive(patch)
        if patch.has("focus_diopters"), patch.double("focus_diopters")?.isFinite != true { throw HostedRequestError(description: "focus_diopters must be a number") }
        if patch.has("torch"), patch["torch"]?.boolValue == nil { throw HostedRequestError(description: "torch must be true or false") }
    }

    private static func checkPositive(_ o: JSON) throws {
        for key in ["iso", "exposure_ns"] where o.has(key) && (o.int(key) ?? 0) <= 0 {
            throw HostedRequestError(description: "\(key) must be a positive number")
        }
    }
}

struct HostedCameraState {
    /// "opening", "ready", "error" or "closed".
    var state: String
    /// "metering" or "locked".
    var mode: String
    var settled: Bool
    var settleIssues: [String] = []
    var lastError: String?
    var cameraId = ""
    var stillSize: FrameSize?
    var profile: HostedProfile?
    var controlOp: String?
}

/// What is known of a photograph once it is exposed.
struct HostedFrame {
    var sensorTimestampNs: Int64
    var exposureNs: Int64?
    var iso: Int?
    var focusDiopters: Float?

    var json: JSON {
        .obj(["sensor_timestamp_ns": sensorTimestampNs, "exposure_ns": exposureNs, "iso": iso, "focus_diopters": focusDiopters, "physical_camera_id": nil])
    }
}

/// A film as POST /record/open asks for it.
struct HostedFilm {
    var fps: Int
    var bitrate: Int
    /// `FilmFiles.vbr` or `.cq`.
    var bitrateMode: String
    var chunkS: Double
    var exposureNs: Int64?
    var iso: Int?
}

/// A stream as POST /stream/open asks for it.
struct StreamFilm {
    var fps = 30
    var bitrate = 20_000_000
    var bitrateMode = FilmFiles.vbr
    var maxLongSide = 1920
    var keyFrameS = 1
    var imuHz = 0
    var lowLatency = true
    var exposureNs: Int64?
    var iso: Int?
    var results = true
    var calibration = false
    /// "hevc", "avc" or nil for the phone's choice.
    var codec: String?
}

/// The camera's film for the hosted recordings. Blocking; errors are
/// `HostedCameraError`.
protocol HostedVideo: AnyObject {
    var failure: String? { get }
    var frames: Int { get }
    var chunks: Int { get }
    /// Sets the encoder up next to the stills; chunks go into `dir`.
    func open(_ film: HostedFilm, dir: URL) throws -> FilmSpec
    func start() throws
    func stop() throws
    func close() throws
}

struct StreamVideoSpec {
    var film: FilmSpec
    var lowLatency: Bool
    /// The `camera` section of the engine's configuration for this camera.
    var engineCamera: JSON
}

/// The camera's live video. Blocking; errors are `HostedCameraError`.
protocol HostedStreamVideo: AnyObject {
    var failure: String? { get }
    func open(_ film: StreamFilm, sink: any StreamVideoSink) throws -> StreamVideoSpec
    func feed(_ on: Bool) throws
    func keyFrame()
    /// `done` gets the photograph, or why there is none, once.
    func still(_ done: @escaping (Result<StillPhoto, HostedCameraError>) -> Void)
    func close()
    func color() -> JSON?
}

/// The camera as the API drives it. Blocking calls, from the server's threads.
protocol HostedCamera: AnyObject {
    func state() -> HostedCameraState
    func capabilities() -> JSON
    /// Meters, focuses and holds everything.
    func lock(_ hint: JSON) throws -> HostedProfile
    func profile(_ patch: JSON) throws -> HostedProfile
    func unlock() throws
    func shoot(onExposed: @escaping (HostedFrame) -> Void, onPhoto: @escaping (Result<StillPhoto, HostedCameraError>) -> Void)
    /// The newest preview JPEG and its number. Only while someone asks is one made.
    func preview() -> (Int64, Data)?
    /// GET /tilt.
    func tilt() -> JSON
    /// The calibration of this camera, `HostedCalibration.block`.
    func calibration() -> JSON?
    /// battery_pct, charging, thermal, storage_free_bytes.
    func device() -> JSON
    var video: any HostedVideo { get }
    var stream: any HostedStreamVideo { get }
    /// A cursor of its own on every sensor; nil without a gyroscope.
    func imu() -> MotionCursor?
}
