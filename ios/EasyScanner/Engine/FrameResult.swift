import Foundation

/// Slots of a result's header. The numbers are the engine's
/// (android/core/engine/src/engine.rs) and the Android app's FrameResult.kt.
enum H {
    static let frameW = 0
    static let frameH = 1
    static let detected = 2
    static let nCorners = 3
    static let camX = 4
    static let camY = 5
    static let camZ = 6
    static let roll = 7
    static let pitch = 8
    static let yaw = 9
    static let distance = 10
    static let reprojRms = 11
    static let poseMargin = 12
    static let focusPct = 13
    static let tTotalMs = 14
    static let tBoardMs = 15
    static let tLaserMs = 16
    static let laserState = 17
    static let laserPoints = 18
    static let laserPeak = 19
    static let laserMeanX = 20
    static let laserMeanY = 21
    static let laserAngle = 22
    static let laserLength = 23
    static let laserPlaneRms = 24
    static let calibState = 25
    static let calibCount = 26
    static let calibTarget = 27
    static let calibRms = 28
    static let planeActive = 29
    static let planeLines = 30
    static let planeTarget = 31
    static let planeSpread = 32
    static let planeRms = 33
    static let planeOk = 34
    static let scanOn = 35
    static let cloudPoints = 36
    static let cloudMb = 37
    static let inVolume = 38
    static let kCalibrated = 39
    static let fx = 40
    static let fy = 41
    static let cx = 42
    static let cy = 43
    static let events = 44
    static let laserRoiFrac = 45
    static let calibActive = 46
    static let photoState = 47
    static let photoCount = 48
    static let camSpeed = 49
    static let camTurn = 50
    static let photoSerial = 51
    static let kOk = 52
    static let planeStale = 53
    static let nMarkers = 54
    static let gateReason = 55
    static let gateJumpMm = 56
    static let gateGoodRun = 57
    static let gateGated = 58
    static let gateAcceptPct = 59
    static let cloudRaw = 60
    static let voxels = 61
    static let voxelsConfirmed = 62
    static let voxelsConflict = 63
    static let cloudFull = 64
    static let imuRateHz = 65
    static let imuState = 66
    static let imuProgress = 67
    static let gyroDisagreeDeg = 68
    static let imuRmsDeg = 69
    static let ringsSeen = 70
    static let ringsMapped = 71
    static let poseSigmaMm = 72
    static let poseFromMarkers = 73
    static let tiltErrorDeg = 74
    static let planeDepthMm = 75
    static let planeChecks = 76
    static let voxelsCarved = 77
    static let count = 78
}

/// Why a frame does not count.
enum GateReason: Int {
    case accept = 0
    case noPose = 1
    case fewCorners = 2
    case poseRms = 3
    case ambiguous = 4
    case imuDisagree = 5
    case settling = 6
    case moving = 7
    case turning = 8
    case unpredictable = 9
    case jump = 10
    case recovering = 11
    case imprecise = 12
    case tilted = 13
    case blurred = 14
}

/// What the photographs do.
enum PhotoState: Int {
    case off = 0
    case waiting = 1
    case inFlight = 2
    case holdNoBoard = 3
    case holdPoseRms = 4
    case holdSettling = 5
    case holdMoving = 6
    case holdFewCorners = 7
    case noPhotos = 8
}

/// What a layer of the overlay holds.
enum LayerKind: Int {
    case corners = 1
    case grid = 2
    case outline = 3
    case axisX = 4
    case axisY = 5
    case axisZ = 6
    case volume = 7
    case cloud = 8
    case laserRaw = 9
    case laserIn = 10
    case laserOut = 11
    case laserFit = 12
    case cloudL0 = 13
    case cloudL1 = 14
    case cloudL2 = 15
    case cloudL3 = 16
    case laserFrameGated = 17
    case laserPointGated = 18
    case rings = 19
}

/// The gyroscope's calibration.
enum ImuState: Int {
    case off = 0
    case collecting = 1
    case calibrated = 2
    case rejected = 3
    case noClock = 4
}

/// The camera's calibration.
enum CalibState: Int {
    case idle = 0
    case collecting = 1
    case solving = 2
    case saved = 3
    case rejected = 4
    case checking = 5
    case verified = 6
}

struct EngineEvents: OptionSet {
    let rawValue: Int

    static let messages = EngineEvents(rawValue: 1)
    static let intrinsicsSaved = EngineEvents(rawValue: 2)
    static let planeSaved = EngineEvents(rawValue: 4)
    static let photoDue = EngineEvents(rawValue: 8)
    static let imuCalibSaved = EngineEvents(rawValue: 16)
    static let intrinsicsVerified = EngineEvents(rawValue: 32)
}

/// One frame's answer from the engine: a header of `H.count` numbers, then
/// layers `[kind, stride, count, values...]`. Immutable once made.
final class FrameResult: @unchecked Sendable {
    let data: [Float]
    let timestampNs: Int64
    /// How long the engine took; 0 for a result from the PC.
    let procMs: Double

    init(data: [Float], timestampNs: Int64, procMs: Double) {
        self.data = data
        self.timestampNs = timestampNs
        self.procMs = procMs
    }

    subscript(slot: Int) -> Float { data[slot] }
    /// A slot as a whole number, 0 where it holds none.
    func int(_ slot: Int) -> Int { data[slot].isFinite ? Int(data[slot]) : 0 }
    func flag(_ slot: Int) -> Bool { data[slot] > 0.5 }
    var events: EngineEvents { EngineEvents(rawValue: int(H.events)) }
    var calib: CalibState { CalibState(rawValue: int(H.calibState)) ?? .idle }
    var photo: PhotoState { PhotoState(rawValue: int(H.photoState)) ?? .off }
    var imu: ImuState { ImuState(rawValue: int(H.imuState)) ?? .off }
    var gate: GateReason { GateReason(rawValue: int(H.gateReason)) ?? .accept }

    struct Layer {
        /// Nil for a kind that this version does not know.
        let kind: LayerKind?
        let stride: Int
        let count: Int
        /// Where the values start in `data`.
        let offset: Int
    }

    var layers: [Layer] {
        var out: [Layer] = []
        var i = H.count
        while i + 3 <= data.count {
            let stride = Int(data[i + 1]), count = Int(data[i + 2])
            guard stride >= 0, count >= 0, i + 3 + stride * count <= data.count else { break }
            out.append(Layer(kind: LayerKind(rawValue: Int(data[i])), stride: stride, count: count, offset: i + 3))
            i += 3 + stride * count
        }
        return out
    }
}

/// The engine's commands (`command` in android/core/engine).
enum Cmd: Int32 {
    case calibStart = 1
    case calibStop = 2
    case calibCapture = 3
    case calibReset = 4
    case planeStart = 5
    case planeStop = 6
    case planeForce = 7
    case scanStart = 8
    case scanStop = 9
    case cloudClear = 10
    case exportPly = 11
    case forgetIntrinsics = 12
    case forgetPlane = 13
    case photosStart = 14
    case photosStop = 15
    case photoSnap = 16
    case photoAdd = 17
    case photoFailed = 18
    case checkpoint = 19
    case photosOff = 20
    case calibCheck = 21
    case logOpen = 22
    case logClose = 23
}

/// Something that runs the scan engine: the phone itself, or the PC.
protocol ScanEngine: AnyObject {
    /// The newest result.
    var latest: FrameResult? { get }
    func configure(_ json: String)
    /// `done` gets the engine's answer on the main thread, or "refused: ..."
    /// where the command never reached an engine.
    func command(_ cmd: Cmd, _ arg: String?, _ done: @escaping (String) -> Void)
    /// Ends the engine; `released` comes on the main thread.
    func release(_ released: @escaping () -> Void)
}

extension ScanEngine {
    func command(_ cmd: Cmd, _ arg: String? = nil) { command(cmd, arg) { _ in } }
}

/// What an engine tells the scan's model. `engineResult`, `photoDue` and
/// `stillAsked` come on the engine's own thread, the others on the main one.
protocol ScanEngineListener: AnyObject {
    func engineResult(_ r: FrameResult)
    func photoDue()
    /// The PC wants a photograph; the tag goes back with it.
    func stillAsked(tag: String)
    func engineMessages(_ m: JSON)
    func engineError(_ text: String)
}
