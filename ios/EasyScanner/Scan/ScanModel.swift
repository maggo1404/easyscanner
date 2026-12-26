import AVFoundation
import Foundation
import Observation
import UIKit

/// One button of the panel. The model performs it by its `id`, from the state
/// at the moment of the press.
struct PanelAction: Identifiable, Equatable {
    let id: ScanModel.ActionID
    let title: String
    var enabled = true
    var destructive = false
    /// A second action on a long press.
    var longPress: ScanModel.ActionID? = nil
}

struct PanelProgress: Equatable {
    let current: Int
    let total: Int

    var fraction: Double { total > 0 ? min(1, max(0, Double(current) / Double(total))) : 0 }
}

/// What the panel shows for the step (guided) or mode (expert) on screen: a
/// title with its kicker, what to do, how it goes (the live read-out, in
/// monospace), one primary action and up to three secondary ones.
struct PanelState: Equatable {
    var kicker = ""
    var title = ""
    var hint = ""
    /// What the hint leaves out, shown on request.
    var more = ""
    var live = ""
    var progress: PanelProgress? = nil
    var primary: PanelAction? = nil
    var secondary: [PanelAction] = []
}

/// A status chip over the camera picture.
struct ScanChip: Identifiable, Equatable {
    enum Kind: Hashable { case board, gyro, cloud, gate, fps, pc }
    /// `cloudPending` and `cloudConfirmed` are the legend's first and last colours.
    enum Tone { case success, warning, danger, muted, accent, cloudPending, cloudConfirmed }

    let kind: Kind
    let text: String
    let tone: Tone

    var id: Kind { kind }
}

/// The scan's setup form.
struct SetupForm: Equatable {
    enum Trigger: String, CaseIterable { case interval, motion, both }
    /// Photo rate presets: how often a photo is taken.
    enum Rate: CaseIterable {
        case fewer, normal, more

        var intervalS: Double { self == .fewer ? 8 : self == .normal ? 5 : 3 }
        var moveMm: Double { self == .fewer ? 80 : self == .normal ? 50 : 30 }
        var turnDeg: Double { self == .fewer ? 15 : self == .normal ? 10 : 6 }
    }
    /// Object size presets: the working volume's height over the board.
    /// `custom` keeps a height that is none of them.
    enum ObjectSize: CaseIterable { case small, medium, boardSize, custom }
    enum Laser: String, CaseIterable { case red, green, auto }

    var photos = true
    var trigger = Trigger.both
    var rate = Rate.normal
    var size = ObjectSize.boardSize
    var customHeightMm = 0.0
    var laser = Laser.red
    var keepRaw = false

    /// The working volume's height in mm; 0 = the board's own size.
    var heightMm: Double {
        switch size {
        case .small: 80
        case .medium: 160
        case .boardSize: 0
        case .custom: max(0, customHeightMm)
        }
    }
}

/// A question the scan screen asks.
enum ScanAlert: Identifiable, Equatable {
    case recalibrate(sessionOpen: Bool)
    case discard
    /// The stream to the PC is over.
    case pcGone(why: String)
    /// Sessions that were never finished.
    case pending(count: Int, latest: String, photos: Int)

    enum Choice { case recalibrate, discard, usePhone, pcAgain, saveNow, cancel }

    struct Button: Identifiable {
        enum Role { case normal, destructive, cancel }

        let id: Choice
        let title: String
        var role = Role.normal
    }

    var id: String {
        switch self {
        case .recalibrate: "recalibrate"
        case .discard: "discard"
        case .pcGone: "pcGone"
        case .pending: "pending"
        }
    }

    var title: String {
        switch self {
        case .recalibrate: String(localized: "Recalibrate?")
        case .discard: String(localized: "Discard This Scan?")
        case .pcGone: String(localized: "The PC's Engine Is Gone")
        case .pending: String(localized: "Unsaved Scans")
        }
    }

    var message: String {
        switch self {
        case .recalibrate(let open):
            return open
                ? String(localized: "The four calibration steps start again from the board. The open scan ends; its files are kept in the Files app.")
                : String(localized: "The four calibration steps start again from the board.")
        case .discard:
            return String(localized: "Its points and photos are deleted from the \(DeviceName.current).")
        case .pcGone(let reason):
            let why = DisplayText.reason(reason)
            let over = String(localized: "The stream to the PC is over: \(why)")
            let ask = String(localized: "Run the engine on this \(DeviceName.current) instead? It can be moved back in Settings → Advanced → Engine.")
            return over + "\n\n" + ask
        case .pending(let count, let latest, let photos):
            return String(localized: "\(count) scan(s) were never finished (latest \(latest), \(photos) photos). Save them now?")
        }
    }

    var buttons: [Button] {
        let cancel = Button(id: .cancel, title: String(localized: "Cancel"), role: .cancel)
        switch self {
        case .recalibrate:
            return [Button(id: .recalibrate, title: String(localized: "Recalibrate")), cancel]
        case .discard:
            return [Button(id: .discard, title: String(localized: "Discard"), role: .destructive), cancel]
        case .pcGone:
            return [Button(id: .usePhone, title: String(localized: "Use This \(DeviceName.current)")),
                    Button(id: .pcAgain, title: String(localized: "Try the PC Again")), cancel]
        case .pending:
            return [Button(id: .saveNow, title: String(localized: "Save Now")),
                    Button(id: .cancel, title: String(localized: "Later"), role: .cancel)]
        }
    }
}

/// Files to hand to the share sheet.
struct ShareRequest: Identifiable {
    let id = UUID()
    let urls: [URL]
}

/// The session the Saved step is about.
struct LastSaved: Equatable {
    let name: String
    let folder: URL
    /// `scan.ply`, when the cloud had confirmed points.
    let ply: URL?
}

enum CameraPermission { case unknown, granted, denied }

/// The scanner screen without its views: the guided steps (board → focus →
/// camera → laser plane → scan → saved), or in expert mode the four modes:
/// viewfinder, camera (intrinsics) calibration, laser-plane calibration and
/// scanning. It holds the state and the actions.
///
/// The engine runs on this iPhone (`LocalEngine`), or with Settings →
/// Advanced → Engine on a PC (`PhoneLed`, `docs/STREAM.md` "Phone-led"): the
/// screen then streams the camera and the sensors to the PC and drives its
/// engine through the same calls, the PC's results drawn and acted on as the
/// iPhone's own; a chip says how the PC is reached.
///
/// Everything observable is touched on the main thread. The engine's and the
/// camera's threads reach only the values behind locks.
@Observable final class ScanModel: ScanEngineListener {
    enum Mode: Int, CaseIterable { case view, camera, laser, scan }

    enum ActionID: Hashable {
        // expert
        case toggleLaser, calibToggle, calibCapture, calibReset, forgetIntrinsics
        case planeToggle, forgetPlane, scanToggleExpert, exportPly, cloudClear, photosToggle
        // guided
        case confirmBoard, changeBoard, lockFocus, useCalibratedFocus, back, cameraCheck, laserToggle
        case startScanning, toggleScan, finish, discard, newScan, sharePly, shareZip
        // both
        case planeForce, photoSnap
    }

    /// What this launch has done of the guided flow: every launch calibrates
    /// afresh before it may scan, and every scan asks for its setup.
    private struct Launch {
        var boardConfirmed = false
        var focusLocked = false
        var cameraReady = false
        var planeReady = false
        var setupDone = false
    }

    private struct Engines {
        var local: LocalEngine?
        var remote: PhoneLed?
    }

    /// Delivered frame rate from sensor timestamps (smoothed).
    private struct FpsMeter {
        var fps = 0.0
        private var last: Int64 = 0

        mutating func tick(_ ts: Int64) {
            if last != 0, ts > last {
                let now = 1e9 / Double(ts - last)
                fps = fps == 0 ? now : fps * 0.9 + now * 0.1
            }
            last = ts
        }
    }

    /// What the open stream to the PC films: another needs another stream.
    private struct RemoteKey {
        let cameraId: String
        let size: FrameSize
        let fps: Int
    }

    private static let hudPeriodMs = 100
    /// The fewest frames a second asked of a hot camera.
    private static let hotFpsFloor = 10
    /// The read-out's value column (the longest label is CALIBRATED).
    private static let kvColumn = 11
    /// How a command's answer begins when the engine, or the way to a PC's, did not run it (`docs/STREAM.md`, COMMAND_ANSWER).
    private static let refused = "refused:"

    /// Manual focus is switched off once per process: a new launch focuses afresh.
    private static var focusReleased = false
    /// Unfinished sessions are offered once per process.
    private static var pendingOffered = false

    // MARK: Observable state

    let camera = CameraController()

    private(set) var step: Step = .board
    private(set) var mode: Mode = .view
    /// The strip: the calibration's steps, or the four expert modes; empty when there is none.
    private(set) var steps: [StepItem] = []
    private(set) var panel = PanelState()
    /// A message that stands in the hint's place until the panel is drawn again.
    private(set) var statusText: String?
    private(set) var chips: [ScanChip] = []
    private(set) var pcChip: ScanChip?
    private(set) var legendVisible = false
    private(set) var hudText = ""
    private(set) var showHud = false
    private(set) var scanOn = false
    private(set) var sessionOpen = false
    private(set) var isExpert = false
    /// The scan step's "Scan setup" and "Recalibrate".
    private(set) var showScanBar = false
    private(set) var setupButtonEnabled = false
    private(set) var recalibrateEnabled = false
    private(set) var showSetupForm = false
    var setup = SetupForm()
    var showBoardPicker = false
    private(set) var currentBoard = AppSettings.boardPresets[2].board
    var alert: ScanAlert?
    /// Set to show; the screen sets it back to nil. A `.danger` one stays until tapped.
    var toast: ToastMessage?
    var share: ShareRequest?
    private(set) var lastSaved: LastSaved?
    private(set) var cameraPermission = CameraPermission.unknown
    /// A PC controls the iPhone (hosted mode): the camera is not this screen's.
    private(set) var hostedActive = false
    /// The camera in use, for the preview's and the overlay's geometry.
    private(set) var cameraInfo: CameraInfo?

    var boardPresets: [AppSettings.BoardPreset] { AppSettings.boardPresets }

    // MARK: Shared with the engine's and the camera's threads

    @ObservationIgnored private let engines = Locked(Engines())
    @ObservationIgnored private let infoRef = Locked<CameraInfo?>(nil)
    @ObservationIgnored private let governor = Locked<ResolutionGovernor?>(nil)
    /// The open photo session's folder.
    @ObservationIgnored private let photoDirRef = Locked<URL?>(nil)
    /// The open session's device capture (Settings → Keep raw data,
    /// `docs/CAPTURE.md`); nil without. It holds the resolution governor.
    @ObservationIgnored private let captureRef = Locked<DeviceCapture?>(nil)
    @ObservationIgnored private let fps = Locked(FpsMeter())
    @ObservationIgnored private let hudPending = Locked(false)

    // MARK: Main thread only

    /// Where the engine runs: another place in the settings makes a new one.
    @ObservationIgnored private var engineAt: (host: String, port: Int)?
    @ObservationIgnored private var settings: AppSettings
    @ObservationIgnored private var messages = JSON.obj([:])
    @ObservationIgnored private var calibActive = false
    @ObservationIgnored private var planeActive = false
    /// The serial this side gave its photo session. The core echoes the serial
    /// of the last session it opened, so "off" with our serial means the core
    /// closed it, and results from before the session started are told apart.
    @ObservationIgnored private var photoSerial = 0
    @ObservationIgnored private var analysisSize: FrameSize?
    @ObservationIgnored private var stillsOn = false
    /// The camera reports serious system pressure, and whether its rate is limited for it.
    @ObservationIgnored private var hot = false
    @ObservationIgnored private var rateLimited = false
    @ObservationIgnored private var wizard = Wizard()
    @ObservationIgnored private var readiness = Readiness.nothing
    @ObservationIgnored private var launch = Launch()
    /// The full HUD over the picture: nil follows the mode (shown in expert mode), a tap sets it.
    @ObservationIgnored private var hudShown: Bool?
    @ObservationIgnored private var exporting: URL?
    @ObservationIgnored private var copyNote = "" {
        didSet { copyDetails = "" }
    }
    /// The saved files in full, on request.
    @ObservationIgnored private var copyDetails = ""
    @ObservationIgnored private var pcGoneOffered = false
    @ObservationIgnored private var setupFilled = false
    @ObservationIgnored private var appeared = false
    /// The camera was (re)opened since the screen appeared.
    @ObservationIgnored private var cameraStarted = false
    /// This screen's hold on the camera (`CameraLease`), from its open to its close.
    @ObservationIgnored private var cameraHold: CameraLease.Hold?
    @ObservationIgnored private var leaseWaiting = false
    @ObservationIgnored private var remoteKey: RemoteKey?
    @ObservationIgnored private var pendingDirs: [URL] = []
    @ObservationIgnored private var queuedAlerts: [ScanAlert] = []

    private var store: UserDefaults { .standard }

    private var engine: (any ScanEngine)? {
        let e = engines.value
        if let r = e.remote { return r.engine }
        return e.local
    }

    private var remote: PhoneLed? { engines.value.remote }
    private var local: LocalEngine? { engines.value.local }

    private var photoDir: URL? {
        get { photoDirRef.value }
        set {
            photoDirRef.value = newValue
            update(\.sessionOpen, newValue != nil)
        }
    }

    /// Debug builds only: `-ui_review` opens the flow as if this launch had
    /// calibrated, so the setup and scan screens can be reviewed in the
    /// simulator, which has neither a board nor a laser to calibrate with.
    private var uiReview: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("-ui_review")
        #else
        return false
        #endif
    }

    // MARK: Life

    init() {
        AppSettings.registerDefaults()
        if !Self.focusReleased {
            Self.focusReleased = true
            // the lens runs on autofocus until the Focus step locks it
            UserDefaults.standard.set(false, forKey: SettingKey.manualFocus)
        }
        settings = AppSettings.load()
        camera.onError = { [weak self] message in self?.engineError(message) }
        camera.onFrame = { [weak self] frame in self?.engines.value.local?.frame(frame) }
        camera.onStill = { [weak self] still in self?.stillArrived(still) }
        camera.onStillFailed = { [weak self] why, fatal, tag in self?.stillFailed(why, fatal: fatal, tag: tag) }
        camera.onSizeFailed = { [weak self] size in self?.fallBack(from: size) }
        camera.onHeat = { [weak self] hot in
            self?.hot = hot
            self?.easeHeat()
        }
        // drawn anew, the panel drops what the interruption said
        camera.onRecovered = { [weak self] in self?.renderPanel() }
        makeEngine()
        renderPanel()
    }

    /// The screen is on screen (Android's onResume): the camera opens.
    func appear() {
        appeared = true
        KeepAwake.scanScreen(true)
        startCamera()
    }

    /// The screen is gone or covered (onPause). The scan session stays open and
    /// carries on afterwards; its cloud goes to disk now, in case the process
    /// does not come back. In the background iOS is asked for the time that the
    /// checkpoint and the film's last chunk take.
    func disappear() {
        appeared = false
        let finished = backgroundTime("es-scan-pause")
        let work = DispatchGroup()
        if photoDir != nil, let engine = engine {
            work.enter()
            engine.command(.checkpoint, nil) { _ in work.leave() }
        }
        // the camera's close closes a film's chunk under way before it is done
        work.enter()
        releaseCamera { work.leave() }
        work.notify(queue: .main) { finished() }
        KeepAwake.scanScreen(false)
    }

    /// A background task, begun now; the returned call ends it, as does its
    /// running out. The screen calls in on the main thread.
    private func backgroundTime(_ name: String) -> @Sendable () -> Void {
        let task = Locked(UIBackgroundTaskIdentifier.invalid)
        let end: @Sendable () -> Void = {
            MainActor.assumeIsolated {
                let id = task.with { t -> UIBackgroundTaskIdentifier in
                    defer { t = .invalid }
                    return t
                }
                if id != .invalid { UIApplication.shared.endBackgroundTask(id) }
            }
        }
        MainActor.assumeIsolated {
            task.value = UIApplication.shared.beginBackgroundTask(withName: name) { end() }
        }
        return end
    }

    /// Settings changed elsewhere: take them, and reopen the camera with them.
    func settingsChanged() {
        if appeared {
            if photoDir != nil { engine?.command(.checkpoint) }
            releaseCamera()
            startCamera()
        } else {
            settings = AppSettings.load()
        }
        renderPanel()
    }

    /// Hosted mode wants the camera: close it until the next `appear`.
    func yieldCamera() {
        releaseCamera()
        update(\.hostedActive, true)
        status(String(localized: "A PC is controlling this \(DeviceName.current) (hosted mode). Stop that first."))
    }

    /// A new screen: the engine and everything this launch did go.
    func restart() {
        let dir = photoDir
        let oldRemote = remote
        let oldLocal = local
        if dir != nil { engine?.command(.checkpoint) }
        releaseCamera()
        // the engine goes after what is still waiting for it; only when it is gone does an open session get nothing more
        oldRemote?.close(camera: camera) {
            if let dir { OpenSessions.closed(dir) }
        }
        if let capture = captureRef.value {
            captureRef.value = nil
            capture.close(discard: false)
        }
        oldLocal?.release {
            if let dir { OpenSessions.closed(dir) }
        }
        engines.value = Engines()
        if stillsOn {
            camera.setStills(false)
            stillsOn = false
        }
        photoDir = nil
        governor.value = nil
        infoRef.value = nil
        cameraInfo = nil
        analysisSize = nil
        remoteKey = nil
        messages = JSON.obj([:])
        launch = Launch()
        wizard = Wizard()
        readiness = .nothing
        mode = .view
        calibActive = false
        planeActive = false
        scanOn = false
        hudShown = nil
        exporting = nil
        lastSaved = nil
        copyNote = ""
        pcGoneOffered = false
        setupFilled = false
        chips = []
        pcChip = nil
        legendVisible = false
        hudText = ""
        showHud = false
        statusText = nil
        alert = nil
        queuedAlerts = []
        settings = AppSettings.load()
        makeEngine()
        renderPanel()
        if appeared { startCamera() }
    }

    private func makeEngine() {
        engineAt = settings.engineAt
        if let at = engineAt {
            let r = PhoneLed(host: at.host, port: at.port, listener: self, motion: MotionSource.shared)
            engines.value = Engines(local: nil, remote: r)
            r.engine.onChange = { [weak self] in self?.renderLink() }
            r.engine.onNewHost = { [weak self] in self?.pcRestarted() }
        } else {
            let l = LocalEngine(dir: AppFiles.engine, listener: self, motion: MotionSource.shared)
            engines.value = Engines(local: l, remote: nil)
        }
    }

    // MARK: For the picture

    /// The newest result, for the overlay: read every display frame, from any thread.
    var latest: FrameResult? {
        let e = engines.value
        if let r = e.remote { return r.engine.latest }
        return e.local?.latest
    }

    /// The overlay drew `r`: the PC's results are timed to this (STATUS result_latency_ms).
    func drawn(_ r: FrameResult) {
        engines.value.remote?.engine.drawn(r)
    }

    /// A tap on the picture shows or hides the full read-out.
    func toggleHud() {
        hudShown = !(hudShown ?? isExpert)
        update(\.showHud, hudShown ?? isExpert)
        renderHud()
    }

    // MARK: Camera

    /// Closes the camera and gives it up: the lease passes on once the session is closed.
    private func releaseCamera(then closed: (() -> Void)? = nil) {
        let held = cameraHold
        cameraHold = nil
        camera.close {
            held?.release()
            closed?()
        }
        local?.pauseMotion()
        remote?.pauseImu()
        cameraStarted = false
    }

    /// The camera for this screen (`CameraLease`); true when it holds it. Else
    /// it asks, and `startCamera` runs again once the last holder (hosted mode,
    /// stopping) has closed it, so the two never have the camera open at once.
    private func holdCamera() -> Bool {
        if cameraHold != nil { return true }
        let who = "the scan screen"
        let giveUp: (CameraLease.Hold) -> Void = { [weak self] hold in
            guard let self else {
                hold.release()
                return
            }
            if self.cameraHold === hold { self.releaseCamera() }
        }
        if let hold = CameraLease.shared.tryAcquire(who, revoke: giveUp) {
            cameraHold = hold
            return true
        }
        if leaseWaiting { return false }
        leaseWaiting = true
        CameraLease.shared.acquire(who, revoke: giveUp) { [weak self] hold in
            guard let self else {
                hold.release()
                return
            }
            self.leaseWaiting = false
            // gone meanwhile, hosted mode on again, or asked for already: not this screen's to open
            if !self.appeared || self.hostedRunning || hold.revoked {
                hold.release()
            } else {
                self.cameraHold = hold
                self.startCamera()
            }
        }
        return false
    }

    /// The camera refused `size`: one size smaller, and never this one again
    /// (MainActivity.fallBackFrom).
    private func fallBack(from size: FrameSize) {
        if remote != nil {
            // the stream films one size
            engineError(String(localized: "camera refused \(size.description) for the stream to the PC"))
            return
        }
        guard let sizes = infoRef.value?.analysisSizes else { return }
        guard let at = sizes.firstIndex(of: size), at + 1 < sizes.count else {
            engineError(String(localized: "camera session failed at \(size.description)"))
            return
        }
        let next = sizes[at + 1]
        status(String(localized: "camera refused \(size.description), using \(next.description)"))
        governor.with { $0?.limit(to: at + 1, nowNs: HostClock.ns()) }
        analysisSize = next
        camera.setSize(next)
    }

    private var hostedRunning: Bool {
        switch HostedService.shared.phase {
        case .starting, .running: true
        default: false
        }
    }

    private func cameraAllowed() -> Bool {
        #if targetEnvironment(simulator)
        update(\.cameraPermission, .granted)
        return true
        #else
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            update(\.cameraPermission, .granted)
            return true
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.update(\.cameraPermission, granted ? .granted : .denied)
                    if granted { self.startCamera() } else { self.status(String(localized: "Camera permission is required.")) }
                }
            }
            return false
        default:
            update(\.cameraPermission, .denied)
            status(String(localized: "Camera permission is required."))
            return false
        }
        #endif
    }

    private func sameEngine(_ a: (host: String, port: Int)?, _ b: (host: String, port: Int)?) -> Bool {
        a?.host == b?.host && a?.port == b?.port
    }

    /// (Re)read the settings and (re)open the camera with them.
    private func startCamera() {
        guard appeared, !cameraStarted else { return }
        update(\.hostedActive, hostedRunning)
        if hostedActive {
            let text = String(localized: "A PC is controlling this \(DeviceName.current) (hosted mode). Stop that first.")
            status(text)
            say(text, .warning)
            return
        }
        guard cameraAllowed() else { return }
        let st = AppSettings.load()
        if !sameEngine(st.engineAt, engineAt) {
            // the engine moved between this iPhone and a PC (Settings → Advanced → Engine)
            restart()
            return
        }
        guard holdCamera() else { return }
        cameraStarted = true
        settings = st
        if st.imu.wanted { local?.resumeMotion() } else { local?.pauseMotion() }
        renderPanel()
        let chosen = CameraInfo.choose(st.cameraId, fps: st.targetFps, maxLongSide: st.maxLongSide)
        guard let inf = chosen ?? CameraInfo.all(fps: st.targetFps, maxLongSide: st.maxLongSide).first,
              let largest = inf.analysisSizes.first else {
            status(String(localized: "No back camera found."))
            return
        }
        infoRef.value = inf
        cameraInfo = inf

        engine?.configure(st.nativeConfig(camera: inf, guess: inf.guess).text)
        if let r = remote {
            r.resumeImu()
            openForPc(r, inf, st)
            renderPanel()
            renderLink()
            return
        }
        let sizes = inf.analysisSizes
        // a device capture films at the size it opened with: the camera comes back at it
        var first = largest
        if captureRef.value != nil, let kept = analysisSize, sizes.contains(kept) { first = kept }
        if st.autoResolution {
            let g = ResolutionGovernor(sizes: sizes, targetFps: st.targetFps, startIndex: 0)
            g.reset(sizes.firstIndex(of: first) ?? 0, nowNs: HostClock.ns())
            governor.value = g
        } else {
            governor.value = nil
        }
        analysisSize = first
        camera.open(inf, size: first, setup: st.cameraSetup)
        if stillsOn { camera.setStills(true) }
        renderPanel()
        offerPending()
    }

    /// The camera for the PC's engine: at the size the stream films, which
    /// stays for the engine's life (no resolution governor). Another camera or
    /// frame rate in the settings needs another stream, and so a new engine.
    private func openForPc(_ r: PhoneLed, _ inf: CameraInfo, _ st: AppSettings) {
        governor.value = nil
        // no PC to connect to (Settings → Advanced → Engine left without an address): nothing opens for it
        if let why = StreamClient.refusal(host: r.host, port: r.port) {
            r.engine.cannotOpen(String(localized: "there is no PC to connect to (\(DisplayText.reason(why))). Give its address in Settings → Advanced → Engine"))
            return
        }
        if let k = remoteKey, k.cameraId != inf.id || k.fps != st.targetFps || !inf.analysisSizes.contains(k.size) {
            restart()
            return
        }
        guard let size = remoteKey?.size ?? inf.analysisSizes.first else {
            r.engine.cannotOpen(String(localized: "no encoder on this \(DeviceName.current) films the camera at \(String(st.targetFps)) fps for the PC"))
            return
        }
        analysisSize = size
        camera.open(inf, size: size, setup: st.cameraSetup)
        r.open(camera: camera, info: inf, size: size, settings: st)
        remoteKey = RemoteKey(cameraId: inf.id, size: size, fps: st.targetFps)
    }

    /// Settings changed here (focus lock, board, laser): reload them and hand them on.
    private func applySettingsLive() {
        let st = AppSettings.load()
        settings = st
        camera.apply(st.cameraSetup)
        engine?.configure(st.nativeConfig(camera: infoRef.value, guess: infoRef.value?.guess).text)
    }

    // MARK: Engine callbacks

    func engineResult(_ r: FrameResult) {
        fps.with { $0.tick(r.timestampNs) }
        steerResolution(r)
        let events = r.events
        if events.contains(.intrinsicsSaved) || events.contains(.intrinsicsVerified) || events.contains(.planeSaved) {
            // a calibration step finished in this launch: the guided flow moves on
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if events.contains(.intrinsicsSaved) || events.contains(.intrinsicsVerified) { self.launch.cameraReady = true }
                // a new camera calibration voids any plane fitted with the old one
                if events.contains(.intrinsicsSaved) { self.launch.planeReady = false }
                if events.contains(.planeSaved) { self.launch.planeReady = true }
                self.renderPanel()
            }
        }
        if events.contains(.imuCalibSaved) {
            DispatchQueue.main.async { [weak self] in self?.say(String(localized: "Gyroscope calibrated against the camera"), .success) }
        }
        let waiting = hudPending.with { pending -> Bool in
            defer { pending = true }
            return pending
        }
        if !waiting {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Self.hudPeriodMs)) { [weak self] in
                guard let self else { return }
                self.hudPending.value = false
                self.renderHud()
            }
        }
    }

    private func steerResolution(_ r: FrameResult) {
        guard let sizes = infoRef.value?.analysisSizes else { return }
        let capturing = captureRef.value != nil
        let change = governor.with { current -> FrameSize? in
            guard let g = current else { return nil }
            let photo = r.photo
            // one size per calibration solve, per photo session (its stills share one K),
            // and per device capture (its film is the analysis stream's size)
            g.frozen = r.flag(H.calibActive) || r.calib == .solving || (photo != .off && photo != .noPhotos) || capturing
            let from = g.size
            // frames still in flight from before a switch say nothing about the new size
            if r.int(H.frameW) != from.width || r.int(H.frameH) != from.height { return nil }
            guard let index = g.onFrame(procMs: r.procMs, nowNs: HostClock.ns()), sizes.indices.contains(index) else { return nil }
            return sizes[index]
        }
        if let change {
            // ahead of a refusal of it, which comes to the main thread too
            DispatchQueue.main.async { [weak self] in self?.analysisSize = change }
            camera.setSize(change)
        }
    }

    /// A hot iPhone films fewer frames a second until it has cooled. Not begun
    /// during a calibration, a photo session or a device capture, which keep
    /// what they started with (`ResolutionGovernor.frozen`).
    private func easeHeat() {
        if hot == rateLimited { return }
        if !hot {
            rateLimited = false
            camera.limitRate(nil)
            return
        }
        if calibActive || latest?.calib == .solving || stillsOn || captureRef.value != nil { return }
        let wanted = Int(settings.targetFps)
        let fps = max(Self.hotFpsFloor, wanted * 2 / 3)
        if fps >= wanted { return }
        rateLimited = true
        camera.limitRate(fps)
        let text = String(localized: "The \(DeviceName.current) is getting hot: the camera takes \(String(fps)) frames a second until it has cooled down.")
        status(text)
        say(text, .warning)
    }

    func photoDue() {
        camera.captureStill(tag: nil)
    }

    /// The PC's engine asked for a still: it goes back as its answer.
    func stillAsked(tag: String) {
        camera.captureStill(tag: tag)
    }

    func engineMessages(_ m: JSON) {
        messages = m
        renderPanel()
    }

    func engineError(_ text: String) {
        status(text)
        say(text, .danger)
    }

    // MARK: Stills

    /// A still is back (the camera's background queue): onto disk, then to the core to be posed and named.
    private func stillArrived(_ s: StillPhoto) {
        // the PC's engine asked for it: it goes there as its request's answer, and the PC poses and names it
        if let r = engines.value.remote {
            r.engine.still(s)
            return
        }
        guard let dir = photoDirRef.value else { return }
        let file = dir.appending(path: "photos/.pending_\(s.timestampNs).jpg")
        captureRef.value?.still(s)
        do {
            try s.jpeg.write(to: file)
        } catch {
            let why = "photo not written: \(error.localizedDescription)"
            DispatchQueue.main.async { [weak self] in self?.stillFailed(why, fatal: false, tag: s.tag) }
            return
        }
        let arg = JSON.obj(["file": file.plainPath, "ts": s.timestampNs, "w": s.width, "h": s.height])
        engines.value.local?.command(.photoAdd, arg.text)
    }

    /// A still did not happen: the core backs off (and stops the photos after a
    /// few); when none is possible at all the session carries on without photos.
    private func stillFailed(_ why: String, fatal: Bool, tag: String?) {
        // the PC's engine hears of it from its request's STILL error; no still stream at all also stops its photos
        if let r = remote {
            r.engine.stillFailed(tag: tag, why)
            if fatal, photoDir != nil {
                status(why)
                say(why, .warning)
                photosOff(why)
            }
            return
        }
        if photoDir == nil { return }
        status(why)
        if fatal {
            captureRef.value?.stillsGone(why)
            say(why, .warning)
            photosOff(why)
        } else {
            engine?.command(.photoFailed, why) { [weak self] _ in self?.renderPanel() }
        }
    }

    private func photosOff(_ why: String) {
        engine?.command(.photosOff, why) { [weak self] _ in self?.renderPanel() }
        camera.setStills(false)
        stillsOn = false
    }

    // MARK: HUD, chips, PC link

    private func renderHud() {
        update(\.showHud, hudShown ?? settings.expertMode)
        guard let r = latest else { return }
        if showHud {
            var line = Hud.ModeLine.plain
            if settings.expertMode, mode == .camera { line = .camera }
            if settings.expertMode, mode == .laser { line = .laser }
            let intrinsics = messages["intrinsics"]?.stringValue ?? "?"
            let context = Hud.Context(
                fps: fps.value.fps, governor: governor.with { $0?.status }, intrinsics: intrinsics,
                gateOn: settings.gate.enabled, recoverFrames: settings.gate.recoverFrames, modeLine: line)
            var text = Hud.full(r, context)
            if let pc = remote { text += pcLines(pc) }
            update(\.hudText, text)
        }
        renderChips(r)
        // the core closed our session (board, camera or calibration changed, the laser plane re-fitted)
        let closedByCore = r.photo == .off && photoDir != nil && r.int(H.photoSerial) == photoSerial
        let newCalib = r.flag(H.calibActive)
        let newPlane = r.flag(H.planeActive)
        let newScan = r.flag(H.scanOn)
        if closedByCore, let dir = photoDir {
            endPhotos()
            // its files are kept: save them right away rather than at the next start
            exportClosed(dir)
            OpenSessions.closed(dir)
        }
        calibActive = newCalib
        planeActive = newPlane
        update(\.scanOn, newScan)
        renderPanel()
        // a hot phone held back by a calibration or a session: ease it once that is over
        easeHeat()
    }

    /// What a person scanning needs at a glance: the board, the gyro, the cloud, why points are held.
    private func renderChips(_ r: FrameResult) {
        var next: [ScanChip] = []
        switch Hud.board(r, maxRmsPx: settings.gate.maxReprojPx) {
        case .seen(let corners, let good):
            next.append(ScanChip(kind: .board, text: String(localized: "Board \(String(corners))"), tone: good ? .success : .warning))
        case .wrong:
            next.append(ScanChip(kind: .board, text: String(localized: "Wrong board"), tone: .danger))
        case .missing:
            next.append(ScanChip(kind: .board, text: String(localized: "No board"), tone: .muted))
        }
        switch Hud.gyro(r) {
        case .calibrating(let percent, let rejected)?:
            next.append(ScanChip(kind: .gyro, text: String(localized: "Gyro \(String(percent))%"), tone: rejected ? .warning : .accent))
        case .calibrated?:
            next.append(ScanChip(kind: .gyro, text: String(localized: "Gyro"), tone: .success))
        case .noClock?:
            next.append(ScanChip(kind: .gyro, text: String(localized: "Gyro: no clock"), tone: .warning))
        case nil:
            break
        }
        let cloud = Hud.cloud(r)
        if let cloud {
            next.append(ScanChip(kind: .cloud, text: String(localized: "\(Hud.pointsText(cloud)) confirmed"),
                                 tone: cloud > 0 ? .cloudConfirmed : .cloudPending))
        }
        if let hold = Hud.hold(r, gateOn: settings.gate.enabled, scanning: scanOn) {
            let why = Hud.gateLabel(hold, goodRun: r.int(H.gateGoodRun), recoverFrames: settings.gate.recoverFrames)
            next.append(ScanChip(kind: .gate, text: String(localized: "Hold · \(why)"), tone: .warning))
        }
        let rate = fmt("%.0f", fps.value.fps)
        let width = String(r.int(H.frameW)), height = String(r.int(H.frameH))
        next.append(ScanChip(kind: .fps, text: String(localized: "\(rate) fps · \(width)×\(height)"), tone: .muted))
        update(\.chips, next)
        update(\.legendVisible, cloud != nil)
    }

    /// The PC's lines under the full read-out: its status, and a note when its engine is another version.
    private func pcLines(_ r: PhoneLed) -> String {
        [StreamResults.hostLine(r.engine.hostStatus), StreamResults.versionNote(r.engine.hostHeader)]
            .compactMap { $0 }
            .map { "\n" + $0 }
            .joined()
    }

    private func pc(_ text: String, _ tone: ScanChip.Tone) {
        update(\.pcChip, ScanChip(kind: .pc, text: text, tone: tone))
    }

    /// The chip of the PC whose engine the screen drives: connecting, how old
    /// its results are when drawn, reconnecting (with why on the panel), or
    /// gone; a stream that is over offers this iPhone's engine.
    private func renderLink() {
        guard let r = remote else { return }
        switch r.engine.link {
        case .connecting:
            pc(String(localized: "PC · connecting"), .muted)
        case .connected(let engineInfo):
            if pcChip?.tone == .warning { status(nil) }
            if engineInfo == nil {
                pc(String(localized: "PC · no engine"), .danger)
            } else if let ms = r.engine.latencyMs() {
                pc(String(localized: "PC · \(fmt("%.0f", ms)) ms"), .success)
            } else {
                pc(String(localized: "PC"), .success)
            }
        case .lost(let reason):
            let why = DisplayText.reason(reason)
            pc(String(localized: "PC · reconnecting"), .warning)
            status(String(localized: "The connection to the PC was lost (\(why)). Connecting again…"))
        case .closed(let why):
            pc(String(localized: "PC · gone"), .danger)
            offerPhoneEngine(why)
        }
    }

    /// The PC's program started again (or began another capture): its engine is
    /// new, and knows nothing of this screen's scan session nor of the camera
    /// check and laser plane done with the old one. The board and the focus
    /// lock are the iPhone's and stay.
    private func pcRestarted() {
        if let dir = photoDir {
            endPhotos()
            OpenSessions.forgotten(dir)
        }
        launch.cameraReady = false
        launch.planeReady = false
        launch.setupDone = false
        let text = String(localized: "The PC's program started again: its engine is new. The scan session on it is over, and the camera check and the laser plane are done again.")
        status(text)
        say(text, .warning)
        renderPanel()
    }

    /// The stream to the PC is over: this iPhone's engine instead, or the PC once more.
    private func offerPhoneEngine(_ why: String) {
        let shownWhy = DisplayText.reason(why)
        status(String(localized: "The stream to the PC is over: \(shownWhy)"))
        if pcGoneOffered { return }
        pcGoneOffered = true
        present(.pcGone(why: why))
    }

    // MARK: Alerts

    private func present(_ next: ScanAlert) {
        if alert == nil { alert = next } else { queuedAlerts.append(next) }
    }

    /// The answer to `asked`.
    func answer(_ asked: ScanAlert, _ choice: ScanAlert.Choice) {
        alert = nil
        switch (asked, choice) {
        case (.recalibrate, .recalibrate):
            recalibrateConfirmed()
        case (.discard, .discard):
            discardConfirmed()
        case (.pcGone, .usePhone):
            store.set(false, forKey: SettingKey.engineOnPc)
            restart()
        case (.pcGone, .pcAgain):
            restart()
        case (.pending, .saveNow):
            savePending(pendingDirs)
        default:
            break
        }
        // after the screen has put the answered one away
        DispatchQueue.main.async { [weak self] in
            guard let self, self.alert == nil, !self.queuedAlerts.isEmpty else { return }
            self.alert = self.queuedAlerts.removeFirst()
        }
    }

    // MARK: Modes

    /// A cell of the strip was tapped: only the expert modes are picked there.
    func selectStep(_ index: Int) {
        guard settings.expertMode, let m = Mode(rawValue: index) else { return }
        setMode(m)
    }

    /// `keepSession`: leaving Scan only pauses the scan and saves its cloud (the
    /// guided flow comes back to the same session); otherwise the session ends.
    private func setMode(_ m: Mode, keepSession: Bool = false) {
        // leaving a mode stops what it was doing
        switch mode {
        case .camera:
            if m != .camera, calibActive { engine?.command(.calibStop) }
        case .laser:
            if m != .laser, planeActive { engine?.command(.planeStop) }
        case .scan:
            if m != .scan {
                if scanOn { engine?.command(.scanStop) }
                if !keepSession, photoDir != nil { stopPhotos() }
            }
        case .view:
            break
        }
        update(\.mode, m)
        renderPanel()
    }

    // MARK: Panel

    /// Press a button of the panel.
    func perform(_ action: PanelAction) {
        guard action.enabled else { return }
        run(action.id)
        renderPanel()
    }

    func performLongPress(_ action: PanelAction) {
        guard action.enabled, let id = action.longPress else { return }
        run(id)
        renderPanel()
    }

    private func run(_ id: ActionID) {
        switch id {
        case .toggleLaser:
            store.set(!settings.laserEnabled, forKey: SettingKey.laserEnabled)
            applySettingsLive()
        case .calibToggle:
            engine?.command(calibActive ? .calibStop : .calibStart, nil) { [weak self] _ in self?.renderPanel() }
        case .calibCapture:
            engine?.command(.calibCapture, nil) { [weak self] _ in self?.renderPanel() }
        case .calibReset:
            engine?.command(.calibReset, nil) { [weak self] _ in self?.renderPanel() }
        case .forgetIntrinsics:
            engine?.command(.forgetIntrinsics, nil) { [weak self] _ in self?.renderPanel() }
        case .planeToggle:
            engine?.command(planeActive ? .planeStop : .planeStart, nil) { [weak self] _ in self?.renderPanel() }
        case .forgetPlane:
            engine?.command(.forgetPlane, nil) { [weak self] _ in self?.renderPanel() }
        case .planeForce:
            engine?.command(.planeForce, nil) { [weak self] _ in self?.renderPanel() }
        case .scanToggleExpert:
            engine?.command(scanOn ? .scanStop : .scanStart, nil) { [weak self] _ in self?.renderPanel() }
        case .exportPly:
            exportPly()
        case .cloudClear:
            engine?.command(.cloudClear, nil) { [weak self] _ in self?.renderPanel() }
        case .photosToggle:
            if photoDir == nil { startPhotos() } else { stopPhotos() }
        case .photoSnap:
            if photoDir != nil { engine?.command(.photoSnap, nil) { [weak self] _ in self?.renderPanel() } }
        case .confirmBoard:
            confirmBoard()
        case .changeBoard:
            showBoardPicker = true
        case .lockFocus:
            if let d = camera.focusDiopters { lockFocus(d) }
        case .useCalibratedFocus:
            if let d = messages.double("k_focus") { lockFocus(Float(d)) }
        case .back:
            back(wizard.step)
        case .cameraCheck:
            engine?.command(calibActive ? .calibStop : .calibCheck)
        case .laserToggle:
            if planeActive {
                engine?.command(.planeStop)
            } else {
                ensureLaserOn()
                engine?.command(.planeStart)
            }
        case .startScanning:
            applySetup()
        case .toggleScan:
            toggleScan()
        case .finish:
            finishScan()
        case .discard:
            if photoDir != nil { present(.discard) }
        case .newScan:
            newScan()
        case .sharePly:
            if let ply = lastSaved?.ply { share = ShareRequest(urls: [ply]) }
        case .shareZip:
            shareZip()
        }
    }

    private func status(_ text: String?) {
        update(\.statusText, text.map { DisplayText.reason($0) })
    }

    private func say(_ text: String, _ tone: Tone = .neutral) {
        toast = ToastMessage(DisplayText.reason(text), tone: tone)
    }

    private func update<T: Equatable>(_ path: ReferenceWritableKeyPath<ScanModel, T>, _ value: T) {
        if self[keyPath: path] != value { self[keyPath: path] = value }
    }

    private func show(_ p: PanelState) {
        update(\.panel, p)
        status(nil)
    }

    /// The strip and the panel for the mode (expert) or the step (guided) on screen.
    private func renderPanel() {
        update(\.isExpert, settings.expertMode)
        update(\.currentBoard, settings.board)
        if settings.expertMode {
            // the expert tools have no calibration flow: the strip is theirs, the scan bar and setup are not
            update(\.showScanBar, false)
            update(\.showSetupForm, false)
            renderExpert()
        } else {
            renderWizard()
        }
    }

    private func modeLabel(_ m: Mode) -> String {
        switch m {
        case .view: String(localized: "View")
        case .camera: String(localized: "Camera")
        case .laser: String(localized: "Laser")
        case .scan: String(localized: "Scan")
        }
    }

    /// The desktop prototype's four tool modes, each with its raw actions.
    private func renderExpert() {
        update(\.steps, Mode.allCases.map { StepItem(id: $0.rawValue, title: modeLabel($0), state: $0 == mode ? .current : .open) })
        let keys: [String]
        switch mode {
        case .view: keys = ["intrinsics", "imu"]
        case .camera: keys = ["calib"]
        case .laser: keys = ["plane"]
        case .scan: keys = ["scan", "photos"]
        }
        let live = keys.map { messages.string($0) }.filter { !$0.isEmpty }.joined(separator: "\n")
        var p = PanelState(kicker: String(localized: "Expert"), live: live)
        let start = String(localized: "Start")
        let pause = String(localized: "Pause")
        switch mode {
        case .view:
            p.title = String(localized: "Viewfinder")
            p.hint = String(localized: "Point the \(DeviceName.current) at the ChArUco board: the overlay shows the pose and its error.")
            p.primary = PanelAction(id: .toggleLaser, title: settings.laserEnabled ? String(localized: "Laser: On") : String(localized: "Laser: Off"))
        case .camera:
            p.title = String(localized: "Camera Calibration")
            p.hint = String(localized: "Start, then move and tilt the board slowly through the frame until it says SAVED.")
            p.progress = progress(H.calibCount, H.calibTarget)
            p.primary = PanelAction(id: .calibToggle, title: calibActive ? pause : start)
            p.secondary = [
                PanelAction(id: .calibCapture, title: String(localized: "Capture")),
                PanelAction(id: .calibReset, title: String(localized: "Reset")),
                PanelAction(id: .forgetIntrinsics, title: String(localized: "Delete Calibration"), destructive: true),
            ]
        case .laser:
            p.title = String(localized: "Laser Plane")
            p.hint = String(localized: "Start, then sweep the stripe across the board at varied tilts.")
            p.progress = progress(H.planeLines, H.planeTarget)
            p.primary = PanelAction(id: .planeToggle, title: planeActive ? pause : start)
            p.secondary = [
                PanelAction(id: .planeForce, title: String(localized: "Fit Now")),
                PanelAction(id: .forgetPlane, title: String(localized: "Delete Laser Plane"), destructive: true),
            ]
        case .scan:
            p.title = String(localized: "Scan")
            p.hint = String(localized: "Start, sweep the laser over the object. Export writes a Z-up PLY over the board (mm) into the app's scans folder and offers to share it. Photos takes posed full-resolution keyframes into the scan session (long press: one now); stopping it adds laser.ply.")
            p.primary = PanelAction(id: .scanToggleExpert, title: scanOn ? String(localized: "Stop") : start)
            var photos = PanelAction(id: .photosToggle, title: photoDir != nil ? String(localized: "Photos On") : String(localized: "Photos Off"))
            photos.longPress = photoDir != nil ? .photoSnap : nil
            p.secondary = [
                PanelAction(id: .exportPly, title: String(localized: "Export")),
                PanelAction(id: .cloudClear, title: String(localized: "Clear"), destructive: true),
                photos,
            ]
        }
        show(p)
    }

    private func progress(_ current: Int, _ total: Int) -> PanelProgress? {
        guard let r = latest, r.int(total) > 0 else { return nil }
        return PanelProgress(current: r.int(current), total: r.int(total))
    }

    /// Expert Scan → Export: a Z-up PLY of the confirmed cloud, offered to share.
    private func exportPly() {
        let name = "scan_\(localStamp(Date(), "yyyyMMdd_HHmmss")).ply"
        let file = AppFiles.made(AppFiles.scans).appending(path: name)
        engine?.command(.exportPly, file.plainPath) { [weak self] message in
            guard let self else { return }
            self.renderPanel()
            // the PC's engine wrote it on the PC: there is nothing here to share
            if !message.hasPrefix("exported") {
                self.say(message, .danger)
            } else if self.remote == nil {
                self.say(String(localized: "Saved to scans/\(name) in the Files app"), .success)
                self.share = ShareRequest(urls: [file])
            } else {
                self.say(message, .success)
            }
        }
    }

    // MARK: Guided flow

    private func readinessOf(_ r: FrameResult) -> Readiness {
        if uiReview {
            return Readiness(boardConfirmed: true, focusLocked: true, cameraReady: true, planeReady: true, setupDone: launch.setupDone)
        }
        let st = settings
        return Readiness(
            // the board confirmed in this launch, and its settings unchanged since
            boardConfirmed: launch.boardConfirmed && st.boardConfirmed == st.board.key,
            focusLocked: infoRef.value?.manualFocus != true || (launch.focusLocked && st.manualFocus),
            // checked or solved in this launch, and still the one for this focus
            cameraReady: launch.cameraReady && r.flag(H.kOk),
            // fitted in this launch, with the calibration in use
            planeReady: launch.planeReady && r.flag(H.planeOk),
            setupDone: launch.setupDone)
    }

    private func currentReadiness() -> Readiness {
        if let r = latest { readiness = readinessOf(r) }
        return readiness
    }

    private func modeFor(_ s: Step) -> Mode {
        switch s {
        case .camera: .camera
        case .laser: .laser
        case .scan: .scan
        case .board, .focus, .setup, .done: .view
        }
    }

    private func stepLabel(_ s: Step) -> String {
        switch s {
        case .board: String(localized: "Board")
        case .focus: String(localized: "Focus")
        case .camera: String(localized: "Camera")
        case .laser: String(localized: "Laser")
        case .setup, .scan, .done: String(localized: "Scan")
        }
    }

    /// Back one calibration step from `s`: the step before it is undone, and
    /// with it everything after it, since each step rests on the ones before.
    private func back(_ s: Step) {
        if calibActive { engine?.command(.calibStop) }
        if planeActive { engine?.command(.planeStop) }
        switch s {
        case .focus: launch.boardConfirmed = false
        case .camera: launch.focusLocked = false
        case .laser: launch.cameraReady = false
        default: return
        }
        if s <= .focus { launch.focusLocked = false }
        if s <= .camera {
            launch.cameraReady = false
            // the Focus step comes back: the lens runs on autofocus until it is locked again
            unlockFocus()
        }
        launch.planeReady = false
        launch.setupDone = false
        renderPanel()
    }

    /// The scan screen's way back to the four calibration steps (on a yes).
    func recalibrate() {
        if scanOn { return }
        present(.recalibrate(sessionOpen: photoDir != nil))
    }

    private func recalibrateConfirmed() {
        let dir = photoDir
        if let dir, remote != nil {
            // the PC's engine closes the session first; refused, nothing changes
            stopOnPc(dir) { [weak self] _ in
                guard let self else { return }
                self.endPhotos()
                self.exportClosed(dir)
                OpenSessions.closed(dir)
                self.resetCalibration()
            }
            return
        }
        if let dir {
            // the session is closed and kept, like a Finish without the Saved step
            engine?.command(.photosStop, nil) { [weak self] _ in
                self?.exportClosed(dir)
                // the core has written the session's last files: only now is it closed
                OpenSessions.closed(dir)
            }
            endPhotos()
        }
        resetCalibration()
    }

    private func resetCalibration() {
        engine?.command(.cloudClear)
        launch = Launch()
        renderPanel()
    }

    /// The scan screen's way back to its setup: only between scans, since a session keeps its setup.
    func reopenSetup() {
        if scanOn { return }
        if photoDir != nil {
            say(String(localized: "Finish or discard the scan first."), .warning)
            return
        }
        launch.setupDone = false
        renderPanel()
    }

    /// One read-out line: an upper-case label padded to a column, then the value.
    private func kv(_ label: String, _ value: String) -> String {
        let name = label.uppercased()
        return name + String(repeating: " ", count: max(1, Self.kvColumn - name.count)) + value
    }

    /// The guided panel: one step on screen at a time. The four calibration
    /// steps share a progress rule; the scan's setup and the scan have screens
    /// of their own, which the calibration never shares.
    private func renderWizard() {
        if settings.expertMode { return }
        let r = latest
        let rd = r.map { readinessOf($0) } ?? readiness
        readiness = rd
        let before = wizard.step
        let step = wizard.update(rd)
        update(\.step, step)
        if step == .focus, before != .focus, cameraStarted { camera.refocus() }
        if modeFor(step) != mode {
            // setMode renders the panel itself, from a newer frame than r
            setMode(modeFor(step), keepSession: true)
            return
        }
        let st = settings
        let calibrating = Step.calibration.contains(step)
        update(\.showScanBar, step == .scan)
        update(\.showSetupForm, step == .setup)
        if calibrating {
            let cells = Step.calibration.map { s in
                StepItem(id: s.rawValue, title: stepLabel(s), state: s == step ? .current : rd.done(s) ? .done : .locked)
            }
            update(\.steps, cells)
        } else {
            update(\.steps, [])
        }
        if step == .scan {
            update(\.setupButtonEnabled, !scanOn && photoDir == nil)
            update(\.recalibrateEnabled, !scanOn)
        }
        show(panel(for: step, r, st))
    }

    private func kicker(_ step: Step) -> String {
        switch step {
        case .setup: return String(localized: "Before the scan")
        case .scan:
            if scanOn { return String(localized: "Scanning") }
            return photoDir != nil ? String(localized: "Paused") : String(localized: "Ready")
        case .done: return String(localized: "Saved")
        default:
            let number = fmt("%02d", Int32((Step.calibration.firstIndex(of: step) ?? 0) + 1))
            let total = fmt("%02d", Int32(Step.calibration.count))
            return String(localized: "Calibration · \(number) / \(total)")
        }
    }

    private func panel(for step: Step, _ r: FrameResult?, _ st: AppSettings) -> PanelState {
        var p = PanelState(kicker: kicker(step))
        let backAction = PanelAction(id: .back, title: String(localized: "Back"))
        func f(_ slot: Int) -> Float { r?[slot] ?? Float.nan }
        func n(_ slot: Int) -> Int { r?.int(slot) ?? 0 }
        func message(_ key: String) -> String {
            let text = messages.string(key)
            return text.isEmpty ? "" : "\n" + DisplayText.reason(text)
        }
        switch step {
        case .board:
            let board = st.board
            let name = AppSettings.boardPresets.first { $0.board == board }?.label
                ?? "\(board.squaresX)×\(board.squaresY) · \(AppSettings.shownNumber(board.squareMm)) / \(AppSettings.shownNumber(board.markerMm)) mm · \(SettingsCatalog.dictName(board.dict))"
            let corners = n(H.nCorners)
            let seen = r?.flag(H.detected) == true
            let live: String
            if seen {
                live = String(localized: "\(String(corners)) corners · \(shown("%.2f", Double(f(H.reprojRms)))) px")
            } else if f(H.nMarkers) >= 4 {
                live = String(localized: "\(String(n(H.nMarkers))) markers, no corners: not this board")
            } else {
                live = String(localized: "not in view")
            }
            p.title = String(localized: "Board")
            p.hint = String(localized: "Lay the printed board flat and point the \(DeviceName.current) at it. Confirm the board when the grid lies on the print.")
            p.more = String(localized: "The board's numbers are printed on the sheet.")
            p.live = kv(String(localized: "Board"), name) + "\n" + kv(String(localized: "Seen"), live)
            p.primary = PanelAction(id: .confirmBoard, title: String(localized: "Confirm Board"), enabled: seen && corners >= 12)
            p.secondary = [PanelAction(id: .changeBoard, title: String(localized: "Change Board"))]
        case .focus:
            let d = camera.focusDiopters
            let state = camera.focusSettled ? String(localized: "settled") : String(localized: "focusing")
            let live = String(localized: "auto, \(state) · \(d.map { focusText($0) } ?? "?")")
            let calibratedAt = messages.double("k_focus").map { Float($0) }.flatMap { $0.isNaN ? nil : $0 }
            p.title = String(localized: "Focus")
            p.hint = String(localized: "Hold the \(DeviceName.current) at your scanning distance and wait until the picture is sharp. Then lock the focus.")
            p.more = String(localized: "Hold it about as far from the board as from the object. A saved calibration's focus can be used instead: the camera step is then a short check.")
            p.live = kv(String(localized: "Focus"), live)
            if let calibratedAt { p.live += "\n" + kv(String(localized: "Calibrated"), focusText(calibratedAt)) }
            // not only once settled: some autofocus never reports it on a flat board
            p.primary = PanelAction(id: .lockFocus, title: String(localized: "Lock Focus"), enabled: d != nil)
            p.secondary = [backAction]
            if calibratedAt != nil {
                p.secondary.append(PanelAction(id: .useCalibratedFocus, title: String(localized: "Use Saved Focus")))
            }
        case .camera:
            let rms = f(H.calibRms)
            // a calibration saved for this focus is checked; without one the check is a full calibration
            let saved = r?.flag(H.kOk) == true
            p.title = String(localized: "Camera Calibration")
            p.hint = saved
                ? String(localized: "A calibration for this focus is saved. Tap Check, then tilt the \(DeviceName.current) slowly around the board for a few seconds.")
                : String(localized: "Tap Start, then move the \(DeviceName.current) slowly around the board, near and far, tilted 30–45° to every side. It saves on its own.")
            p.more = saved
                ? String(localized: "If the saved calibration no longer fits, the step turns into a full calibration on its own.")
                : String(localized: "Let the board visit every part of the picture.")
            p.live = kv(String(localized: "Views"), "\(n(H.calibCount)) / \(n(H.calibTarget))") + "\n"
                + kv(String(localized: "Last fit"), rms.isNaN ? "-" : shown("%.2f px", Double(rms))) + message("calib")
            p.progress = progress(H.calibCount, H.calibTarget)
            let title = calibActive ? String(localized: "Pause") : saved ? String(localized: "Check") : String(localized: "Start")
            p.primary = PanelAction(id: .cameraCheck, title: title)
            p.secondary = [backAction]
        case .laser:
            let rms = f(H.planeRms)
            let spread = shown("%.2f", Double(f(H.planeSpread)))
            p.title = String(localized: "Laser Plane")
            p.hint = String(localized: "Keep the board empty and the laser on. Tap Start, then sweep the stripe across the board at different tilts and distances.")
            p.more = String(localized: "Change the distance by 5 cm or more between sweeps. The plane is checked on stripes it was not fitted to, and fitted afresh on every launch: the laser mount may have moved.")
            p.live = kv(String(localized: "Lines"), String(localized: "\(String(n(H.planeLines))) / \(String(n(H.planeTarget))) · spread \(spread)")) + "\n"
                + kv(String(localized: "Last fit"), rms.isNaN ? "-" : shown("%.2f mm", Double(rms))) + message("plane")
            p.progress = progress(H.planeLines, H.planeTarget)
            p.primary = PanelAction(id: .laserToggle, title: planeActive ? String(localized: "Pause") : String(localized: "Start"))
            p.secondary = [backAction, PanelAction(id: .planeForce, title: String(localized: "Fit Now"), enabled: planeActive && f(H.planeLines) >= 3)]
        case .setup:
            fillSetupForm()
            p.title = String(localized: "Scan Setup")
            p.primary = PanelAction(id: .startScanning, title: String(localized: "Start Scanning"))
        case .scan:
            scanPanel(&p, r, st)
        case .done:
            p.title = String(localized: "Saved")
            p.hint = copyNote
            p.more = copyDetails
            p.primary = PanelAction(id: .newScan, title: String(localized: "New Scan"))
            if lastSaved?.ply != nil { p.secondary.append(PanelAction(id: .sharePly, title: String(localized: "Share PLY"))) }
            if lastSaved != nil { p.secondary.append(PanelAction(id: .shareZip, title: String(localized: "Share ZIP"))) }
        }
        return p
    }

    private func scanPanel(_ p: inout PanelState, _ r: FrameResult?, _ st: AppSettings) {
        let open = photoDir != nil
        let photoState = r?.int(H.photoState) ?? 0
        let noPhotos = photoState == PhotoState.noPhotos.rawValue
        let photos: String
        if !open {
            // before the session opens: what the setup asked for
            photos = st.photos.withScan ? String(localized: "on · \(triggerLabel(st))") : String(localized: "no photos")
        } else if noPhotos {
            photos = String(localized: "no photos")
        } else {
            photos = String(localized: "\(String(r?.int(H.photoCount) ?? 0)) · \(Hud.photoStateLabel(photoState))")
        }
        // once a session is open the read-out is what matters; the colours are in the picture's legend
        let intro = open || scanOn ? "" : String(localized: "Put the object on the board and tap Start. Sweep the laser over it while you walk slowly around it, the board always in view.")
        let confirmed = r?[H.cloudPoints] ?? Float.nan
        let pending = (r?[H.cloudRaw] ?? Float.nan) - confirmed
        let full = r?.flag(H.cloudFull) == true ? "\n\n" + String(localized: "Memory full: points in new places are no longer kept.") : ""
        // the scan gate holding points back, while it matters
        var held = ""
        if let r, let hold = Hud.hold(r, gateOn: st.gate.enabled, scanning: scanOn) {
            let why = Hud.gateLabel(hold, goodRun: r.int(H.gateGoodRun), recoverFrames: st.gate.recoverFrames)
            held = "\n" + kv(String(localized: "Held"), why)
        }
        p.title = String(localized: "Scan")
        p.hint = (intro + full).trimmingCharacters(in: .whitespacesAndNewlines)
        let cloud = String(localized: "\(Hud.pointsText(confirmed)) confirmed · \(Hud.pointsText(pending)) pending")
        p.live = kv(String(localized: "Object"), objectLine(st)) + "\n"
            + kv(String(localized: "Cloud"), cloud) + "\n"
            + kv(String(localized: "Photos"), photos) + held
        let message = messages.string("scan")
        // what the buttons and the numbers above say already is not said again
        let known = message == "scanning…" || (message.hasPrefix("paused — ") && !message.contains("NOT saved"))
        if !message.isEmpty, !known { p.live += "\n" + DisplayText.reason(message) }
        let title = scanOn ? String(localized: "Pause") : open ? String(localized: "Resume") : String(localized: "Start")
        p.primary = PanelAction(id: .toggleScan, title: title)
        p.secondary = [
            PanelAction(id: .finish, title: String(localized: "Finish"), enabled: open),
            PanelAction(id: .discard, title: String(localized: "Discard"), enabled: open, destructive: true),
        ]
        if open, !noPhotos { p.secondary.append(PanelAction(id: .photoSnap, title: String(localized: "Photo Now"))) }
    }

    // MARK: The scan's setup

    /// The form shows the settings in force, matched to the nearest preset; filled once per visit.
    private func fillSetupForm() {
        if setupFilled { return }
        setupFilled = true
        let st = settings
        var form = SetupForm()
        form.photos = st.photos.withScan
        form.trigger = SetupForm.Trigger(rawValue: st.photos.trigger) ?? .both
        let wanted = st.photos.intervalS
        form.rate = SetupForm.Rate.allCases.min { abs($0.intervalS - wanted) < abs($1.intervalS - wanted) } ?? .normal
        let height = st.volumeHeightMm
        form.customHeightMm = height
        if height <= 0 {
            form.size = .boardSize
        } else if abs(height - 80) < 0.5 {
            form.size = .small
        } else if abs(height - 160) < 0.5 {
            form.size = .medium
        } else {
            form.size = .custom
        }
        form.laser = SetupForm.Laser(rawValue: st.laserColor) ?? .red
        form.keepRaw = st.keepRaw
        setup = form
    }

    /// Write the form into the settings the core and the photo trigger read, and open the scan.
    private func applySetup() {
        let form = setup
        store.set(form.photos, forKey: SettingKey.photosWithScan)
        store.set(form.trigger.rawValue, forKey: SettingKey.photoTrigger)
        store.set(form.rate.intervalS, forKey: SettingKey.photoIntervalS)
        store.set(form.rate.moveMm, forKey: SettingKey.photoMoveMm)
        store.set(form.rate.turnDeg, forKey: SettingKey.photoTurnDeg)
        store.set(form.heightMm, forKey: SettingKey.volumeHeightMm)
        store.set(form.laser.rawValue, forKey: SettingKey.laserColor)
        store.set(form.keepRaw, forKey: SettingKey.keepRaw)
        applySettingsLive()
        setupFilled = false
        launch.setupDone = true
    }

    /// The photo trigger as the setup named it.
    private func triggerLabel(_ st: AppSettings) -> String {
        switch st.photos.trigger {
        case "interval": String(localized: "by time")
        case "motion": String(localized: "on move")
        default: String(localized: "either")
        }
    }

    /// The scan screen's reminder of the object size and laser its setup chose.
    private func objectLine(_ st: AppSettings) -> String {
        let size = st.volumeHeightMm > 0 ? fmt("≤ %.0f mm", st.volumeHeightMm) : String(localized: "board size")
        switch st.laserColor {
        case "green": return String(localized: "\(size) · green laser")
        case "auto": return String(localized: "\(size) · red or green laser")
        default: return String(localized: "\(size) · red laser")
        }
    }

    /// iOS knows no focus distance, only the lens's position as diopter stand-ins.
    private func focusText(_ d: Float) -> String {
        d > 0.01 ? shown("%.1f D", Double(d)) : String(localized: "infinity")
    }

    // MARK: Board

    private func confirmBoard() {
        store.set(settings.board.key, forKey: SettingKey.boardConfirmed)
        settings = AppSettings.load()
        launch.boardConfirmed = true
        renderPanel()
    }

    /// A printed board was picked from the presets.
    func pickBoard(_ preset: AppSettings.BoardPreset) {
        AppSettings.saveBoard(preset.board)
        showBoardPicker = false
        applySettingsLive()
        renderPanel()
    }

    /// A board of the user's own numbers; the reason when they make no board.
    @discardableResult
    func saveCustomBoard(_ board: AppSettings.Board) -> String? {
        if board.squaresX < 2 || board.squaresY < 2 { return String(localized: "A board has at least 2 × 2 squares.") }
        if !(board.squareMm > 0 && board.markerMm > 0 && board.markerMm < board.squareMm) {
            return String(localized: "The marker must be smaller than the square.")
        }
        if !SettingsCatalog.arucoDictionaries.indices.contains(board.dict) { return String(localized: "Unknown marker dictionary.") }
        AppSettings.saveBoard(board)
        showBoardPicker = false
        applySettingsLive()
        renderPanel()
        return nil
    }

    // MARK: Focus

    /// Lock the lens at `diopters` (where autofocus settled, or where the camera was calibrated).
    private func lockFocus(_ diopters: Float) {
        // the Settings slider holds tenths up to 10; the lens may stop sooner
        let closest = min(100, max(0, Int((infoRef.value?.maxDiopters ?? 10) * 10)))
        store.set(true, forKey: SettingKey.manualFocus)
        store.set(min(closest, max(0, Int((diopters * 10).rounded()))), forKey: SettingKey.focusTenths)
        applySettingsLive()
        // a new focus wants its calibration checked, and a plane fitted with it
        launch.focusLocked = true
        launch.cameraReady = false
        launch.planeReady = false
        renderPanel()
    }

    private func unlockFocus() {
        store.set(false, forKey: SettingKey.manualFocus)
        applySettingsLive()
    }

    /// Run the autofocus once, the lens unlocked.
    func autofocus() {
        if settings.manualFocus { unlockFocus() }
        launch.focusLocked = false
        camera.refocus()
        renderPanel()
    }

    /// Lock where the lens stands now.
    func lockFocusHere() {
        if let d = camera.focusDiopters { lockFocus(d) }
    }

    /// Let the lens go: the Focus step comes back.
    func releaseFocus() {
        unlockFocus()
        launch.focusLocked = false
        renderPanel()
    }

    /// Fine adjustment: move the locked lens (or lock it) by `delta` diopters.
    func adjustFocus(by delta: Float) {
        let base = settings.manualFocus ? settings.focusDiopters : camera.focusDiopters
        if let base { lockFocus(base + delta) }
    }

    private func ensureLaserOn() {
        if settings.laserEnabled { return }
        store.set(true, forKey: SettingKey.laserEnabled)
        applySettingsLive()
    }

    // MARK: Scan

    /// Start (a new session for the first start), pause or resume the scan.
    private func toggleScan() {
        if scanOn {
            engine?.command(.scanStop)
            return
        }
        ensureLaserOn()
        if photoDir != nil {
            engine?.command(.scanStart)
            return
        }
        guard let inf = infoRef.value else { return }
        // a fresh session starts from an empty cloud, unless it holds points no
        // session saved; the scan runs only once the session is there
        startPhotos(photos: settings.photos.withScan && !inf.stillSizes.isEmpty, fresh: true) { [weak self] in
            self?.engine?.command(.scanStart)
        }
    }

    /// Close the session (the core stops the scan and writes its clouds) and save it.
    private func finishScan() {
        guard let dir = photoDir else { return }
        let finished = { [weak self] in
            guard let self else { return }
            self.endPhotos()
            self.lastSaved = nil
            self.exporting = dir
            self.copyNote = String(localized: "Saving…")
            self.wizard.finished()
            self.renderPanel()
        }
        if remote != nil {
            // the PC's engine wrote the session on the PC: the Saved step says where, once the PC has closed it
            stopOnPc(dir) { [weak self] message in
                finished()
                self?.savedOnPc(dir, message)
                OpenSessions.closed(dir)
            }
            return
        }
        engine?.command(.photosStop, nil) { [weak self] _ in
            self?.exportSession(dir)
            // the core has written the session's last files: only now is it closed
            OpenSessions.closed(dir)
        }
        finished()
    }

    /// Phone-led: the PC's engine closes the scan session `dir`
    /// (`PHOTOS_STOP`), and only once it says it has is the session over here
    /// too (`then`, with its answer). Refused, the session stays open on the PC
    /// and so here. A session ended here meanwhile hears nothing more.
    private func stopOnPc(_ dir: URL, _ then: @escaping (String) -> Void) {
        engine?.command(.photosStop, nil) { [weak self] message in
            guard let self, self.photoDir == dir else { return }
            if message.hasPrefix(Self.refused) {
                let why = DisplayText.reason(message.dropFirst(Self.refused.count).trimmingCharacters(in: .whitespaces))
                let text = String(localized: "The scan session was not closed on the PC (\(why)), so it stays open here too. Try again once the PC is connected.")
                self.status(text)
                self.say(text, .danger)
                self.renderPanel()
                return
            }
            then(message)
        }
    }

    private func discardConfirmed() {
        let dir = photoDir
        // cleared first, so closing the session writes no cloud just to delete it
        engine?.command(.cloudClear)
        if let dir, remote != nil {
            // the PC's engine holds the session: it is gone here only once it is closed there
            stopOnPc(dir) { [weak self] _ in
                self?.endPhotos(discard: true)
                OpenSessions.forgotten(dir)
                self?.renderPanel()
            }
            return
        }
        engine?.command(.photosStop, nil) { _ in
            guard let dir else { return }
            DispatchQueue.global(qos: .utility).async {
                SessionStore.delete(dir)
            }
        }
        endPhotos(discard: true)
        renderPanel()
    }

    /// After a saved scan: the next one asks for its setup again; the calibration holds.
    private func newScan() {
        engine?.command(.cloudClear)
        lastSaved = nil
        exporting = nil
        launch.setupDone = false
        wizard.newScan(currentReadiness())
    }

    private func exportSession(_ dir: URL) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try SessionStore.finish(dir) }
            DispatchQueue.main.async {
                // a later Finish owns the Saved step now
                guard let self, self.exporting == dir else { return }
                switch result {
                case .success(let saved):
                    self.lastSaved = LastSaved(name: dir.lastPathComponent, folder: saved.folder, ply: saved.scanPly)
                    self.copyNote = String(localized: "The scan is saved on this \(DeviceName.current). Share it, or open it in the library.")
                    self.copyDetails = self.savedText(saved)
                case .failure(let error):
                    // the core leaves no session behind when nothing was captured
                    self.lastSaved = nil
                    self.copyNote = dir.exists
                        ? String(localized: "Saving failed (\(error.localizedDescription)). The scan stays in the app's files: sessions/\(dir.lastPathComponent)")
                        : String(localized: "Nothing was captured: the scan had no confirmed points and no photos.")
                }
                self.renderPanel()
            }
        }
    }

    /// The Saved step of a scan the PC's engine wrote: `answer` has the session's place on the PC.
    private func savedOnPc(_ dir: URL, _ answer: String) {
        if exporting != dir { return }
        lastSaved = nil
        copyNote = String(localized: "The scan is saved on the PC, where its engine wrote it: \(answer)")
        renderPanel()
    }

    private func savedText(_ s: SessionStore.Saved) -> String {
        var parts: [String] = []
        if s.names.contains(SessionStore.scanPly) { parts.append(SessionStore.scanPly) }
        if s.names.contains(SessionStore.laserPly) { parts.append(SessionStore.laserPly) }
        if s.photos > 0 { parts.append(ScanLibrary.photosText(s.photos)) }
        if s.names.contains("session.json") { parts.append("session.json") }
        let list = parts.joined(separator: ", ")
        var text = String(localized: "Saved to \(s.relativeDir)/: \(list) (\(s.files) files). scan.ply is the cloud in mm, Z up; the folder as a whole is a scan session that photogrammetry tools can import.\nYou find it in the Files app under On My \(DeviceName.current) → Easy Scanner, or share it from here.")
        for capture in s.captures {
            text += "\n" + String(localized: "Its raw data, to replay it on a computer: \(capture)/.")
        }
        return text
    }

    /// The core closed the session mid-scan; it is saved now, with a note.
    private func exportClosed(_ dir: URL) {
        let why = messages.string("photos")
        // the PC's engine keeps its session's files on the PC: the note says so
        if remote != nil {
            let note = String(localized: "The PC's engine closed the scan session; its files are on the PC.")
            say(why.isEmpty ? note : note + "\n" + why, .warning)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            if !dir.exists { return }
            let result = Result { try SessionStore.finish(dir) }
            DispatchQueue.main.async {
                guard let self else { return }
                let note: String
                var tone = Tone.warning
                switch result {
                case .success(let saved):
                    note = String(localized: "The scan session was closed and saved to \(saved.relativeDir).")
                case .failure:
                    tone = .danger
                    note = String(localized: "The scan session was closed; saving it failed, it stays in the app (\(dir.lastPathComponent)) and is offered at the next start.")
                }
                let reason = self.messages.string("photos")
                self.say(reason.isEmpty ? note : note + "\n" + reason, tone)
            }
        }
    }

    private func shareZip() {
        guard let folder = lastSaved?.folder else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try SessionStore.zip(folder) }
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success(let zip): self.share = ShareRequest(urls: [zip])
                case .failure(let error): self.say(String(localized: "Could not share: \(error.localizedDescription)"), .danger)
                }
            }
        }
    }

    // MARK: Unfinished sessions

    /// Sessions that were never saved (the app was killed): save them on a yes.
    private func offerPending() {
        if Self.pendingOffered { return }
        Self.pendingOffered = true
        let open = photoDir
        DispatchQueue.global(qos: .utility).async { [weak self] in
            SessionStore.sweepPendingPhotos()
            let pending = SessionStore.pending(except: open)
            guard let latest = pending.last else { return }
            let photos = SessionStore.photoCount(latest)
            DispatchQueue.main.async {
                guard let self else { return }
                self.pendingDirs = pending
                self.present(.pending(count: pending.count, latest: latest.lastPathComponent, photos: photos))
            }
        }
    }

    private func savePending(_ dirs: [URL]) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var finished = 0
            for dir in dirs where (try? SessionStore.finish(dir)) != nil { finished += 1 }
            let saved = finished
            let tried = dirs.count
            let all = saved == dirs.count
            DispatchQueue.main.async {
                if all {
                    self?.say(String(localized: "\(saved) scans saved in the Files app"), .success)
                } else {
                    self?.say(String(localized: "Saved \(saved) of \(tried) scans. The others stay in the app."), .danger)
                }
            }
        }
    }

    // MARK: Photo sessions

    /// Open a scan session (`docs/SCAN_SESSION.md`) under the app's files and,
    /// with `photos`, add the still stream to the camera; without, the session
    /// only keeps the scan. `fresh`: a new scan (see `engine.rs` PhotosStartArg);
    /// `onOpen` runs once the core has opened it.
    private func startPhotos(photos: Bool = true, fresh: Bool = false, onOpen: @escaping () -> Void = {}) {
        guard let inf = infoRef.value else { return }
        if photos, inf.stillSizes.isEmpty {
            engineError(String(localized: "This camera offers no photo size with the analysis aspect."))
            return
        }
        let new = SessionStore.newSession()
        let dir = new.dir
        photoDir = dir
        OpenSessions.opened(dir)
        photoSerial += 1
        let serial = photoSerial
        let st = settings
        // with the engine on a PC, the PC writes the capture of the stream (docs/STREAM.md): none here
        if st.keepRaw, remote == nil, let engine = local, let size = analysisSize ?? inf.analysisSizes.first {
            // ahead of PHOTOS_START: the engine's log opens before the session's first command
            let capture = DeviceCapture.open(
                session: dir, camera: camera, engine: engine, info: inf, settings: st, size: size,
                motion: st.imu.wanted ? MotionSource.shared : nil, stills: photos)
            captureRef.value = capture
            if capture == nil {
                say(String(localized: "Keep raw data: the capture folder could not be made. The scan goes on without it."), .warning)
            }
        }
        if photos {
            camera.setStills(true)
            stillsOn = true
        }
        let arg = JSON.obj([
            "dir": dir.plainPath, "session_id": new.id, "started_utc": new.startedUtc,
            "serial": serial, "photos": photos, "fresh": fresh,
        ])
        engine?.command(.photosStart, arg.text) { [weak self] message in
            guard let self else { return }
            self.renderPanel()
            // engine.rs open_photos: anything else is a refusal
            if message.hasPrefix("photos on") {
                if self.photoSerial == serial, self.photoDir != nil { onOpen() }
            } else if self.photoSerial == serial, self.photoDir != nil {
                self.say(message, .danger)
                OpenSessions.forgotten(dir)
                self.endPhotos(discard: true)
            }
        }
        renderPanel()
    }

    private func stopPhotos() {
        let dir = photoDir
        if let dir, remote != nil {
            stopOnPc(dir) { [weak self] message in
                self?.endPhotos()
                OpenSessions.closed(dir)
                self?.say(message)
            }
            return
        }
        engine?.command(.photosStop, nil) { [weak self] message in
            if let dir { OpenSessions.closed(dir) }
            self?.renderPanel()
            self?.say(message, message.hasPrefix(Self.refused) ? .danger : .neutral)
        }
        endPhotos()
    }

    /// Forget the session on this side and give the camera its still stream
    /// back. Its device capture closes after what was posted to the engine
    /// before this (the session's PHOTOS_STOP); `discard`: the session came to
    /// nothing, and the capture is deleted.
    private func endPhotos(discard: Bool = false) {
        photoDir = nil
        if let capture = captureRef.value {
            captureRef.value = nil
            capture.close(discard: discard)
        }
        camera.setStills(false)
        stillsOn = false
        renderPanel()
    }
}
