import Foundation
import UIKit

/// The scan screen with its engine on a PC (docs/STREAM.md, "Phone-led"). The
/// camera's frames go to a hardware encoder and from it, each with its record,
/// to the PC at `host:port`; the engine there is `engine`, which the screen
/// drives as it drives its own. No engine runs on the phone, and the phone
/// writes no capture: the PC does.
///
/// Opened once per screen, on the camera and size it first opens with. Used on
/// the main thread; the encoder is set up off it.
final class PhoneLed: @unchecked Sendable {
    /// `/stream/open`'s defaults (docs/STREAM.md).
    private static let bitrate = 20_000_000
    private static let keyFrameS = 1
    /// How long a HELLO waits for the film's first frame.
    private static let helloWaitMs: Int64 = 1000

    let host: String
    let port: Int
    let engine: RemoteEngine
    /// The stream's own cursor, so that another one on the sensors keeps its samples.
    private let cursor: MotionCursor
    private let motionSensors: [ImuSensor]
    /// The stream is open and wants the sensors.
    private var imuOpen = false
    private var opened = false
    private var closed = false
    private var encoder: FilmEncoder?
    private let battery: Locked<JSON>
    private var batteryTicker: Ticker?

    init(host: String, port: Int, listener: any ScanEngineListener, motion: MotionSource) {
        self.host = host
        self.port = port
        let cursor = motion.cursor(kinds: [1, 2])
        self.cursor = cursor
        motionSensors = cursor.sensors
        let battery = Locked(JSON.object(JSONObject()))
        self.battery = battery
        engine = RemoteEngine(listener: listener, motion: cursor,
                              keep: { HostedCalibration.keep($0, $1) },
                              device: { PhoneLed.deviceState(battery.value) })
    }

    /// The stream opens on `camera`, filming `info`'s camera at `size`: the
    /// encoder is set up and joins the camera, then the phone's HELLO and the
    /// connection. A stream that cannot be set up is closed for the screen
    /// (`RemoteEngine.link`) with why.
    func open(camera: CameraController, info: CameraInfo, size: FrameSize, settings: AppSettings) {
        if opened { return }
        opened = true
        watchBattery()
        startThread("phone-led-open") { [self] in
            do {
                try start(camera: camera, info: info, size: size, settings: settings)
            } catch {
                engine.cannotOpen("the stream cannot be set up: \(error)")
            }
        }
    }

    private func start(camera: CameraController, info: CameraInfo, size: FrameSize, settings: AppSettings) throws {
        // no PC to connect to: nothing is set up for it
        if let why = StreamClient.refusal(host: host, port: port) { throw SocketError(description: why) }
        let fps = Int(settings.targetFps)
        let enc = try FilmEncoder(size: size, fps: fps, bitrate: Self.bitrate, mode: FilmFiles.vbr, codec: nil,
                                  keyFrameS: Self.keyFrameS, lowLatency: true)
        let streamId = StreamProtocol.newStreamId()
        let wantsImu = settings.imu.wanted
        // made for each connection: a PC that started again gets the calibrations kept since
        let hello = { [weak self] () -> String in
            guard let self else { return "{}" }
            return self.hello(streamId: streamId, info: info, settings: settings, encoder: enc)
        }
        var video = RemoteEngine.Video(fps: fps, keyFrame: { enc.requestKeyFrame() }, failure: { enc.failure })
        video.exposureNs = {
            let now = AppSettings.load()
            return now.manualExposure && info.manualSensor ? Int64(now.exposureUs) * 1000 : 0
        }
        // read at each still: the PC's engine may have saved another since
        video.calibration = { HostedCalibration.block(cameraId: info.id) }

        let session = engine.open(streamId: streamId, hello: hello, video: video)
        // from here on a failure closes the open stream (RemoteEngine.cannotOpen)
        enc.stream(engine)
        let client = StreamClient(session: session, host: host, port: port)
        DispatchQueue.main.async { [self] in
            if closed {
                // the screen went meanwhile: its release has ended the stream
                enc.stream(nil)
                enc.quit()
                return
            }
            encoder = enc
            if wantsImu {
                imuOpen = true
                cursor.listen(hz: MotionSource.requestedHz)
            }
            camera.setFilm(enc)
            client.start()
        }
    }

    /// The phone's HELLO beyond the keys every one has (docs/STREAM.md,
    /// "HELLO"). On a stream thread.
    private func hello(streamId: String, info: CameraInfo, settings: AppSettings, encoder: FilmEncoder) -> String {
        // the first one waits a moment for the film, whose encoder then knows its colour
        let until = HostClock.ns() + Self.helloWaitMs * 1_000_000
        while encoder.frames == 0, encoder.failure == nil, HostClock.ns() < until {
            Thread.sleep(forTimeInterval: 0.01)
        }
        var extra = JSON.object(JSONObject())
        extra.put("device", CaptureFiles.device(appVersion: AppFiles.version))
        extra.put("video", JSON.obj(["encoder": encoder.setup.encoder, "prepend_header_requested": true, "low_latency": encoder.setup.lowLatency]))
        extra.put("clocks", JSON.obj(["timestamp_source": HostClock.timestampSource, "video_timebase": HostClock.videoTimebase, "boot_minus_mono_ns": 0]))
        extra.put("camera", CaptureFiles.scanCamera(
            info: info, settings: settings, setup: encoder.setup, keyFrameS: Self.keyFrameS, chunkS: nil,
            intrinsics: HostedCalibration.block(cameraId: info.id), videoColor: encoder.color))
        var imu: JSON?
        if settings.imu.wanted, !motionSensors.isEmpty {
            imu = ImuFiles.header(chunk: nil, requestedHz: MotionSource.requestedHz, sensors: motionSensors, dropped: nil)
        }
        extra.put("imu", imu)
        extra.put("engine_camera", settings.nativeConfig(camera: info, guess: info.guess)["camera"])
        extra.put("calibration", HostedCalibration.files())
        return StreamProtocol.phoneHello(streamId: streamId, accepts: RemoteEngine.accepts, extra: extra)
    }

    /// The screen pauses: the cursor stops listening.
    func pauseImu() {
        if imuOpen { cursor.stop() }
    }

    /// The screen is back with the stream still open.
    func resumeImu() {
        if imuOpen && !closed { cursor.listen(hz: MotionSource.requestedHz) }
    }

    /// The screen goes: the film leaves the camera, the stream ends (`END`),
    /// then `released` on the main thread.
    func close(camera: CameraController, _ released: @escaping () -> Void) {
        closed = true
        imuOpen = false
        cursor.stop()
        batteryTicker?.stop()
        if let enc = encoder {
            encoder = nil
            camera.removeFilm(enc)
            enc.stream(nil)
            enc.quit()
        }
        engine.release(released)
    }

    /// UIKit tells the battery on the main thread only; `STATUS` reads this copy.
    private func watchBattery() {
        let battery = self.battery
        let read: () -> Void = {
            MainActor.assumeIsolated {
                let device = UIDevice.current
                device.isBatteryMonitoringEnabled = true
                var o = JSON.object(JSONObject())
                if device.batteryLevel >= 0 { o.put("battery_pct", Int((device.batteryLevel * 100).rounded())) }
                if device.batteryState != .unknown { o.put("charging", device.batteryState == .charging || device.batteryState == .full) }
                battery.value = o
            }
        }
        DispatchQueue.main.async { read() }
        batteryTicker = Ticker(ms: 5000, name: "phone-led-battery") {
            DispatchQueue.main.async { read() }
        }
    }

    /// `STATUS`'s `device`, as `/status` has it.
    private static func deviceState(_ battery: JSON) -> JSON {
        var o = battery
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: o.put("thermal", "none")
        case .fair: o.put("thermal", "light")
        case .serious: o.put("thermal", "severe")
        case .critical: o.put("thermal", "critical")
        @unknown default: break
        }
        return o
    }
}
