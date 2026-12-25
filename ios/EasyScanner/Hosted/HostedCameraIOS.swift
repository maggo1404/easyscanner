import AVFoundation
import CoreImage
import Foundation
import ImageIO
import UIKit

/// The hosted mode's camera on this iPhone (docs/HOSTED.md): stills on a
/// locked profile, the preview, recordings and the live stream, over one
/// `CameraController`. The calls block and come from the server's threads,
/// never from the main one, where the camera's own words arrive.
final class HostedCameraIOS: HostedCamera, @unchecked Sendable {
    private static let pinnedFps = 30
    private static let maxVideoLongSide = 1920
    private static let previewWidth = 640
    private static let previewQuality = 0.75
    private static let previewPeriodNs: Int64 = 100_000_000
    private static let previewIdleNs: Int64 = 2_000_000_000
    private static let afWaitMs: Int64 = 4000
    private static let aeWaitMs: Int64 = 3000
    private static let aeMinMs: Int64 = 800
    private static let settleWaitMs: Int64 = 3000
    private static let applyWaitMs: Int64 = 5000
    private static let stillWaitMs: Int64 = 11_000
    private static let firstFrameMs: Int64 = 3000
    private static let maxReopenDelayMs = 30_000
    private static let keyFrameIntervalS = 1

    private struct State {
        var state = "opening"
        var lastError: String?
        var mode = "metering"
        var profile: HostedProfile?
        var controlOp: String?
        var stillSize: FrameSize?
        var videoSize = FrameSize(width: 640, height: 480)
        /// The torch is lit while a lock meters for a profile that has it.
        var meteringTorch = false
        /// How often the camera was lost.
        var losses = 0
        var latest: FilmFrame?

        var film: HostedFilm?
        var encoder: FilmEncoder?
        var sink: (any StreamVideoSink)?
        /// The camera's frames go to the encoder.
        var fed = false
        /// Why the film can no longer go on, the camera's side of it.
        var videoLost: String?

        var reopenDelayMs = 1000
        var reopenScheduled = false
    }

    private struct PreviewState {
        var askedNs: Int64 = 0
        var madeNs: Int64 = 0
        var busy = false
        var number: Int64 = 0
        var jpeg: Data?
    }

    private typealias StillAnswer = (Result<StillPhoto, HostedCameraError>) -> Void

    private let info: CameraInfo
    private let controls: HostedControls
    private let camera = CameraController()
    private let motion = MotionSource.shared
    private let st = Locked(State())
    private let pictures = Locked(PreviewState())
    private let pending = Locked<[String: StillAnswer]>([:])
    private let battery = Locked<(pct: Int?, charging: Bool?)>((nil, nil))
    private let previewQueue = DispatchQueue(label: "es-preview", qos: .utility)
    private let ciContext = CIContext()

    var session: AVCaptureSession { camera.session }

    init(info: CameraInfo) {
        self.info = info
        controls = HostedControls(
            cameraId: info.id, manualSensor: info.manualSensor, focusMinDiopters: info.maxDiopters,
            isoRange: info.isoRange, exposureRangeNs: info.exposureRangeNs, focusFixed: !info.manualFocus)
        st.with {
            $0.stillSize = info.stillSizes.first
            $0.videoSize = videoSize(maxLongSide: Self.maxVideoLongSide)
        }
    }

    private func videoSize(maxLongSide: Int) -> FrameSize {
        info.analysisSizes.first { $0.longSide <= maxLongSide } ?? info.analysisSizes.last ?? FrameSize(width: 640, height: 480)
    }

    // MARK: Life

    /// Opens the camera; `state()` says "ready" once frames come.
    func open() {
        camera.onFrame = { [weak self] f in self?.frameArrived(f) }
        camera.onStill = { [weak self] s in self?.answer(s.tag, .success(s)) }
        camera.onStillFailed = { [weak self] why, fatal, tag in
            self?.answer(tag, .failure(HostedCameraError(description: why)))
            if fatal { self?.lost(why) }
        }
        camera.onError = { [weak self] why in self?.lost(why) }
        camera.onRecovered = { [weak self] in
            self?.st.with { if $0.state == "error" { $0.state = "opening" } }
        }
        motion.watchTilt(true)
        openCamera()
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { UIDevice.current.isBatteryMonitoringEnabled = true }
            self?.readBattery()
        }
    }

    private func openCamera() {
        let s = st.value
        camera.open(info, size: s.videoSize, setup: setup(s))
        camera.setWhiteBalance(whiteBalance(s))
        camera.setStills(true)
    }

    /// Closes the camera; stills on their way fail. `done` on the main thread.
    func close(_ done: @escaping () -> Void) {
        let encoder = st.with { s -> FilmEncoder? in
            s.state = "closed"
            s.fed = false
            s.sink = nil
            s.film = nil
            let e = s.encoder
            s.encoder = nil
            return e
        }
        failPending("the camera was closed")
        motion.watchTilt(false)
        camera.setFilm(nil)
        camera.close {
            encoder?.quit()
            done()
        }
    }

    /// The camera is gone, on the main thread: what was on its way fails, and
    /// it is tried again a longer moment each time.
    private func lost(_ why: String) {
        var film: FilmEncoder?
        let delay = st.with { s -> Int? in
            guard s.state != "closed" else { return nil }
            s.state = "error"
            s.lastError = why
            s.losses += 1
            s.latest = nil
            if s.fed, s.sink == nil {
                s.fed = false
                s.videoLost = s.videoLost ?? "the camera was lost while filming: \(why)"
                film = s.encoder
            }
            // a white balance that was only held cannot be put back without metering again
            if s.mode == "locked", s.profile?.wbGains.isEmpty != false { s.mode = "metering" }
            if s.reopenScheduled { return nil }
            s.reopenScheduled = true
            let d = s.reopenDelayMs
            s.reopenDelayMs = min(d * 2, Self.maxReopenDelayMs)
            return d
        }
        failPending(why)
        if let film {
            camera.setFilm(nil)
            startThread("node-film-lost") { film.pause() }
        }
        guard let delay else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
            guard let self else { return }
            let still = self.st.with { s -> Bool in
                s.reopenScheduled = false
                if s.state != "error" { return false }
                s.state = "opening"
                return true
            }
            guard still else { return }
            self.openCamera()
            let feeding = self.st.with { s -> FilmEncoder? in s.fed && s.sink != nil ? s.encoder : nil }
            if let feeding {
                self.camera.whenApplied { [camera = self.camera] in camera.setFilm(feeding) }
                // the host decodes again from a key frame
                feeding.requestKeyFrame()
                self.st.with { $0.videoLost = nil }
            }
        }
    }

    private func frameArrived(_ f: CameraFrame) {
        st.with { s in
            s.latest = f.record
            if s.state == "opening" || s.state == "error" {
                s.state = "ready"
                s.lastError = nil
                s.reopenDelayMs = 1000
            }
        }
        offerPreview(f)
    }

    // MARK: The camera's controls

    private func setup(_ s: State) -> CameraSetup {
        var out = CameraSetup(
            fps: s.film?.fps ?? Self.pinnedFps, manualFocus: false, focusDiopters: 0,
            manualExposure: false, exposureUs: 10_000, iso: 100, exposureComp: 0)
        if s.mode == "locked", let p = s.profile {
            // the film's own exposure and sensitivity where it has them
            let exposure = s.film?.exposureNs.map { controls.clampExposure($0) } ?? p.exposureNs
            out.manualExposure = true
            out.exposureUs = Int(exposure / 1000)
            out.iso = s.film?.iso.map { controls.clampIso($0) } ?? p.iso
            out.manualFocus = !p.focusFixed
            out.focusDiopters = p.focusDiopters
            out.torch = p.torch
        } else {
            out.torch = s.meteringTorch
        }
        return out
    }

    private func whiteBalance(_ s: State) -> CameraWhiteBalance {
        guard s.mode == "locked", let p = s.profile else { return .auto }
        return p.wbGains.isEmpty ? .hold : .gains(p.wbGains)
    }

    /// The camera set as the state says, once this returns. False when it does not answer.
    @discardableResult
    private func push() -> Bool {
        let s = st.value
        camera.setSize(s.videoSize)
        camera.apply(setup(s))
        camera.setWhiteBalance(whiteBalance(s))
        let latch = Latch()
        camera.whenApplied { latch.fire() }
        return latch.wait(ms: Self.applyWaitMs)
    }

    /// Waits for `test`; false when the time ran out or the camera was lost.
    private func wait(_ ms: Int64, _ test: () -> Bool) -> Bool {
        let until = HostClock.ns() + ms * 1_000_000
        while true {
            if st.value.state != "ready" { return false }
            if test() { return true }
            if HostClock.ns() >= until { return false }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    private func requireManual() throws {
        let s = st.value
        if s.state != "ready" {
            throw HostedCameraError(description: "camera is \(s.state)" + (s.lastError.map { ": \($0)" } ?? ""))
        }
        if let why = controls.refusal { throw HostedCameraError(description: why) }
    }

    /// One change of the camera at a time.
    private func control<T>(_ name: String, _ block: () throws -> T) throws -> T {
        let busy = st.with { s -> String? in
            if let other = s.controlOp { return other }
            s.controlOp = name
            return nil
        }
        if let busy { throw HostedCameraError(description: "busy: \(busy) in progress") }
        defer { st.with { $0.controlOp = nil } }
        return try block()
    }

    private func notStreaming() throws {
        if st.value.sink != nil {
            throw HostedCameraError(description: "a stream is open: the profile cannot change until it is closed")
        }
    }

    // MARK: HostedCamera

    func state() -> HostedCameraState {
        let s = st.value
        let p = s.mode == "locked" ? s.profile : nil
        let issues = p.map { settleIssues($0, s.latest) } ?? []
        return HostedCameraState(
            state: s.state, mode: s.mode, settled: p != nil && issues.isEmpty && s.state == "ready",
            settleIssues: issues, lastError: s.lastError, cameraId: info.id,
            stillSize: s.stillSize, profile: p, controlOp: s.controlOp)
    }

    /// Where the latest frame is not on the profile yet.
    private func settleIssues(_ p: HostedProfile, _ r: FilmFrame?) -> [String] {
        guard let r else { return ["no frame yet"] }
        var out: [String] = []
        // the same tolerances a still is verified with: a camera rounds what it is asked for to its own steps
        if !HostedProfile.near(Double(p.exposureNs), r.exposureNs.map { Double($0) }, relative: HostedProfile.exposureTolerance, slack: 0) {
            out.append("exposure")
        }
        if !HostedProfile.near(Double(p.iso), r.iso.map { Double($0) }, relative: HostedProfile.isoTolerance, slack: 1) {
            out.append("iso")
        }
        if !p.focusFixed {
            if !HostedProfile.near(Double(p.focusDiopters), r.focusDiopters.map { Double($0) }, relative: HostedProfile.focusTolerance, slack: HostedProfile.focusSlack) {
                out.append("focus")
            }
            if r.lensMoving == true { out.append("lens moving") }
        }
        return out
    }

    func capabilities() -> JSON {
        let still = st.value.stillSize
        func pair(_ s: FrameSize) -> JSON { JSON.list([s.width, s.height]) }
        let stillSize: JSON? = still.map { pair($0) }
        let isoRange: JSON? = info.isoRange.map { JSON.list([$0.lowerBound, $0.upperBound]) }
        let exposureRange: JSON? = info.exposureRangeNs.map { JSON.list([$0.lowerBound, $0.upperBound]) }
        let focal: Double? = info.equivalentFocalMm.map { ($0 * 10).rounded() / 10 }
        var o = JSON.obj([
            "camera_id": info.id, "sensor_orientation": 90, "lens_facing": "back", "lens": info.lens.rawValue,
            "equivalent_focal_mm": focal, "manual_sensor": info.manualSensor,
        ])
        o.put("still_size", stillSize)
        o.put("still_sizes", JSON.array(info.stillSizes.map { pair($0) }))
        o.put("preview_size", pair(FrameSize(width: Self.previewWidth, height: Self.previewWidth * 3 / 4)))
        o.put("iso_range", isoRange)
        o.put("exposure_range_ns", exposureRange)
        o.put("focus_min_diopters", Double(info.maxDiopters))
        o.put("focus_fixed", controls.focusFixed)
        return o
    }

    func lock(_ hint: JSON) throws -> HostedProfile {
        try control("lock") {
            try notStreaming()
            try requireManual()
            let before = st.value
            // meter: auto exposure and white balance, and one autofocus run where there is a lens to move
            st.with {
                $0.mode = "metering"
                $0.meteringTorch = before.profile?.torch ?? false
            }
            defer {
                st.with { $0.meteringTorch = false }
                push()
            }
            do {
                return try meter(hint, before)
            } catch {
                restore(before)
                throw error
            }
        }
    }

    private func meter(_ hint: JSON, _ before: State) throws -> HostedProfile {
        guard push() else { throw HostedCameraError(description: "the camera could not meter: it does not answer") }
        if !controls.focusFixed { camera.refocus() }
        let since = HostClock.ns()
        if !controls.focusFixed {
            // the run takes a moment to begin
            Thread.sleep(forTimeInterval: 0.4)
            if !wait(Self.afWaitMs, { camera.meter()?.focusing == false }) {
                throw HostedCameraError(description: "autofocus did not finish within \(Self.afWaitMs) ms: the lens is still moving")
            }
        }
        // a scene that never converges is locked as it is
        _ = wait(Self.aeWaitMs) {
            guard HostClock.ns() - since >= Self.aeMinMs * 1_000_000, let m = camera.meter() else { return false }
            return !m.exposing && !m.balancing
        }
        guard st.value.state == "ready", let m = camera.meter() else { throw HostedCameraError(description: "the camera reports no frame") }
        let manual = m.manualWhiteBalance && m.whiteBalance.count == 4
        let p = try controls.metered(
            exposureNs: m.exposureNs, iso: m.iso, focus: FocusScale.diopters(lensPosition: m.lensPosition), hint: hint,
            wbMode: manual ? "manual" : "auto_locked", torch: before.profile?.torch ?? false,
            wbGains: manual ? m.whiteBalance : [])
        try apply(p)
        return p
    }

    func profile(_ patch: JSON) throws -> HostedProfile {
        try control("profile change") {
            try notStreaming()
            try requireManual()
            let before = st.value
            let next = try controls.patched(before.profile, patch)
            do {
                try apply(next)
            } catch {
                restore(before)
                push()
                throw error
            }
            return next
        }
    }

    /// Back to where a failed lock or profile change began.
    private func restore(_ before: State) {
        st.with { s in
            s.profile = before.profile
            // a held white balance does not survive the loss of the camera
            let lostHold = before.mode == "locked" && before.profile?.wbGains.isEmpty != false && s.losses != before.losses
            s.mode = lostHold ? "metering" : before.mode
        }
    }

    /// Makes `p` the profile and waits until the camera is on it.
    private func apply(_ p: HostedProfile) throws {
        st.with {
            $0.profile = p
            $0.mode = "locked"
            $0.meteringTorch = false
        }
        if !push() { throw HostedCameraError(description: "the camera did not take the profile: it does not answer") }
        let since = HostClock.ns()
        // only frames exposed after the change count
        let settled = wait(Self.settleWaitMs) {
            guard let r = st.value.latest, r.tsNs > since else { return false }
            return settleIssues(p, r).isEmpty
        }
        if !settled {
            let issues = settleIssues(p, st.value.latest).joined(separator: ", ")
            throw HostedCameraError(description: "the camera did not settle on the profile within \(Self.settleWaitMs) ms: \(issues)")
        }
    }

    func unlock() throws {
        try control("unlock") {
            try notStreaming()
            st.with { $0.mode = "metering" }
            push()
        }
    }

    // MARK: Stills

    func shoot(onExposed: @escaping (HostedFrame) -> Void, onPhoto: @escaping (Result<StillPhoto, HostedCameraError>) -> Void) {
        let s = st.value
        guard s.state == "ready" else {
            onPhoto(.failure(HostedCameraError(description: "camera is \(s.state)")))
            return
        }
        takeStill(onPhoto: onPhoto, onExposed: onExposed)
    }

    /// iOS says what a photograph was exposed with only with the photograph,
    /// so `onExposed` comes right before it.
    private func takeStill(onPhoto: @escaping StillAnswer, onExposed: ((HostedFrame) -> Void)?) {
        let tag = UUID().uuidString
        pending.with {
            $0[tag] = { result in
                if case .success(let still) = result {
                    onExposed?(HostedFrame(
                        sensorTimestampNs: still.timestampNs, exposureNs: still.exposureNs, iso: still.iso,
                        focusDiopters: still.focusDiopters))
                }
                onPhoto(result)
            }
        }
        // a still the camera says nothing more about must not wait for ever
        let waitMs = Self.stillWaitMs + 2 * (st.value.profile?.exposureNs ?? 0) / 1_000_000
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(Int(waitMs))) { [weak self] in
            self?.answer(tag, .failure(HostedCameraError(description: "the camera delivered no photograph within \(waitMs) ms")))
        }
        camera.captureStill(tag: tag)
    }

    /// Each still gets one answer.
    private func answer(_ tag: String?, _ result: Result<StillPhoto, HostedCameraError>) {
        guard let tag, let done = pending.with({ $0.removeValue(forKey: tag) }) else { return }
        if case .success(let s) = result {
            st.with { $0.stillSize = FrameSize(width: s.width, height: s.height) }
        }
        done(result)
    }

    private func failPending(_ why: String) {
        let all = pending.with { p -> [StillAnswer] in
            let out = Array(p.values)
            p = [:]
            return out
        }
        for done in all { done(.failure(HostedCameraError(description: why))) }
    }

    // MARK: Preview

    private func offerPreview(_ f: CameraFrame) {
        let now = HostClock.ns()
        let wanted = pictures.with { p -> Bool in
            // nobody looks: the frame is not copied
            guard !p.busy, now - p.askedNs <= Self.previewIdleNs, now - p.madeNs >= Self.previewPeriodNs else { return false }
            p.busy = true
            p.madeNs = now
            return true
        }
        guard wanted else { return }
        let pixels = f.pixels
        previewQueue.async {
            let jpeg = self.compress(pixels)
            self.pictures.with { p in
                p.busy = false
                if let jpeg {
                    p.number += 1
                    p.jpeg = jpeg
                }
            }
        }
    }

    private func compress(_ pixels: CVPixelBuffer) -> Data? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let image = CIImage(cvPixelBuffer: pixels)
        let scale = CGFloat(Self.previewWidth) / image.extent.width
        let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        return ciContext.jpegRepresentation(of: small, colorSpace: space, options: [quality: Self.previewQuality])
    }

    func preview() -> (Int64, Data)? {
        let now = HostClock.ns()
        return pictures.with { p -> (Int64, Data)? in
            // nobody looked for a while: the JPEG kept is old, and a new one is on its way
            if now - p.askedNs > Self.previewIdleNs { p.jpeg = nil }
            p.askedNs = now
            return p.jpeg.map { (p.number, $0) }
        }
    }

    // MARK: Tilt, calibration, device

    func tilt() -> JSON { motion.tilt() }

    func calibration() -> JSON? { HostedCalibration.block(cameraId: info.id) }

    func device() -> JSON {
        DispatchQueue.main.async { [weak self] in self?.readBattery() }
        let b = battery.value
        var o = JSON.object(JSONObject())
        if let pct = b.pct { o.put("battery_pct", pct) }
        if let charging = b.charging { o.put("charging", charging) }
        o.put("thermal", thermal())
        o.put("storage_free_bytes", AppFiles.freeBytes(AppFiles.caches))
        return o
    }

    /// On the main thread.
    private func readBattery() {
        let read = MainActor.assumeIsolated { () -> (Int?, Bool?) in
            let d = UIDevice.current
            let level = d.batteryLevel
            let state = d.batteryState
            return (level < 0 ? nil : Int((level * 100).rounded()), state == .unknown ? nil : state != .unplugged)
        }
        battery.value = (read.0, read.1)
    }

    private func thermal() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: "none"
        case .fair: "light"
        case .serious: "severe"
        case .critical: "critical"
        @unknown default: "none"
        }
    }

    func imu() -> MotionCursor? {
        let gyro = motion.sensors.contains { $0.kind == MotionSource.kindGyro || $0.kind == MotionSource.kindGyroRaw }
        return gyro ? motion.cursor(kinds: [MotionSource.kindGyro, MotionSource.kindAccel, MotionSource.kindGyroRaw]) : nil
    }

    // MARK: Film and stream

    var video: any HostedVideo { CameraFilmSide(owner: self) }
    var stream: any HostedStreamVideo { CameraStreamSide(owner: self) }

    /// The camera has one film: a recording and a stream never share it.
    private func encoderFree() throws {
        if st.value.encoder != nil {
            throw HostedCameraError(description: "the encoder is taken: a recording or a stream is open; close it first")
        }
    }

    private func lockedProfile() throws -> HostedProfile {
        let s = st.value
        guard s.mode == "locked", let p = s.profile else { throw HostedCameraError(description: "no locked profile") }
        return p
    }

    private func spec(_ e: FilmEncoder.Setup, _ film: HostedFilm, _ p: HostedProfile, keyFrameS: Int, chunkS: Double?) -> FilmSpec {
        FilmSpec(
            cameraId: info.id, activeArray: (info.activeArray.width, info.activeArray.height), size: (e.size.width, e.size.height),
            fps: film.fps, codec: e.codec, encoder: e.encoder, bitrate: e.bitrate, bitrateMode: e.bitrateMode, quality: e.quality,
            keyFrameIntervalS: keyFrameS, chunkS: chunkS,
            exposureNs: film.exposureNs.map { controls.clampExposure($0) } ?? p.exposureNs,
            iso: film.iso.map { controls.clampIso($0) } ?? p.iso,
            focusDiopters: Double(p.focusDiopters),
            lensPosition: p.focusFixed ? nil : FocusScale.lensPosition(diopters: p.focusDiopters))
    }

    // a recording

    fileprivate var filmFailure: String? {
        let s = st.value
        return s.videoLost ?? s.encoder?.failure
    }

    fileprivate var filmEncoder: FilmEncoder? { st.value.encoder }

    fileprivate func openFilm(_ film: HostedFilm, _ dir: URL) throws -> FilmSpec {
        try control("record") {
            try requireManual()
            try encoderFree()
            let p = try lockedProfile()
            let size = videoSize(maxLongSide: Self.maxVideoLongSide)
            let encoder: FilmEncoder
            do {
                encoder = try FilmEncoder(
                    size: size, fps: film.fps, bitrate: film.bitrate, mode: film.bitrateMode, codec: nil,
                    keyFrameS: Self.keyFrameIntervalS, lowLatency: false)
                try encoder.begin(dir: dir, chunkS: film.chunkS)
            } catch {
                throw HostedCameraError(description: "\(error)")
            }
            st.with {
                $0.encoder = encoder
                $0.film = film
                $0.videoSize = size
                $0.videoLost = nil
            }
            if !push() {
                releaseFilm()
                throw HostedCameraError(description: "the camera does not take the video")
            }
            return spec(encoder.setup, film, p, keyFrameS: Self.keyFrameIntervalS, chunkS: film.chunkS)
        }
    }

    fileprivate func startFilm() throws {
        guard let encoder = st.value.encoder, st.value.sink == nil else { throw HostedCameraError(description: "no recording is open") }
        let s = st.value
        guard s.state == "ready" else {
            throw HostedCameraError(description: "camera is \(s.state)" + (s.lastError.map { ": \($0)" } ?? ""))
        }
        // the frames from now on, in a new chunk that begins with a key frame
        let latch = encoder.resume(fromUs: HostClock.ns() / 1000)
        st.with { $0.fed = true }
        camera.setFilm(encoder)
        if !latch.wait(ms: Self.firstFrameMs) {
            stopFilm()
            throw HostedCameraError(description: "no frame reached the encoder within \(Self.firstFrameMs / 1000) s")
        }
        if let why = filmFailure {
            stopFilm()
            throw HostedCameraError(description: why)
        }
    }

    fileprivate func stopFilm() {
        camera.setFilm(nil)
        let encoder = st.with { s -> FilmEncoder? in
            s.fed = false
            return s.encoder
        }
        encoder?.pause()
    }

    fileprivate func closeFilm() throws {
        let s = st.value
        // the stream's encoder is not a recording's to close
        guard let encoder = s.encoder, s.sink == nil else { return }
        if s.fed { stopFilm() }
        defer {
            releaseFilm()
            push()
        }
        do {
            try encoder.end()
        } catch {
            throw HostedCameraError(description: "\(error)")
        }
    }

    private func releaseFilm() {
        camera.setFilm(nil)
        let encoder = st.with { s -> FilmEncoder? in
            let e = s.encoder
            s.encoder = nil
            s.film = nil
            s.sink = nil
            s.fed = false
            return e
        }
        encoder?.quit()
    }

    // a stream

    fileprivate func openStream(_ film: StreamFilm, _ sink: any StreamVideoSink) throws -> StreamVideoSpec {
        try control("stream") {
            try requireManual()
            let p = try lockedProfile()
            try encoderFree()
            let size = videoSize(maxLongSide: film.maxLongSide)
            let encoder: FilmEncoder
            do {
                encoder = try FilmEncoder(
                    size: size, fps: film.fps, bitrate: film.bitrate, mode: film.bitrateMode, codec: film.codec,
                    keyFrameS: film.keyFrameS, lowLatency: film.lowLatency)
            } catch {
                throw HostedCameraError(description: "\(error)")
            }
            encoder.stream(sink)
            let asFilm = HostedFilm(
                fps: film.fps, bitrate: film.bitrate, bitrateMode: film.bitrateMode, chunkS: 0,
                exposureNs: film.exposureNs, iso: film.iso)
            st.with {
                $0.encoder = encoder
                $0.film = asFilm
                $0.sink = sink
                $0.videoSize = size
                $0.videoLost = nil
            }
            if !push() {
                releaseFilm()
                throw HostedCameraError(description: "the camera does not take the video")
            }
            let filmSpec = spec(encoder.setup, asFilm, p, keyFrameS: film.keyFrameS, chunkS: nil)
            return StreamVideoSpec(film: filmSpec, lowLatency: encoder.setup.lowLatency, engineCamera: engineCamera(p))
        }
    }

    /// The `camera` section the engine's configuration would get for this camera, on `p`.
    private func engineCamera(_ p: HostedProfile) -> JSON {
        var o = JSON.obj(["id": info.id])
        if let guess = info.guess { o.put("guess", guess.json) }
        // locked: the lens stands where the profile has it
        o.put("focus_diopters", p.focusDiopters)
        o.put("timestamp_source", HostClock.timestampSource)
        return o
    }

    fileprivate func feedStream(_ on: Bool) throws {
        let s = st.value
        guard let encoder = s.encoder, s.sink != nil else {
            if on { throw HostedCameraError(description: "no stream is open") }
            return
        }
        if on, s.state != "ready" {
            throw HostedCameraError(description: "camera is \(s.state)" + (s.lastError.map { ": \($0)" } ?? ""))
        }
        st.with {
            $0.fed = on
            if on { $0.videoLost = nil }
        }
        camera.setFilm(on ? encoder : nil)
        if on { encoder.requestKeyFrame() }
    }

    fileprivate func streamStill(_ done: @escaping (Result<StillPhoto, HostedCameraError>) -> Void) {
        let s = st.value
        guard s.state == "ready", s.sink != nil, s.fed else {
            done(.failure(HostedCameraError(description: s.videoLost ?? "the camera does not feed the stream")))
            return
        }
        takeStill(onPhoto: done, onExposed: nil)
    }

    fileprivate func closeStream() {
        guard st.value.sink != nil else { return }
        camera.setFilm(nil)
        filmEncoder?.stream(nil)
        releaseFilm()
        push()
    }

    fileprivate func streamColor() -> JSON? { st.value.encoder?.color }
}

private final class CameraFilmSide: HostedVideo {
    private let owner: HostedCameraIOS

    init(owner: HostedCameraIOS) { self.owner = owner }

    var failure: String? { owner.filmFailure }
    var frames: Int { owner.filmEncoder?.frames ?? 0 }
    var chunks: Int { owner.filmEncoder?.chunks ?? 0 }
    func open(_ film: HostedFilm, dir: URL) throws -> FilmSpec { try owner.openFilm(film, dir) }
    func start() throws { try owner.startFilm() }
    func stop() throws { owner.stopFilm() }
    func close() throws { try owner.closeFilm() }
}

private final class CameraStreamSide: HostedStreamVideo {
    private let owner: HostedCameraIOS

    init(owner: HostedCameraIOS) { self.owner = owner }

    var failure: String? { owner.filmFailure }
    func open(_ film: StreamFilm, sink: any StreamVideoSink) throws -> StreamVideoSpec { try owner.openStream(film, sink) }
    func feed(_ on: Bool) throws { try owner.feedStream(on) }
    func keyFrame() { owner.filmEncoder?.requestKeyFrame() }
    func still(_ done: @escaping (Result<StillPhoto, HostedCameraError>) -> Void) { owner.streamStill(done) }
    func close() { owner.closeStream() }
    func color() -> JSON? { owner.streamColor() }
}
