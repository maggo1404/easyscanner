import AVFoundation
import CoreMedia
import Foundation

/// The formats of a camera that the app can use: full-range 4:2:0 in the
/// sensor's own 4:3 shape.
enum CameraFormats {
    static func size(_ f: AVCaptureDevice.Format) -> FrameSize {
        let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
        return FrameSize(width: Int(d.width), height: Int(d.height))
    }

    static func isFourByThree(_ s: FrameSize) -> Bool {
        abs(Double(s.width) / Double(s.height) - 4.0 / 3.0) < 0.005 * 4.0 / 3.0
    }

    static func usable(_ device: AVCaptureDevice) -> [AVCaptureDevice.Format] {
        device.formats.filter { f in
            CMFormatDescriptionGetMediaSubType(f.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                && isFourByThree(size(f))
        }
    }

    static func reaches(_ f: AVCaptureDevice.Format, fps: Int) -> Bool {
        f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= Double(fps) - 0.01 }
    }

    /// The largest photograph taken (about 12.6 MP): 48 MP is slow to take, move and pose.
    private static let maxStillArea = 13_000_000

    /// The photograph sizes of a format with the video's shape, largest first,
    /// none above `maxStillArea`; where all are above it, the smallest.
    static func stills(_ f: AVCaptureDevice.Format) -> [CMVideoDimensions] {
        let all = f.supportedMaxPhotoDimensions
            .filter { isFourByThree(FrameSize(width: Int($0.width), height: Int($0.height))) }
            .sorted { Int($0.width) * Int($0.height) > Int($1.width) * Int($1.height) }
        let capped = all.filter { Int($0.width) * Int($0.height) <= maxStillArea }
        if !capped.isEmpty { return capped }
        return all.last.map { [$0] } ?? []
    }

    private static func stillArea(_ f: AVCaptureDevice.Format) -> Int {
        stills(f).first.map { Int($0.width) * Int($0.height) } ?? 0
    }

    /// The format for a video of `size`: one that reaches the frame rate,
    /// with the largest photographs, not binned where there is a choice.
    static func best(_ device: AVCaptureDevice, size wanted: FrameSize, fps: Int) -> AVCaptureDevice.Format? {
        usable(device).filter { size($0) == wanted }.max { a, b in
            let ra = reaches(a, fps: fps), rb = reaches(b, fps: fps)
            if ra != rb { return rb }
            let sa = stillArea(a), sb = stillArea(b)
            if sa != sb { return sa < sb }
            return a.isVideoBinned && !b.isVideoBinned
        }
    }
}

extension CameraInfo {
    /// The back cameras, wide first. Multi-lens virtual cameras are left out:
    /// a switch between their lenses would change the camera matrix.
    static func all(fps: Int, maxLongSide: Int) -> [CameraInfo] {
#if targetEnvironment(simulator)
        return [simulated(maxLongSide: maxLongSide)]
#else
        let types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTelephotoCamera]
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .back).devices
        return types.compactMap { type in found.first { $0.deviceType == type } }
            .compactMap { describe($0, fps: fps, maxLongSide: maxLongSide) }
#endif
    }

    /// The camera of `id`, or the first for "". Nil for one that is not there.
    static func choose(_ id: String, fps: Int, maxLongSide: Int) -> CameraInfo? {
        let cameras = all(fps: fps, maxLongSide: maxLongSide)
        return id.isEmpty ? cameras.first : cameras.first { $0.id == id }
    }

    /// The device type behind an `id`.
    static func deviceType(_ id: String) -> AVCaptureDevice.DeviceType {
        switch id {
        case "ultrawide": .builtInUltraWideCamera
        case "tele": .builtInTelephotoCamera
        default: .builtInWideAngleCamera
        }
    }

    private static func describe(_ device: AVCaptureDevice, fps: Int, maxLongSide: Int) -> CameraInfo? {
        let id: String
        let lens: Lens
        switch device.deviceType {
        case .builtInUltraWideCamera: (id, lens) = ("ultrawide", .ultraWide)
        case .builtInTelephotoCamera: (id, lens) = ("tele", .tele)
        default: (id, lens) = ("wide", .wide)
        }
        let formats = CameraFormats.usable(device)
        let every = Set(formats.map(CameraFormats.size)).filter { $0.area >= 320 * 240 }
        // a rate that no size reaches leaves every size in play
        var reachable = every.filter { s in formats.contains { CameraFormats.size($0) == s && CameraFormats.reaches($0, fps: fps) } }
        if reachable.isEmpty { reachable = every }
        var sizes = reachable.filter { maxLongSide <= 0 || $0.longSide <= maxLongSide }.sorted { $0.area > $1.area }
        if sizes.isEmpty, let smallest = reachable.min(by: { $0.area < $1.area }) { sizes = [smallest] }
        guard let first = sizes.first, let format = CameraFormats.best(device, size: first, fps: fps) else { return nil }

        let stills = CameraFormats.stills(format).map { FrameSize(width: Int($0.width), height: Int($0.height)) }
        let fov = Double(format.videoFieldOfView)
        var guess: IntrinsicsGuess?
        var equivalent: Double?
        if fov > 0, fov < 180 {
            let half = tan(fov * Double.pi / 360)
            let w = Double(first.width), h = Double(first.height)
            let f = w / 2 / half
            guess = IntrinsicsGuess(fx: f, fy: f, cx: w / 2, cy: h / 2, width: w, height: h)
            // 35 mm film's diagonal is 43.27 mm; a 4:3 frame's diagonal is 5/4 of its width
            equivalent = 43.27 / 2 / (half * 1.25)
        }
        let minNs = Int64(format.minExposureDuration.seconds * 1e9)
        let maxNs = Int64(format.maxExposureDuration.seconds * 1e9)
        let minIso = Int(format.minISO.rounded(.up))
        let maxIso = Int(format.maxISO.rounded(.down))
        return CameraInfo(
            id: id, lens: lens, analysisSizes: sizes, stillSizes: stills, guess: guess,
            manualFocus: device.isLockingFocusWithCustomLensPositionSupported,
            manualSensor: device.isExposureModeSupported(.custom),
            exposureRangeNs: minNs <= maxNs ? minNs...maxNs : nil,
            isoRange: minIso <= maxIso ? minIso...maxIso : nil,
            evRange: device.minExposureTargetBias...device.maxExposureTargetBias,
            equivalentFocalMm: equivalent,
            activeArray: stills.first ?? first
        )
    }

#if targetEnvironment(simulator)
    private static func simulated(maxLongSide: Int) -> CameraInfo {
        var sizes = [FrameSize(width: 1440, height: 1080), FrameSize(width: 960, height: 720), FrameSize(width: 640, height: 480)]
        let capped = sizes.filter { maxLongSide <= 0 || $0.longSide <= maxLongSide }
        sizes = capped.isEmpty ? [sizes[sizes.count - 1]] : capped
        let f = 720 / tan(69.0 * Double.pi / 360)
        return CameraInfo(
            id: "wide", lens: .wide, analysisSizes: sizes,
            stillSizes: [FrameSize(width: 4032, height: 3024)],
            guess: IntrinsicsGuess(fx: f, fy: f, cx: 720, cy: 540, width: 1440, height: 1080),
            manualFocus: true, manualSensor: true,
            exposureRangeNs: 20_000...333_000_000, isoRange: 32...3200, evRange: -8...8,
            equivalentFocalMm: 26, activeArray: FrameSize(width: 4032, height: 3024)
        )
    }
#endif
}

#if targetEnvironment(simulator)
/// Where the drawn board of the simulator stands at a time, for the picture
/// and for the synthetic engine that finds it there.
enum DemoScene {
    static let squares = 8

    static func board(tsNs: Int64, width: Int, height: Int) -> (x: Double, y: Double, square: Double) {
        let side = 0.62 * Double(height)
        let phase = Double(tsNs % 8_000_000_000) / 8e9 * 2 * Double.pi
        let x = (Double(width) - side) / 2 + 0.08 * Double(width) * sin(phase)
        let y = (Double(height) - side) / 2 + 0.05 * Double(height)
        return (x, y, side / Double(squares))
    }

    /// The laser stripe's row at column `x`.
    static func stripeY(x: Double, tsNs: Int64, width: Int, height: Int) -> Double {
        let b = board(tsNs: tsNs, width: width, height: height)
        let u = (x - b.x) / (b.square * Double(squares))
        // bent where it runs over the pretended object
        let bump = max(0, 1 - pow((u - 0.5) * 3.2, 2))
        return b.y + b.square * Double(squares) * (0.62 - 0.18 * bump)
    }
}
#endif
