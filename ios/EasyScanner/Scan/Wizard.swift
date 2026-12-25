import Foundation

/// The guided flow, in the order every launch walks it: the four calibration
/// steps, the scan's setup, the scan, its result. Calibration and scanning
/// never share a screen: the scan opens only once all four calibration steps
/// are done in this launch.
enum Step: Int, CaseIterable, Comparable {
    case board, focus, camera, laser, setup, scan, done

    /// The steps that calibrate the scanner, in order.
    static let calibration: [Step] = [.board, .focus, .camera, .laser]

    static func < (a: Step, b: Step) -> Bool { a.rawValue < b.rawValue }
}

/// What this launch has done so far, refreshed from every frame result.
/// Nothing carries over from an earlier launch: the saved calibrations are
/// there to be checked (the camera) or replaced (the laser plane), not trusted.
struct Readiness: Equatable {
    /// The board in the settings was confirmed in view in this launch.
    var boardConfirmed: Bool
    /// The lens was locked in this launch (or the camera has no manual focus).
    var focusLocked: Bool
    /// A camera calibration for this focus was checked, or solved, in this launch.
    var cameraReady: Bool
    /// The laser plane was fitted in this launch, with that calibration.
    var planeReady: Bool
    /// The scan's setup (photos, object size, laser colour) was confirmed for this scan.
    var setupDone: Bool

    static let nothing = Readiness(boardConfirmed: false, focusLocked: false, cameraReady: false, planeReady: false, setupDone: false)

    func done(_ s: Step) -> Bool {
        switch s {
        case .board: boardConfirmed
        case .focus: focusLocked
        case .camera: cameraReady
        case .laser: planeReady
        case .setup: setupDone
        case .scan, .done: false
        }
    }

    /// The first step still to do: everything before it holds.
    var firstOpen: Step { Step.allCases.first { !done($0) } ?? .scan }

    /// All four calibration steps hold: the scan may open.
    var calibrated: Bool { Step.calibration.allSatisfy { done($0) } }
}

/// The step on screen: always the first one not done, so the flow moves on by
/// itself and comes back when a prerequisite breaks (a new focus lock voids
/// the camera check, a new camera calibration the laser plane). There is no
/// jumping ahead; going back is done by clearing a step's state (see
/// `ScanModel.back`). Only the result stays on screen until a new scan.
struct Wizard {
    private(set) var step: Step = .board

    @discardableResult
    mutating func update(_ r: Readiness) -> Step {
        if step != .done { step = r.firstOpen }
        return step
    }

    /// The scan is finished and saved: its result stays until `newScan`.
    mutating func finished() {
        step = .done
    }

    /// Leave the result: the next scan starts at its setup, or wherever the state says.
    mutating func newScan(_ r: Readiness) {
        step = .setup
        update(r)
    }
}
