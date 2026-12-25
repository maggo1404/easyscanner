import Foundation

/// Picks the largest analysis resolution whose processing still keeps up with
/// the target frame rate.
///
/// After each measurement window (frames right after a switch are skipped, the
/// pipeline is still settling) it takes the slow end of the window (80th
/// percentile processing time, p80) and remembers it for that size. Down when
/// p80 eats more than 92 % of the frame budget in two windows in a row,
/// straight to the first smaller size expected to fit in 80 %. Up one step
/// when the larger size is remembered to fit in 85 %, or, never measured or
/// forgotten, as a probe when this size leaves real headroom (p80 at most
/// 60 %). A frame rate held back by the camera is reported, not "fixed" by
/// shrinking the image.
final class ResolutionGovernor {
    static let settleNs: Int64 = 700_000_000
    static let windowNs: Int64 = 1_000_000_000
    static let upCooldownNs: Int64 = 4_000_000_000
    static let memoryNs: Int64 = 60_000_000_000

    /// Candidate sizes, largest first, all reachable at the target rate.
    private let sizes: [FrameSize]
    private let targetFps: Int
    private(set) var index: Int
    /// Paused, e.g. during the camera calibration, which needs a fixed size.
    var frozen = false
    /// The largest size allowed, raised when the camera refuses a size.
    private var ceiling = 0
    private(set) var status = "measuring"

    private let budgetMs: Double
    private var window: [Double] = []
    private var measuredMs: [Double?]
    private var measuredAtNs: [Int64]
    private var windowStartNs: Int64 = 0
    private var settleUntilNs: Int64 = 0
    private var lastChangeNs: Int64 = 0
    private var frames = 0
    private var slowWindows = 0

    /// `sizes` holds at least one.
    init(sizes: [FrameSize], targetFps: Int, startIndex: Int) {
        self.sizes = sizes
        self.targetFps = targetFps
        index = min(max(startIndex, 0), sizes.count - 1)
        budgetMs = 1000.0 / Double(targetFps)
        measuredMs = [Double?](repeating: nil, count: sizes.count)
        measuredAtNs = [Int64](repeating: 0, count: sizes.count)
    }

    var size: FrameSize { sizes[index] }

    /// Never larger than `i` again (the camera could not stream it); restarts there.
    func limit(to i: Int, nowNs: Int64) {
        ceiling = min(max(i, 0), sizes.count - 1)
        reset(max(index, ceiling), nowNs: nowNs)
    }

    /// Measures anew at `i`, e.g. after the camera was reconfigured.
    func reset(_ i: Int, nowNs: Int64) {
        index = min(max(i, 0), sizes.count - 1)
        window.removeAll(keepingCapacity: true)
        frames = 0
        slowWindows = 0
        settleUntilNs = nowNs + Self.settleNs
        windowStartNs = settleUntilNs
        lastChangeNs = nowNs
        status = "measuring"
    }

    /// One processed frame. The new size's index when a switch is wanted.
    func onFrame(procMs: Double, nowNs: Int64) -> Int? {
        if nowNs < settleUntilNs { return nil }
        if window.isEmpty { windowStartNs = nowNs }
        window.append(procMs)
        frames += 1
        let spanNs = nowNs - windowStartNs
        if spanNs < Self.windowNs || window.count < 8 { return nil }

        let sorted = window.sorted()
        let at = min(max(Int((Double(sorted.count) * 0.8).rounded(.up)) - 1, 0), sorted.count - 1)
        let p80 = sorted[at]
        let deliveredFps = Double(frames - 1) * 1e9 / Double(spanNs)
        window.removeAll(keepingCapacity: true)
        frames = 0
        measuredMs[index] = p80
        measuredAtNs[index] = nowNs
        status = "\(sizes[index]) " + fmt("%.0f fps, proc p80 %.1f / %.1f ms", deliveredFps, p80, budgetMs)
        if frozen {
            status += " (locked)"
            return nil
        }

        slowWindows = p80 > 0.92 * budgetMs ? slowWindows + 1 : 0
        if slowWindows >= 2, index < sizes.count - 1 {
            var next = index + 1
            while next < sizes.count - 1, expected(next, p80, nowNs) > 0.8 * budgetMs { next += 1 }
            return switchTo(next, nowNs)
        }
        if slowWindows > 0 { return nil }
        if deliveredFps < 0.9 * Double(targetFps) { status += " — camera-limited (exposure?)" }
        if index > ceiling, nowNs - lastChangeNs > Self.upCooldownNs {
            let up: Bool
            if let known = remembered(index - 1, nowNs) {
                up = known <= 0.85 * budgetMs
            } else {
                up = p80 <= 0.6 * budgetMs
            }
            if up { return switchTo(index - 1, nowNs) }
        }
        return nil
    }

    private func remembered(_ i: Int, _ nowNs: Int64) -> Double? {
        nowNs - measuredAtNs[i] < Self.memoryNs ? measuredMs[i] : nil
    }

    /// The remembered time at `i`, else `ms` at the current size scaled by pixel count.
    private func expected(_ i: Int, _ ms: Double, _ nowNs: Int64) -> Double {
        remembered(i, nowNs) ?? (ms * Double(sizes[i].area) / Double(sizes[index].area))
    }

    private func switchTo(_ i: Int, _ nowNs: Int64) -> Int {
        reset(i, nowNs: nowNs)
        return i
    }
}
