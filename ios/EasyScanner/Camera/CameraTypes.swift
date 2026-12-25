import CoreMedia
import CoreVideo
import Foundation

struct FrameSize: Hashable, CustomStringConvertible {
    var width: Int
    var height: Int

    var area: Int { width * height }
    var longSide: Int { max(width, height) }
    var description: String { "\(width)×\(height)" }
}

/// The camera's own estimate of its matrix, at `width` x `height`.
struct IntrinsicsGuess {
    var fx: Double
    var fy: Double
    var cx: Double
    var cy: Double
    var width: Double
    var height: Double

    var json: JSON {
        .obj(["fx": fx, "fy": fy, "cx": cx, "cy": cy, "dist": [0.0, 0.0, 0.0, 0.0, 0.0], "width": width, "height": height])
    }
}

/// iOS gives a lens position of 0 (nearest) to 1 (farthest) and no distance.
/// The engine and every format know diopters; they get this stand-in, which
/// tells one focus from another and no more.
enum FocusScale {
    static let maxDiopters: Float = 10
    static func diopters(lensPosition p: Float) -> Float { (1 - min(max(p, 0), 1)) * maxDiopters }
    static func lensPosition(diopters d: Float) -> Float { 1 - min(max(d, 0), maxDiopters) / maxDiopters }
}

/// One back camera, as the app uses it.
struct CameraInfo: Identifiable {
    enum Lens: String { case wide = "main", ultraWide = "ultra_wide", tele }

    /// Stable over launches: "wide", "ultrawide", "tele".
    let id: String
    let lens: Lens
    /// Video sizes of the sensor's own 4:3 shape at the wanted rate, largest
    /// first, none longer than the wanted long side.
    let analysisSizes: [FrameSize]
    let stillSizes: [FrameSize]
    let guess: IntrinsicsGuess?
    /// The lens moves and can be held.
    let manualFocus: Bool
    let manualSensor: Bool
    let exposureRangeNs: ClosedRange<Int64>?
    let isoRange: ClosedRange<Int>?
    /// Exposure compensation in EV.
    let evRange: ClosedRange<Float>
    let equivalentFocalMm: Double?
    let activeArray: FrameSize

    var maxDiopters: Float { manualFocus ? FocusScale.maxDiopters : 0 }
}

/// A picture of the video output with what is known of it. `pixels` is
/// 420 full-range, bi-planar (kCVPixelFormatType_420YpCbCr8BiPlanarFullRange).
struct CameraFrame {
    let pixels: CVPixelBuffer
    let sample: CMSampleBuffer
    let record: FilmFrame

    var tsNs: Int64 { record.tsNs }
    var size: FrameSize { FrameSize(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels)) }
}

struct StillPhoto {
    let jpeg: Data
    let timestampNs: Int64
    let width: Int
    let height: Int
    var exposureNs: Int64?
    var iso: Int?
    var focusDiopters: Float?
    var tag: String?
}

/// Samples of one kind: 1 gyroscope (rad/s), 2 accelerometer (m/s², +9.81 on
/// the axis that points up at rest), 3 and 4 the same uncalibrated. Axes are
/// the phone's: x to the right, y to the top, z out of the screen.
struct MotionBatch {
    let kind: Int
    var ts: [Int64]
    /// Three values a sample.
    var xyz: [Float]
}
