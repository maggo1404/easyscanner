import Foundation

/// The scanner's read-outs from one frame result: the status chips over the
/// camera picture (what a person scanning needs at a glance) and the full
/// engineering HUD (expert mode, or a tap on the picture). Formatting only, no
/// views, so the rules for what a chip says are unit-tested.
enum Hud {
    enum Board: Equatable {
        /// `goodFit`: the pose fits within the scan gate's reprojection limit.
        case seen(corners: Int, goodFit: Bool)
        /// Markers but no ChArUco corners: the settings name another board.
        case wrong(markers: Int)
        case missing
    }

    enum Gyro: Equatable {
        case calibrating(percent: Int, lastFitRejected: Bool)
        case calibrated
        case noClock
    }

    static func board(_ r: FrameResult, maxRmsPx: Double) -> Board {
        if r.flag(H.detected) {
            return .seen(corners: r.int(H.nCorners), goodFit: Double(r[H.reprojRms]) <= maxRmsPx)
        }
        if r[H.nMarkers] >= 4 { return .wrong(markers: r.int(H.nMarkers)) }
        return .missing
    }

    /// The gyroscope's state, nil when it is off.
    static func gyro(_ r: FrameResult) -> Gyro? {
        let raw = 100 * r[H.imuProgress]
        let pct = raw.isFinite ? Int(min(max(raw, 0), 100)) : 0
        switch r.imu {
        case .collecting: return .calibrating(percent: pct, lastFitRejected: false)
        case .rejected: return .calibrating(percent: pct, lastFitRejected: true)
        case .calibrated: return .calibrated
        case .noClock: return .noClock
        case .off: return nil
        }
    }

    /// The confirmed points, or nil while the cloud holds nothing at all.
    static func cloud(_ r: FrameResult) -> Float? { r[H.cloudRaw] > 0 ? r[H.cloudPoints] : nil }

    /// Why the gate holds this frame's points back while scanning; nil when it takes them (or is off).
    static func hold(_ r: FrameResult, gateOn: Bool, scanning: Bool) -> Int? {
        guard gateOn, scanning else { return nil }
        let reason = r.int(H.gateReason)
        return reason != GateReason.accept.rawValue ? reason : nil
    }

    /// Why the scan gate holds the frame's points back (`goodRun`: frames in a row that passed).
    static func gateLabel(_ reason: Int, goodRun: Int, recoverFrames: Int) -> String {
        guard let why = GateReason(rawValue: reason) else { return "?" }
        switch why {
        case .accept: return String(localized: "ok")
        case .noPose: return String(localized: "no board")
        case .fewCorners: return String(localized: "too few board corners")
        case .poseRms: return String(localized: "board pose fits badly")
        case .ambiguous: return String(localized: "pose ambiguous, tilt the \(DeviceName.current)")
        case .imuDisagree: return String(localized: "gyro disagrees with the board")
        case .settling: return String(localized: "measuring motion")
        case .moving: return String(localized: "moving too fast")
        case .turning: return String(localized: "turning too fast")
        case .unpredictable: return String(localized: "pose unsteady")
        case .jump: return String(localized: "pose jumped")
        case .imprecise: return String(localized: "too few ring markers for a tight pose")
        case .tilted: return String(localized: "pose disagrees with gravity (was the board moved?)")
        case .blurred: return String(localized: "moved while the shutter was open")
        case .recovering: return String(localized: "steadying \(goodRun)/\(recoverFrames)")
        }
    }

    static func photoStateLabel(_ state: Int) -> String {
        guard let s = PhotoState(rawValue: state) else { return "?" }
        switch s {
        case .waiting: return String(localized: "waiting")
        case .inFlight: return String(localized: "taking...")
        case .holdNoBoard: return String(localized: "due: no board")
        case .holdPoseRms: return String(localized: "due: pose rms high")
        case .holdFewCorners: return String(localized: "due: too few board corners")
        case .holdSettling: return String(localized: "due: measuring motion")
        case .holdMoving: return String(localized: "due: hold steady")
        case .noPhotos: return String(localized: "scan only")
        case .off: return "?"
        }
    }

    static func pointsText(_ n: Float) -> String {
        if !n.isFinite { return "0" }
        if n >= 1e6 { return shown("%.1f M", Double(n / 1e6)) }
        if n >= 1e3 { return fmt("%.0f k", Double(n / 1e3)) }
        return String(Int(n))
    }

    /// An expert mode's own last line.
    enum ModeLine { case plain, camera, laser }

    /// What the full HUD needs besides the frame.
    struct Context {
        var fps: Double
        /// The resolution governor's status, nil at a fixed resolution.
        var governor: String?
        /// The core's word on the intrinsics in use ("calibrated", "camera estimate"…).
        var intrinsics: String
        var gateOn: Bool
        var recoverFrames: Int
        var modeLine: ModeLine
    }

    /// The gyroscope's HUD line: rate, calibration, this frame's check against the board.
    static func imuLine(_ r: FrameResult) -> String {
        let rmsValue = r[H.imuRmsDeg]
        let rms = rmsValue.isNaN ? "-" : fmt("%.2f°", Double(rmsValue))
        let state: String
        switch gyro(r) {
        case .calibrating(let percent, let rejected)?:
            state = rejected ? "calibrating \(percent)%, last fit \(rms)" : "calibrating \(percent)% (turn it about two axes)"
        case .calibrated?: state = "calibrated rms \(rms)"
        case .noClock?: state = "no clock shared with the camera"
        case nil: return "gyro: off"
        }
        let d = r[H.gyroDisagreeDeg]
        let tilt = r[H.tiltErrorDeg]
        var check = d.isNaN ? "" : fmt("  vs board %.1f°", Double(d))
        if !tilt.isNaN { check += fmt("  vs gravity %.1f°", Double(tilt)) }
        return fmt("gyro %.0f Hz  ", Double(r[H.imuRateHz])) + state + check
    }

    /// The engineering HUD: every number the core reports, a line per subsystem.
    static func full(_ r: FrameResult, _ c: Context) -> String {
        func f(_ slot: Int) -> Double { Double(r[slot]) }
        func n(_ slot: Int) -> Int { r.int(slot) }
        func has(_ slot: Int) -> Bool { !r[slot].isNaN }
        var s = fmt("%.0fx%.0f  %.1f fps  proc %.1f ms ", f(H.frameW), f(H.frameH), c.fps, r.procMs)
        s += fmt("(board %.1f, laser %.1f)\n", f(H.tBoardMs), f(H.tLaserMs))
        s += c.governor.map { "auto: \($0)" } ?? "fixed resolution"
        s += "\n"
        if r.flag(H.detected) {
            let margin = has(H.poseMargin) ? fmt("%.1fx", f(H.poseMargin)) : "-"
            let focus = has(H.focusPct) ? fmt("%.0f%%", f(H.focusPct)) : "-"
            s += "board \(n(H.nCorners)) pts  " + fmt("rms %.2f px  ", f(H.reprojRms)) + "margin \(margin)  focus \(focus)\n"
            s += fmt("cam X %.1f  Y %.1f  Z %.1f mm  d %.0f", f(H.camX), f(H.camY), f(H.camZ), f(H.distance))
            if has(H.poseSigmaMm) { s += fmt("  ±%.2f mm", f(H.poseSigmaMm)) }
            s += "\n"
            s += fmt("    roll %.1f  pitch %.1f  yaw %.1f deg\n", f(H.roll), f(H.pitch), f(H.yaw))
        } else {
            s += "board: not found (\(n(H.nCorners)) corners, \(n(H.nMarkers)) markers)\n"
        }
        if r[H.ringsSeen] > 0 || r[H.ringsMapped] > 0 {
            s += "rings \(n(H.ringsSeen)) seen, \(n(H.ringsMapped)) mapped"
            if r.flag(H.poseFromMarkers) { s += "  pose from them" }
            s += "\n"
        }
        s += "K: \(c.intrinsics)  " + fmt("fx %.0f cx %.0f cy %.0f\n", f(H.fx), f(H.cx), f(H.cy))
        switch n(H.laserState) {
        case 0: s += "laser: off"
        case 1: s += fmt("laser: none (peak %.0f)", f(H.laserPeak))
        default:
            s += "laser: \(n(H.laserPoints)) pts  " + fmt("peak %.0f", f(H.laserPeak))
            if has(H.laserLength) { s += fmt("  on board %.0f mm @ %.0f deg", f(H.laserLength), f(H.laserAngle)) }
            if r[H.inVolume] > 0 { s += "  in volume \(n(H.inVolume))" }
        }
        s += "\n"
        let plane: String
        if r.flag(H.planeOk) {
            plane = "ok"
        } else if r.flag(H.planeStale) {
            plane = "STALE (camera re-calibrated)"
        } else {
            plane = "none"
        }
        // the cloud: what an export writes (confirmed by independent viewpoints) of all it holds
        s += "plane: \(plane)  cloud \(n(H.cloudPoints)) of \(n(H.cloudRaw)) pts confirmed  " + fmt("%.1f MB", f(H.cloudMb))
        if r.flag(H.cloudFull) { s += "  FULL" }
        if r[H.voxels] > 0 {
            s += "\nvoxels \(n(H.voxels))  confirmed \(n(H.voxelsConfirmed))  conflicting \(n(H.voxelsConflict))"
        }
        if r[H.voxelsCarved] > 0 { s += "  seen through \(n(H.voxelsCarved))" }
        if !c.gateOn {
            s += "\ngate: off"
        } else {
            s += "\ngate: " + gateLabel(n(H.gateReason), goodRun: n(H.gateGoodRun), recoverFrames: c.recoverFrames)
            if has(H.gateAcceptPct) { s += fmt("  %.0f%% of frames", f(H.gateAcceptPct)) }
            if has(H.gateJumpMm) { s += fmt("  jump %.1f mm", f(H.gateJumpMm)) }
            if r[H.gateGated] > 0 { s += "  held \(n(H.gateGated)) pts" }
        }
        s += "\n" + imuLine(r)
        let photoState = n(H.photoState)
        if photoState != PhotoState.off.rawValue {
            s += "\nphotos \(n(H.photoCount))  \(photoStateLabel(photoState))"
            if has(H.camSpeed) { s += fmt("  moving %.0f mm/s %.1f deg/s", f(H.camSpeed), f(H.camTurn)) }
        }
        switch c.modeLine {
        case .camera:
            let rms = has(H.calibRms) ? fmt("%.2f px", f(H.calibRms)) : "-"
            s += "\ncalib \(n(H.calibCount))/\(n(H.calibTarget)) views  last rms \(rms)"
        case .laser:
            let rms = has(H.planeRms) ? fmt("%.2f mm", f(H.planeRms)) : "-"
            s += "\nlines \(n(H.planeLines))/\(n(H.planeTarget))  " + fmt("depth %.0f mm  spread %.2f  ", f(H.planeDepthMm), f(H.planeSpread))
            s += "checks \(n(H.planeChecks))  last fit \(rms)"
        case .plain:
            break
        }
        return s
    }
}
