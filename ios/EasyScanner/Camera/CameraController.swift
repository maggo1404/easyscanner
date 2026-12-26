import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import simd

/// The camera's frame rate, focus, exposure and torch as the app sets them.
struct CameraSetup: Equatable {
    var fps: Int
    var manualFocus: Bool
    var focusDiopters: Float
    var manualExposure: Bool
    var exposureUs: Int
    var iso: Int
    /// Tenths of EV.
    var exposureComp: Int
    var torch: Bool = false
}

/// What the camera meters and holds right now.
struct CameraMeter {
    var exposureNs: Int64
    var iso: Int
    var lensPosition: Float
    /// Red, green, green, blue.
    var whiteBalance: [Float]
    var manualWhiteBalance: Bool
    var focusing: Bool
    var exposing: Bool
    var balancing: Bool
}

/// White balance left to the camera, frozen where it stands, or set by gains
/// (red, green, green, blue).
enum CameraWhiteBalance: Equatable {
    case auto
    case hold
    case gains([Float])
}

/// Times of the capture session's clock on the host clock.
private func hostNs(_ t: CMTime, from clock: CMClock?) -> Int64? {
    guard t.isValid else { return nil }
    let host = clock.map { CMSyncConvertTime(t, from: $0, to: CMClockGetHostTimeClock()) } ?? t
    return CMTimeConvertScale(host, timescale: 1_000_000_000, method: .roundHalfAwayFromZero).value
}

/// One AVCaptureSession: the video frames in the sensor's own orientation,
/// and, while stills are on, JPEG photographs beside them. The session and the
/// device are configured on a queue of their own; frames come on another.
final class CameraController: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()

    /// Main thread.
    var onError: ((String) -> Void)?
    /// The camera is back after an interruption; main thread.
    var onRecovered: (() -> Void)?
    /// Video queue.
    var onFrame: ((CameraFrame) -> Void)?
    /// Background queue.
    var onStill: ((StillPhoto) -> Void)?
    /// Main thread. `fatal`: no still can be had at all.
    var onStillFailed: ((_ why: String, _ fatal: Bool, _ tag: String?) -> Void)?
    /// The camera refused this video size (Android's onSizeFailed); main
    /// thread. Without it the refusal goes to `onError`.
    var onSizeFailed: ((FrameSize) -> Void)?
    /// Whether the system pressure (heat) is serious or worse; main thread.
    var onHeat: ((Bool) -> Void)?

    private let sessionQueue = DispatchQueue(label: "es-camera", qos: .userInitiated)
    private let videoQueue = DispatchQueue(label: "es-video", qos: .userInteractive)
    private let stillQueue = DispatchQueue(label: "es-still", qos: .userInitiated)

    // on sessionQueue
    private var info: CameraInfo?
    private var size = FrameSize(width: 640, height: 480)
    private var setup = CameraSetup(fps: 30, manualFocus: false, focusDiopters: 0, manualExposure: false, exposureUs: 10_000, iso: 100, exposureComp: 0)
    private var whiteBalance = CameraWhiteBalance.auto
    private var stillsOn = false
    private var generation = 0
    /// Frames a second never above this, while the phone is hot.
    private var rateLimit: Int?
    /// When the session was last started again after a runtime error.
    private var restartedNs: Int64 = 0
    private var input: AVCaptureDeviceInput?
    private var videoOutput: AVCaptureVideoDataOutput?
    private var photoOutput: AVCapturePhotoOutput?
    private var observers: [NSObjectProtocol] = []
    private var pressure: NSKeyValueObservation?
    private var shots: [ObjectIdentifier: PhotoShot] = [:]
    /// The camera a film held over a close belongs to.
    private var heldFilmCamera: String?

    private let activeDevice = Locked<AVCaptureDevice?>(nil)
    private let film = Locked<FilmEncoder?>(nil)
    private let focusState = Locked<(diopters: Float?, settled: Bool)>((nil, false))
    private let frameNumber = Locked<Int64>(0)

#if targetEnvironment(simulator)
    private let demoPicture = Locked<CGImage?>(nil)
    private let ciContext = CIContext()
    private var demoTimer: DispatchSourceTimer?
    // on videoQueue
    private var demoSize = FrameSize(width: 640, height: 480)
    private var demoRecord = CameraSetup(fps: 30, manualFocus: false, focusDiopters: 0, manualExposure: false, exposureUs: 10_000, iso: 100, exposureComp: 0)
    private var demoBuffer: CVPixelBuffer?

    /// The newest drawn picture, for the preview.
    var demoImage: CGImage? { demoPicture.value }
#endif

    override init() {
        super.init()
        session.automaticallyConfiguresCaptureDeviceForWideColor = false
    }

    var focusDiopters: Float? { focusState.value.diopters }
    var focusSettled: Bool { focusState.value.settled }

    func open(_ info: CameraInfo, size: FrameSize, setup: CameraSetup) {
        sessionQueue.async {
            self.closeNow()
            self.info = info
            self.size = size
            self.setup = setup
            self.start(self.generation)
        }
    }

    func setSize(_ size: FrameSize) {
        sessionQueue.async {
            guard size != self.size else { return }
            self.size = size
            self.reconfigure()
        }
    }

    func apply(_ setup: CameraSetup) {
        sessionQueue.async {
            guard setup != self.setup else { return }
            let rate = setup.fps != self.setup.fps
            self.setup = setup
            if rate { self.reconfigure() } else { self.applyControls() }
        }
    }

    func setWhiteBalance(_ wb: CameraWhiteBalance) {
        sessionQueue.async {
            guard wb != self.whiteBalance else { return }
            self.whiteBalance = wb
            self.applyControls()
        }
    }

    /// No more frames a second than `fps`, whatever the setup asks; nil lifts
    /// it. The format, and with it the camera matrix, stays.
    func limitRate(_ fps: Int?) {
        sessionQueue.async {
            guard fps != self.rateLimit else { return }
            self.rateLimit = fps
            self.applyControls()
        }
    }

    /// Runs `block` on the camera's queue after what was asked before it.
    func whenApplied(_ block: @escaping () -> Void) {
        sessionQueue.async(execute: block)
    }

    func refocus() {
        sessionQueue.async {
            guard !self.setup.manualFocus, let device = self.activeDevice.value,
                  device.isFocusModeSupported(.continuousAutoFocus) else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported { device.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5) }
                // setting the mode again starts a new run
                device.focusMode = .continuousAutoFocus
                device.unlockForConfiguration()
            } catch {
                self.report("cannot focus: \(error.localizedDescription)")
            }
        }
    }

    /// Nil while no camera is open.
    func meter() -> CameraMeter? {
#if targetEnvironment(simulator)
        let s = videoQueue.sync { demoRecord }
        guard demoPicture.value != nil else { return nil }
        return CameraMeter(
            exposureNs: s.manualExposure ? Int64(s.exposureUs) * 1000 : 8_000_000, iso: s.manualExposure ? s.iso : 100,
            lensPosition: s.manualFocus ? FocusScale.lensPosition(diopters: s.focusDiopters) : 0.7,
            whiteBalance: [2.0, 1.0, 1.0, 1.8], manualWhiteBalance: true, focusing: false, exposing: false, balancing: false
        )
#else
        guard let d = activeDevice.value else { return nil }
        let g = d.deviceWhiteBalanceGains
        return CameraMeter(
            exposureNs: Int64(d.exposureDuration.seconds * 1e9), iso: Int(d.iso.rounded()), lensPosition: d.lensPosition,
            whiteBalance: [g.redGain, g.greenGain, g.greenGain, g.blueGain],
            manualWhiteBalance: d.isLockingWhiteBalanceWithCustomDeviceGainsSupported,
            focusing: d.isAdjustingFocus, exposing: d.isAdjustingExposure, balancing: d.isAdjustingWhiteBalance
        )
#endif
    }

    func setStills(_ on: Bool) {
        sessionQueue.async {
            guard on != self.stillsOn else { return }
            self.stillsOn = on
            if !on { self.failShots("the photo stream changed before the photograph was taken") }
            self.reconfigure()
        }
    }

    func captureStill(tag: String?) {
        sessionQueue.async { self.takeStill(tag) }
    }

    /// The film stays over `close` and `open`, until its owner takes it out.
    func setFilm(_ e: FilmEncoder?) { film.value = e }

    /// Takes `e` out, unless another film took its place meanwhile.
    func removeFilm(_ e: FilmEncoder) {
        film.with { f in
            if f === e { f = nil }
        }
    }

    func close(_ done: @escaping () -> Void) {
        sessionQueue.async {
            self.closeNow()
            self.whiteBalance = .auto
            DispatchQueue.main.async(execute: done)
        }
    }

    // MARK: On the session queue

    private func report(_ why: String) {
        DispatchQueue.main.async { self.onError?(why) }
    }

    private func stillFailed(_ why: String, _ fatal: Bool, _ tag: String?) {
        DispatchQueue.main.async { self.onStillFailed?(why, fatal, tag) }
    }

    private func closeNow() {
        generation += 1
        failShots("the camera closed before the photograph came")
#if targetEnvironment(simulator)
        demoTimer?.cancel()
        demoTimer = nil
        videoQueue.sync {
            demoBuffer = nil
            demoPicture.value = nil
        }
#else
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers = []
        pressure?.invalidate()
        pressure = nil
        if session.isRunning { session.stopRunning() }
        videoOutput?.setSampleBufferDelegate(nil, queue: nil)
        // no frame is under way once this returns
        videoQueue.sync {}
        session.beginConfiguration()
        for i in session.inputs { session.removeInput(i) }
        for o in session.outputs { session.removeOutput(o) }
        session.commitConfiguration()
        input = nil
        videoOutput = nil
        photoOutput = nil
#endif
        activeDevice.value = nil
        focusState.value = (nil, false)
        // after the last frame: the film's chunk under way is closed
        holdFilm()
        info = nil
    }

    /// No frame comes for a while: the film stands until `resumeFilm`.
    private func holdFilm() {
        guard let info, let f = film.value, f.cameraStopped() else { return }
        heldFilmCamera = info.id
    }

    /// Frames come again: the film goes on, unless another camera gives them.
    private func resumeFilm() {
        guard let info, let f = film.value else { return }
        if let held = heldFilmCamera, held != info.id, f.isHeld {
            f.refuse("the camera changed to \(info.id), the film is camera \(held)'s")
            return
        }
        f.cameraStarted()
    }

    private func start(_ gen: Int) {
        guard gen == generation, let info else { return }
#if targetEnvironment(simulator)
        startDemo()
        resumeFilm()
#else
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            break
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in
                self.sessionQueue.async {
                    guard gen == self.generation else { return }
                    if ok { self.start(gen) } else { self.report("no camera permission") }
                }
            }
            return
        default:
            report("no camera permission")
            return
        }
        guard let device = AVCaptureDevice.default(CameraInfo.deviceType(info.id), for: .video, position: .back) else {
            report("camera \(info.id) is not there")
            return
        }
        activeDevice.value = device
        guard configure() else { return }
        run(device)
#endif
    }

#if !targetEnvironment(simulator)
    private func run(_ device: AVCaptureDevice) {
        observe(device)
        session.startRunning()
        // the torch takes hold only on a running session
        applyControls()
        resumeFilm()
    }

    private func sizeRefused(_ why: String) {
        guard let refused = onSizeFailed else {
            report(why)
            return
        }
        let s = size
        DispatchQueue.main.async { refused(s) }
    }
#endif

    private func reconfigure() {
        guard info != nil else { return }
#if targetEnvironment(simulator)
        let s = size, c = setup
        videoQueue.sync {
            demoSize = s
            demoRecord = c
            demoBuffer = nil
        }
        if stillsOn == false { failShots("the photo stream is off") }
#else
        guard let device = activeDevice.value else { return }
        failShots("the photo stream was rebuilt before the photograph came")
        guard configure() else { return }
        // no observers: the size the camera was opened with was refused, so it never ran
        if observers.isEmpty { run(device) } else { applyControls() }
#endif
    }

#if !targetEnvironment(simulator)
    /// Inputs, outputs and the format for the size and rate asked for.
    private func configure() -> Bool {
        guard let device = activeDevice.value else { return false }
        guard let format = CameraFormats.best(device, size: size, fps: setup.fps) else {
            sizeRefused("the camera cannot stream \(size)")
            return false
        }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        if session.canSetSessionPreset(.inputPriority) { session.sessionPreset = .inputPriority }
        if input == nil {
            do {
                let i = try AVCaptureDeviceInput(device: device)
                guard session.canAddInput(i) else {
                    report("cannot open the camera: it takes no input")
                    return false
                }
                session.addInput(i)
                input = i
            } catch {
                report("cannot open the camera: \(error.localizedDescription)")
                return false
            }
        }
        if videoOutput == nil {
            let v = AVCaptureVideoDataOutput()
            v.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
            v.alwaysDiscardsLateVideoFrames = true
            v.setSampleBufferDelegate(self, queue: videoQueue)
            guard session.canAddOutput(v) else {
                report("cannot configure the camera: it takes no video output")
                return false
            }
            session.addOutput(v)
            // the format's own size, not one fit for a preview
            v.automaticallyConfiguresOutputBufferDimensions = false
            v.deliversPreviewSizedOutputBuffers = false
            videoOutput = v
        }
        if stillsOn, photoOutput == nil {
            let p = AVCapturePhotoOutput()
            if session.canAddOutput(p) {
                session.addOutput(p)
                photoOutput = p
            } else {
                stillsOn = false
                stillFailed("the camera cannot add photos to a \(size) video", true, nil)
            }
        } else if !stillsOn, let p = photoOutput {
            session.removeOutput(p)
            photoOutput = nil
        }
        do {
            try device.lockForConfiguration()
        } catch {
            report("cannot configure the camera: \(error.localizedDescription)")
            return false
        }
        device.activeFormat = format
        if format.supportedColorSpaces.contains(.sRGB) { device.activeColorSpace = .sRGB }
        if format.isVideoHDRSupported {
            device.automaticallyAdjustsVideoHDREnabled = false
            device.isVideoHDREnabled = false
        }
        if device.isGeometricDistortionCorrectionSupported { device.isGeometricDistortionCorrectionEnabled = false }
        if device.isLowLightBoostSupported { device.automaticallyEnablesLowLightBoostWhenAvailable = false }
        device.automaticallyAdjustsFaceDrivenAutoExposureEnabled = false
        device.isFaceDrivenAutoExposureEnabled = false
        device.automaticallyAdjustsFaceDrivenAutoFocusEnabled = false
        device.isFaceDrivenAutoFocusEnabled = false
        device.unlockForConfiguration()

        if let c = videoOutput?.connection(with: .video) {
            // the sensor's own rows and columns
            if c.isVideoRotationAngleSupported(0) { c.videoRotationAngle = 0 }
            if c.isVideoStabilizationSupported { c.preferredVideoStabilizationMode = .off }
            if c.isCameraIntrinsicMatrixDeliverySupported { c.isCameraIntrinsicMatrixDeliveryEnabled = true }
        }
        if let p = photoOutput {
            if let dims = CameraFormats.stills(format).first {
                p.maxPhotoQualityPrioritization = .speed
                p.maxPhotoDimensions = dims
                // each of these would give a photograph exposed at another moment than it says
                if p.isZeroShutterLagSupported { p.isZeroShutterLagEnabled = false }
                if p.isResponsiveCaptureSupported { p.isResponsiveCaptureEnabled = false }
                if p.isFastCapturePrioritizationSupported { p.isFastCapturePrioritizationEnabled = false }
                if p.isAutoDeferredPhotoDeliverySupported { p.isAutoDeferredPhotoDeliveryEnabled = false }
                if let c = p.connection(with: .video), c.isVideoRotationAngleSupported(0) { c.videoRotationAngle = 0 }
            } else {
                session.removeOutput(p)
                photoOutput = nil
                stillsOn = false
                stillFailed("the camera offers no photo size with the shape of a \(size) video", true, nil)
            }
        }
        return true
    }

    /// A runtime error: after a reset of the media services, or when the
    /// session stopped and was not just started again, it starts once more;
    /// else the error is told.
    private func recover(from error: AVError?) {
        let now = HostClock.ns()
        let again = !session.isRunning && now - restartedNs >= 5_000_000_000
        guard error?.code == .mediaServicesWereReset || again else {
            report("camera error: \(error?.localizedDescription ?? "unknown")")
            return
        }
        restartedNs = now
        session.startRunning()
        applyControls()
    }

    private func observe(_ device: AVCaptureDevice) {
        let center = NotificationCenter.default
        let gen = generation
        observers.append(center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { [weak self] note in
            // the session starts again by itself; the film's chunk closes while the process still runs
            self?.sessionQueue.async {
                guard let self, gen == self.generation else { return }
                self.holdFilm()
            }
            let raw = note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int
            guard let why = raw.flatMap({ AVCaptureSession.InterruptionReason(rawValue: $0) }) else {
                self?.report("the camera was interrupted")
                return
            }
            switch why {
            case .videoDeviceNotAvailableInBackground:
                // the app left the screen: nothing to tell
                break
            case .videoDeviceInUseByAnotherClient:
                self?.report("the camera was taken by another app")
            case .videoDeviceNotAvailableWithMultipleForegroundApps:
                self?.report("the camera is not available beside another app")
            case .videoDeviceNotAvailableDueToSystemPressure:
                self?.report("the camera stopped: the phone is too hot")
            default:
                self?.report("the camera was interrupted")
            }
        })
        observers.append(center.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil) { [weak self] _ in
            self?.sessionQueue.async {
                guard let self, gen == self.generation else { return }
                // an interruption puts the torch out
                self.applyControls()
                self.resumeFilm()
            }
            DispatchQueue.main.async { self?.onRecovered?() }
        })
        observers.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? AVError
            self?.sessionQueue.async {
                guard let self, gen == self.generation else { return }
                self.recover(from: error)
            }
        })
        pressure = device.observe(\.systemPressureState, options: [.initial, .new]) { [weak self] d, _ in
            let level = d.systemPressureState.level
            let critical = level == .critical || level == .shutdown
            let hot = critical || level == .serious
            DispatchQueue.main.async { self?.onHeat?(hot) }
            if critical { self?.report("the phone is too hot: the camera slows down or stops") }
        }
    }
#endif

    private func applyControls() {
#if targetEnvironment(simulator)
        let s = size, c = setup
        videoQueue.sync {
            demoSize = s
            demoRecord = c
        }
#else
        guard let device = activeDevice.value else { return }
        do {
            try device.lockForConfiguration()
        } catch {
            report("camera settings failed: \(error.localizedDescription)")
            return
        }
        defer { device.unlockForConfiguration() }
        let format = device.activeFormat
        let ranges = format.videoSupportedFrameRateRanges
        let fastest = ranges.map(\.maxFrameRate).max() ?? 30
        let slowest = ranges.map(\.minFrameRate).min() ?? 1
        let wanted = min(setup.fps, rateLimit ?? setup.fps)
        let rate = min(max(Double(wanted), slowest), fastest)
        let manualExposure = setup.manualExposure && device.isExposureModeSupported(.custom)
        let exposure = clamped(CMTime(value: Int64(setup.exposureUs), timescale: 1_000_000), format.minExposureDuration, format.maxExposureDuration)
        // a long manual exposure lengthens the frame
        var seconds = 1 / rate
        if manualExposure { seconds = min(max(seconds, exposure.seconds), 1 / slowest) }
        let frame = seconds > 1 / rate ? CMTime(seconds: seconds, preferredTimescale: 1_000_000) : CMTime(value: 1000, timescale: CMTimeScale((rate * 1000).rounded()))
        device.activeVideoMinFrameDuration = .invalid
        device.activeVideoMaxFrameDuration = .invalid
        device.activeVideoMaxFrameDuration = frame
        device.activeVideoMinFrameDuration = frame

        if setup.manualFocus, device.isLockingFocusWithCustomLensPositionSupported {
            device.setFocusModeLocked(lensPosition: FocusScale.lensPosition(diopters: setup.focusDiopters), completionHandler: nil)
        } else if device.isFocusModeSupported(.continuousAutoFocus) {
            // no range restriction: the scan works from 10 cm to well past the board
            if device.isAutoFocusRangeRestrictionSupported { device.autoFocusRangeRestriction = .none }
            if device.isSmoothAutoFocusSupported { device.isSmoothAutoFocusEnabled = true }
            if device.isFocusPointOfInterestSupported { device.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5) }
            device.focusMode = .continuousAutoFocus
        }

        if manualExposure {
            let iso = min(max(Float(setup.iso), format.minISO), format.maxISO)
            device.setExposureModeCustom(duration: exposure, iso: iso, completionHandler: nil)
        } else {
            // auto exposure may not lengthen the frames
            device.activeMaxExposureDuration = clamped(CMTime(value: 1000, timescale: CMTimeScale((rate * 1000).rounded())), format.minExposureDuration, format.maxExposureDuration)
            if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
            let bias = min(max(Float(setup.exposureComp) / 10, device.minExposureTargetBias), device.maxExposureTargetBias)
            device.setExposureTargetBias(bias, completionHandler: nil)
        }

        switch whiteBalance {
        case .gains(let g) where g.count == 4 && device.isLockingWhiteBalanceWithCustomDeviceGainsSupported:
            let top = device.maxWhiteBalanceGain
            let gains = AVCaptureDevice.WhiteBalanceGains(
                redGain: min(max(g[0], 1), top), greenGain: min(max(g[1], 1), top), blueGain: min(max(g[3], 1), top))
            device.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
        case .gains, .hold:
            if device.isWhiteBalanceModeSupported(.locked) { device.whiteBalanceMode = .locked }
        case .auto:
            if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { device.whiteBalanceMode = .continuousAutoWhiteBalance }
        }

        if device.hasTorch, device.isTorchAvailable {
            let mode: AVCaptureDevice.TorchMode = setup.torch ? .on : .off
            if device.isTorchModeSupported(mode) { device.torchMode = mode }
        }
#endif
    }

    private func clamped(_ t: CMTime, _ low: CMTime, _ high: CMTime) -> CMTime {
        CMTimeMaximum(low, CMTimeMinimum(t, high))
    }

    // MARK: Frames

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer), let device = activeDevice.value,
              let ts = hostNs(CMSampleBufferGetPresentationTimeStamp(sampleBuffer), from: session.synchronizationClock) else { return }
        let number = frameNumber.with { n -> Int64 in
            n += 1
            return n
        }
        let lens = device.lensPosition
        let fixed = !device.isLockingFocusWithCustomLensPositionSupported
        let moving = device.isAdjustingFocus
        let diopters: Float = fixed ? 0 : FocusScale.diopters(lensPosition: lens)
        focusState.value = (diopters, device.focusMode == .locked || !moving)
        var duration = CMSampleBufferGetDuration(sampleBuffer)
        if !duration.isValid || duration.seconds <= 0 { duration = device.activeVideoMinFrameDuration }
        var intrinsic: [Float]?
        if let data = CMGetAttachment(sampleBuffer, key: kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix, attachmentModeOut: nil) as? Data,
           data.count >= MemoryLayout<matrix_float3x3>.size {
            let m = data.withUnsafeBytes { $0.loadUnaligned(as: matrix_float3x3.self) }
            intrinsic = [m.columns.0.x, m.columns.1.y, m.columns.2.x, m.columns.2.y, m.columns.1.x]
        }
        let record = FilmFrame(
            tsNs: ts, frameNumber: number,
            exposureNs: Int64(device.exposureDuration.seconds * 1e9), iso: Int(device.iso.rounded()),
            durationNs: duration.isValid ? Int64(duration.seconds * 1e9) : nil,
            focusDiopters: diopters, lensPosition: lens, focalLengthMm: nil, lensMoving: moving, intrinsic: intrinsic
        )
        deliver(CameraFrame(pixels: pixels, sample: sampleBuffer, record: record))
    }

    private func deliver(_ frame: CameraFrame) {
        film.value?.encode(frame)
        onFrame?(frame)
    }

    // MARK: Stills

    private func takeStill(_ tag: String?) {
        guard stillsOn else {
            stillFailed("no still stream", false, tag)
            return
        }
#if targetEnvironment(simulator)
        let gen = generation
        videoQueue.async {
            guard let pixels = self.demoBuffer, let jpeg = self.demoJpeg(pixels) else {
                self.stillFailed("camera not ready", false, tag)
                return
            }
            let ts = HostClock.ns()
            let w = CVPixelBufferGetWidth(pixels), h = CVPixelBufferGetHeight(pixels)
            self.sessionQueue.async {
                guard gen == self.generation else {
                    self.stillFailed("the camera closed before the photograph came", false, tag)
                    return
                }
                self.stillQueue.async {
                    self.onStill?(StillPhoto(jpeg: jpeg, timestampNs: ts, width: w, height: h, exposureNs: 8_000_000, iso: 100, focusDiopters: 3, tag: tag))
                }
            }
        }
#else
        guard let output = photoOutput, session.isRunning, output.connection(with: .video)?.isActive == true,
              output.availablePhotoCodecTypes.contains(.jpeg) else {
            stillFailed("the camera is not ready for a photograph", false, tag)
            return
        }
        let settings = AVCapturePhotoSettings(format: [
            AVVideoCodecKey: AVVideoCodecType.jpeg,
            AVVideoCompressionPropertiesKey: [AVVideoQualityKey: 0.95],
        ])
        settings.maxPhotoDimensions = output.maxPhotoDimensions
        settings.photoQualityPrioritization = .speed
        settings.flashMode = .off
        let shot = PhotoShot(tag: tag, clock: session.synchronizationClock)
        let key = ObjectIdentifier(shot)
        shot.diopters = focusState.value.diopters
        shot.done = { [weak self] result in
            guard let self else { return }
            self.sessionQueue.async { self.shots[key] = nil }
            switch result {
            case .success(let still):
                self.stillQueue.async { self.onStill?(still) }
            case .failure(let error):
                self.stillFailed(error.description, false, tag)
            }
        }
        shots[key] = shot
        // a still the camera says nothing more about must not wait for ever
        let exposureMs = setup.manualExposure ? setup.exposureUs / 1000 : 0
        let waitMs = 10_000 + 2 * exposureMs
        sessionQueue.asyncAfter(deadline: .now() + .milliseconds(waitMs)) { [weak shot] in
            shot?.fail("the camera delivered no photograph within \(waitMs) ms")
        }
        output.capturePhoto(with: settings, delegate: shot)
#endif
    }

    private func failShots(_ why: String) {
        let all = Array(shots.values)
        shots = [:]
        for s in all { s.fail(why) }
    }

#if targetEnvironment(simulator)
    // MARK: The simulator's drawn camera

    private func startDemo() {
        let s = size, c = setup
        videoQueue.sync {
            demoSize = s
            demoRecord = c
            demoBuffer = nil
        }
        let timer = DispatchSource.makeTimerSource(queue: videoQueue)
        timer.schedule(deadline: .now() + .milliseconds(66), repeating: .milliseconds(66))
        timer.setEventHandler { [weak self] in self?.demoFrame() }
        timer.resume()
        demoTimer = timer
    }

    private func demoFrame() {
        let w = demoSize.width, h = demoSize.height
        let ts = HostClock.ns()
        var made: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, attributes, &made)
        guard let pixels = made else { return }
        draw(pixels, tsNs: ts)
        CVBufferSetAttachment(pixels, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_601_4, .shouldPropagate)
        demoBuffer = pixels

        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels, formatDescriptionOut: &format)
        guard let format else { return }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 66_000, timescale: 1_000_000),
            presentationTimeStamp: CMTime(value: ts / 1000, timescale: 1_000_000), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: pixels, formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return }

        demoPicture.value = ciContext.createCGImage(CIImage(cvPixelBuffer: pixels), from: CGRect(x: 0, y: 0, width: w, height: h))
        let s = demoRecord
        let diopters: Float = s.manualFocus ? s.focusDiopters : 3
        focusState.value = (diopters, true)
        let number = frameNumber.with { n -> Int64 in
            n += 1
            return n
        }
        let f = Float(Double(w) / 2 / tan(69.0 * Double.pi / 360))
        let record = FilmFrame(
            tsNs: ts, frameNumber: number,
            exposureNs: s.manualExposure ? Int64(s.exposureUs) * 1000 : 8_000_000, iso: s.manualExposure ? s.iso : 100,
            durationNs: 66_000_000, focusDiopters: diopters, lensPosition: FocusScale.lensPosition(diopters: diopters),
            focalLengthMm: nil, lensMoving: false, intrinsic: [f, f, Float(w) / 2, Float(h) / 2, 0])
        deliver(CameraFrame(pixels: pixels, sample: sample, record: record))
    }

    /// A grey gradient with a ChArUco-like board and a red laser stripe.
    private func draw(_ pixels: CVPixelBuffer, tsNs: Int64) {
        CVPixelBufferLockBaseAddress(pixels, [])
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        let w = CVPixelBufferGetWidth(pixels), h = CVPixelBufferGetHeight(pixels)
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixels, 0), let uvBase = CVPixelBufferGetBaseAddressOfPlane(pixels, 1) else { return }
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0), uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 1)
        let luma = yBase.assumingMemoryBound(to: UInt8.self)
        let chroma = uvBase.assumingMemoryBound(to: UInt8.self)

        var row = [UInt8](repeating: 0, count: w)
        for x in 0..<w { row[x] = UInt8(60 + 90 * x / w) }
        for y in 0..<h {
            row.withUnsafeBufferPointer { p in
                if let base = p.baseAddress { memcpy(luma + y * yStride, base, w) }
            }
        }
        memset(uvBase, 128, uvStride * (h / 2))

        func fill(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double, _ value: Int32) {
            let left = max(0, Int(x0)), right = min(w, Int(x1)), top = max(0, Int(y0)), bottom = min(h, Int(y1))
            guard right > left, bottom > top else { return }
            for y in top..<bottom { memset(luma + y * yStride + left, value, right - left) }
        }

        let board = DemoScene.board(tsNs: tsNs, width: w, height: h)
        let sq = board.square
        let side = sq * Double(DemoScene.squares)
        fill(board.x - sq / 2, board.y - sq / 2, board.x + side + sq / 2, board.y + side + sq / 2, 225)
        for j in 0..<DemoScene.squares {
            for i in 0..<DemoScene.squares {
                let x = board.x + Double(i) * sq, y = board.y + Double(j) * sq
                if (i + j) % 2 == 0 {
                    fill(x, y, x + sq, y + sq, 30)
                } else {
                    // a marker: its border and a few cells of its code
                    let m = sq * 0.15, cell = sq * 0.7 / 6
                    fill(x + m, y + m, x + sq - m, y + sq - m, 30)
                    for b in 0..<16 where (b * 7 + i * 3 + j * 5) % 3 == 0 {
                        let cx = x + m + cell * Double(1 + b % 4), cy = y + m + cell * Double(1 + b / 4)
                        fill(cx, cy, cx + cell, cy + cell, 225)
                    }
                }
            }
        }

        var x = board.x
        while x < board.x + side {
            let y = DemoScene.stripeY(x: x, tsNs: tsNs, width: w, height: h)
            let px = Int(x), py = Int(y)
            if px >= 0, px + 1 < w, py >= 1, py + 2 < h {
                for dy in -1...1 {
                    luma[(py + dy) * yStride + px] = 140
                    luma[(py + dy) * yStride + px + 1] = 140
                    let at = (py + dy) / 2 * uvStride + px / 2 * 2
                    chroma[at] = 90
                    chroma[at + 1] = 235
                }
            }
            x += 2
        }
    }

    private func demoJpeg(_ pixels: CVPixelBuffer) -> Data? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        return ciContext.jpegRepresentation(of: CIImage(cvPixelBuffer: pixels), colorSpace: space, options: [quality: 0.9])
    }
#endif
}

/// One photograph from the request to its answer, which comes once.
private final class PhotoShot: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    private let tag: String?
    private let clock: CMClock?
    private let answered = Locked(false)
    var diopters: Float?
    var done: ((Result<StillPhoto, HostedCameraError>) -> Void)?

    init(tag: String?, clock: CMClock?) {
        self.tag = tag
        self.clock = clock
    }

    private func answer(_ result: Result<StillPhoto, HostedCameraError>) {
        let first = answered.with { a -> Bool in
            defer { a = true }
            return !a
        }
        if first { done?(result) }
    }

    func fail(_ why: String) { answer(.failure(HostedCameraError(description: why))) }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: (any Error)?) {
        if let error {
            fail("still capture failed: \(error.localizedDescription)")
            return
        }
        guard let jpeg = photo.fileDataRepresentation() else {
            fail("the camera gave no JPEG")
            return
        }
        // the video frames' clock: the engine poses the photograph by it
        guard let ts = hostNs(photo.timestamp, from: clock) else {
            fail("the photograph has no timestamp")
            return
        }
        let exif = photo.metadata[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let exposure = (exif?[kCGImagePropertyExifExposureTime as String] as? Double).map { Int64($0 * 1e9) }
        let iso = (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [Int])?.first
        let dims = photo.resolvedSettings.photoDimensions
        answer(.success(StillPhoto(
            jpeg: jpeg, timestampNs: ts, width: Int(dims.width), height: Int(dims.height),
            exposureNs: exposure, iso: iso, focusDiopters: diopters, tag: tag)))
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: (any Error)?) {
        if let error { fail("still capture failed: \(error.localizedDescription)") }
    }
}
