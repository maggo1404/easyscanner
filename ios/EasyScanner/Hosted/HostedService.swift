import AVFoundation
import Network
import Observation
import UIKit

/// The hosted mode: while it runs, a PC controls the phone over
/// `easyscanner.hosted` (`HostedAPI`): it locks the camera and asks for
/// stills, film and the motion sensors. There is no token: who can reach the
/// phone on the local network can use its camera. The app's own scan stands
/// still meanwhile.
///
/// The screen stays on while it runs. iOS suspends sockets in the background,
/// so the mode stops there and starts again on the way back. Used on the main
/// thread only; the camera, the API and the server are started and stopped on
/// a queue of their own, in the order asked.
@Observable final class HostedService: @unchecked Sendable {
    static let shared = HostedService()

    enum Phase: Equatable {
        case off
        case starting
        case running
        case failed(String)
    }

    private(set) var phase: Phase = .off
    /// "192.168.1.20:8080"; nil without one on the chosen interface.
    var address: String? { addresses.first }
    /// One for each interface that is served.
    private(set) var addresses: [String] = []
    /// Refreshed once a second while running.
    private(set) var status: HostedCameraState?
    /// The open recording's id.
    private(set) var recording: String?
    /// Why the node cannot be reached although it runs, or why a lock failed.
    private(set) var message: String?
    /// A lock or unlock is under way.
    private(set) var busy = false
    /// What the screen shows of a live stream; the same for the service's life.
    let screen = StreamScreen()
    /// The camera's session, for the preview; nil while off.
    var session: AVCaptureSession? { node?.camera.session }

    /// The camera for the PC; "" is the first back camera. Changed while off.
    var cameraId: String = UserDefaults.standard.string(forKey: SettingKey.nodeCameraId) ?? "" {
        didSet { UserDefaults.standard.set(cameraId, forKey: SettingKey.nodeCameraId) }
    }

    /// The interface to listen on. Changed while off.
    var listenOn: ListenOn = ListenOn(rawValue: UserDefaults.standard.string(forKey: SettingKey.nodeInterface) ?? "") ?? .automatic {
        didSet { UserDefaults.standard.set(listenOn.rawValue, forKey: SettingKey.nodeInterface) }
    }

    /// The cameras the mode can serve.
    var cameras: [CameraInfo] { CameraInfo.all(fps: 30, maxLongSide: 4096) }

    private struct Node: @unchecked Sendable {
        let camera: HostedCameraIOS
        let api: HostedAPI
        let server: HostedHTTPServer
    }

    /// What is running, as the main thread knows it.
    private var node: Node?
    /// What is running, on `queue`.
    @ObservationIgnored private var owned: Node?
    /// The mode's hold on the camera (`CameraLease`) from its open to its close.
    @ObservationIgnored private var hold: CameraLease.Hold?
    @ObservationIgnored private let queue = DispatchQueue(label: "es-hosted", qos: .userInitiated)
    /// Counts starts and stops: a late answer of an earlier one is dropped.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var resumeOnForeground = false
    @ObservationIgnored private var monitor: NWPathMonitor?
    @ObservationIgnored private var ticker: Ticker?
    @ObservationIgnored private var port = HostedAPI.defaultPort
    /// The address the API was last told.
    @ObservationIgnored private var told: [String]?

    private init() {
        let center = NotificationCenter.default
        _ = center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.enteredBackground()
        }
        _ = center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.resumeOnForeground else { return }
            self.resumeOnForeground = false
            self.start()
        }
    }

    // MARK: Start and stop

    func start() {
        switch phase {
        case .starting, .running: return
        case .off, .failed: break
        }
        // one master at a time: a scan of the app's own is still open
        if OpenSessions.anyOpen {
            phase = .failed(String(localized: "A scan is still open on this \(DeviceName.current). Finish or discard it first."))
            return
        }
        generation += 1
        let asked = generation
        phase = .starting
        message = nil
#if targetEnvironment(simulator)
        begin(asked)
#else
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            begin(asked)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self, asked == self.generation else { return }
                    if granted { self.begin(asked) } else { self.phase = .failed(String(localized: "Camera permission is required.")) }
                }
            }
        default:
            phase = .failed(String(localized: "Camera permission is required."))
        }
#endif
    }

    func stop() {
        resumeOnForeground = false
        shutDown()
    }

    private static func ports() -> (Int, Int) {
        func port(_ key: String, _ fallback: Int) -> Int {
            let text = UserDefaults.standard.string(forKey: key)?.trimmingCharacters(in: .whitespaces) ?? ""
            guard let n = Int(text), n >= 1024, n <= 65535 else { return fallback }
            return n
        }
        let http = port(SettingKey.nodePort, HostedAPI.defaultPort)
        var stream = port(SettingKey.nodeStreamPort, HostedAPI.defaultStreamPort)
        // never the hosted port: the next one when it is
        if stream == http { stream = http < 65535 ? http + 1 : http - 1 }
        return (http, stream)
    }

    private func begin(_ asked: Int) {
        // the camera chosen on the mode's screen, else the main one
        guard let info = CameraInfo.choose(cameraId, fps: 30, maxLongSide: 4096) ?? CameraInfo.choose("", fps: 30, maxLongSide: 4096) else {
            phase = .failed(String(localized: "No back camera found."))
            return
        }
        KeepAwake.hostedMode(true)
        let (http, stream) = Self.ports()
        port = http
        // the scan screen that has the camera closes it first; hosted mode gives it up only when it stops
        hold = CameraLease.shared.acquire("hosted mode", revoke: { _ in }) { [weak self] held in
            guard let self, asked == self.generation else {
                held.release()
                return
            }
            self.serve(asked, info, http: http, stream: stream)
        }
    }

    /// The camera is this mode's: opens it and listens.
    private func serve(_ asked: Int, _ info: CameraInfo, http: Int, stream: Int) {
        let screen = self.screen
        let on = listenOn
        queue.async { [self] in
            let camera = HostedCameraIOS(info: info)
            camera.open()
            let api = HostedAPI(camera: camera, store: AppFiles.hostedStore, appVersion: AppFiles.version,
                                recordings: AppFiles.recordings, vpn: on.vpn, streamPort: stream,
                                listen: { try TCPListener(port: $0, on: on, backlog: 4) },
                                appScanOpen: { OpenSessions.anyOpen }, screen: screen)
            do {
                let server = try HostedHTTPServer(port: http, on: on) { api.handle($0) }
                let made = Node(camera: camera, api: api, server: server)
                owned = made
                DispatchQueue.main.async { [self] in
                    // stopped meanwhile: the stop behind this start on the queue ends it
                    guard asked == generation else { return }
                    node = made
                    phase = .running
                    watch(made)
                }
            } catch {
                api.close()
                Self.close(camera)
                let why = DisplayText.reason("\(error)")
                DispatchQueue.main.async { [self] in
                    guard asked == generation else { return }
                    hold?.release()
                    hold = nil
                    KeepAwake.hostedMode(false)
                    phase = .failed(String(localized: "Port \(String(http)) cannot be used (\(why)). Change it in Settings → Hosted Mode → Connection → Port."))
                }
            }
        }
    }

    /// Everything off; `done` on the main thread once it is.
    private func shutDown(then done: (() -> Void)? = nil) {
        generation += 1
        phase = .off
        node = nil
        status = nil
        recording = nil
        addresses = []
        message = nil
        busy = false
        told = nil
        monitor?.cancel()
        monitor = nil
        ticker?.stop()
        ticker = nil
        KeepAwake.hostedMode(false)
        let held = hold
        hold = nil
        queue.async { [self] in
            if let n = owned {
                owned = nil
                // the listener first: no request reaches a camera that is closing
                n.server.close()
                n.api.close()
                Self.close(n.camera)
            }
            // the camera passes on once its session is closed
            held?.release()
            if let done { DispatchQueue.main.async(execute: done) }
        }
    }

    /// Closes the camera and waits for it: the next one opens after this one is gone. On `queue`.
    private static func close(_ camera: HostedCameraIOS) {
        let closed = Latch()
        camera.close { closed.fire() }
        closed.wait(ms: 5000)
    }

    // MARK: Background

    private func enteredBackground() {
        switch phase {
        case .off, .failed: return
        case .starting, .running: break
        }
        resumeOnForeground = true
        MainActor.assumeIsolated {
            // time to close the recording and the stream before the app is suspended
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
            task.value = UIApplication.shared.beginBackgroundTask(withName: "es-hosted-stop") { end() }
            shutDown(then: end)
        }
    }

    // MARK: While running

    /// The phone's address and the camera's state, for the screen and the API.
    private func watch(_ n: Node) {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] _ in
            DispatchQueue.main.async { self?.refresh() }
        }
        monitor.start(queue: DispatchQueue(label: "es-hosted-path"))
        self.monitor = monitor
        ticker = Ticker(ms: 1000, name: "node-status") { [weak self] in
            DispatchQueue.main.async { self?.refresh() }
        }
        refresh()
    }

    private func refresh() {
        guard phase == .running, let n = node else { return }
        status = n.camera.state()
        recording = n.api.recordingId
        let own = LocalAddress.addresses(listenOn)
        let shown = own.map { "\($0):\(port)" }
        if shown != addresses { addresses = shown }
        let offline = String(localized: "No address on the chosen interface: the camera cannot be reached.")
        if own.isEmpty {
            message = offline
        } else if message == offline {
            message = nil
        }
        // a stream opened on an address that is gone ends, and the PC opens one on another
        if !own.isEmpty, own != told {
            told = own
            queue.async { [self] in
                if owned?.api === n.api { n.api.addressChanged(own) }
            }
        }
    }

    // MARK: The screen's lock

    /// Meters and locks focus and exposure, as `POST /lock` does.
    func lockCamera() {
        control { _ = try $0.lock(JSON.object(JSONObject())) }
    }

    func unlockCamera() {
        control { try $0.unlock() }
    }

    private func control(_ op: @escaping (HostedCameraIOS) throws -> Void) {
        guard let camera = node?.camera, !busy else { return }
        busy = true
        message = nil
        let asked = generation
        startThread("node-control") { [self] in
            var failure: String?
            do {
                try op(camera)
            } catch {
                failure = "\(error)"
            }
            DispatchQueue.main.async { [self] in
                guard asked == generation else { return }
                busy = false
                message = failure.map { DisplayText.reason($0) }
            }
        }
    }
}
