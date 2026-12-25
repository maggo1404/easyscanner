import Foundation
import ImageIO
import UIKit

/// The scan sessions of this process that are still being recorded, by
/// directory name. The scan screen opens and closes them; the library does
/// not delete one that is open.
enum OpenSessions {
    private static let open = Locked<Set<String>>([])

    /// A scan session was opened in `dir`.
    static func opened(_ dir: URL) { open.with { _ = $0.insert(dir.lastPathComponent) } }

    /// The core has closed the session and written its last files.
    static func closed(_ dir: URL) { open.with { _ = $0.remove(dir.lastPathComponent) } }

    /// The session came to nothing: never opened, or discarded and gone.
    static func forgotten(_ dir: URL) { open.with { _ = $0.remove(dir.lastPathComponent) } }

    static func isOpen(_ name: String) -> Bool { open.value.contains(name) }

    /// A scan session of the app's own is open.
    static var anyOpen: Bool { !open.value.isEmpty }
}

/// The scan sessions on disk (`docs/SCAN_SESSION.md`). They stand in the
/// app's Documents, which the Files app shows, so "saving" a session means
/// closing it cleanly, noting it with a marker and offering it to share; a
/// session without the marker was never finished (the app was killed) and is
/// offered again.
enum SessionStore {
    /// A session's marker: it was saved once. The same name as on Android.
    static let marker = "exported.json"
    static let scanPly = "scan.ply"
    static let laserPly = "laser.ply"
    /// The core's per-frame diagnostics: kept, but not a capture by itself.
    static let framesLog = "frames.jsonl"

    /// How long a save waits for a capture beside the session to finish closing.
    private static let captureCloseWaitMs: Int64 = 30_000

    struct StoreError: Error, LocalizedError {
        let text: String
        var errorDescription: String? { text }
    }

    /// What saving a session found.
    struct Saved {
        let folder: URL
        /// The folder as the Files app shows it, under the app's folder.
        let relativeDir: String
        /// How many files the session holds.
        let files: Int
        let photos: Int
        /// The names of the session's top-level files.
        let names: Set<String>
        /// `scan.ply`, when the cloud had confirmed points.
        let scanPly: URL?
        /// The session's captures, relative to the app's folder.
        let captures: [String]
    }

    /// A folder for a new session under `root`: the local time it opened, with
    /// a suffix when a second start fell in the same second (the core refuses
    /// an existing folder).
    static func newSession(root: URL = AppFiles.sessions, now: Date = Date()) -> (dir: URL, id: String, startedUtc: String) {
        let stamp = localStamp(now)
        var id = stamp
        var n = 1
        while root.appending(path: id).exists {
            n += 1
            id = "\(stamp)-\(n)"
        }
        return (root.appending(path: id, directoryHint: .notDirectory), id, utcText(now))
    }

    /// Every file of a folder that belongs to it, relative to it: no dot-files,
    /// no half-written `*.tmp`, not the marker.
    static func contents(_ dir: URL) -> [(relative: String, url: URL)] {
        var out: [(relative: String, url: URL)] = []
        walk(dir, prefix: "", into: &out)
        return out
    }

    private static func walk(_ dir: URL, prefix: String, into out: inout [(relative: String, url: URL)]) {
        for f in dir.entries {
            let name = f.lastPathComponent
            if f.isFolder {
                walk(f, prefix: prefix + name + "/", into: &out)
            } else if !name.hasPrefix("."), !name.hasSuffix(".tmp"), name != marker {
                out.append((relative: prefix + name, url: f))
            }
        }
    }

    private static func holdsSomething(_ files: [(relative: String, url: URL)]) -> Bool {
        files.contains { $0.url.lastPathComponent != framesLog }
    }

    /// Sessions under `root` with something in them that were never saved, oldest first.
    static func pending(root: URL = AppFiles.sessions, except: URL? = nil) -> [URL] {
        root.entries.filter { dir in
            dir.isFolder
                && dir.lastPathComponent != except?.lastPathComponent
                && !OpenSessions.isOpen(dir.lastPathComponent)
                && !isSaved(dir)
                && holdsSomething(contents(dir))
        }
    }

    static func isSaved(_ dir: URL) -> Bool { dir.appending(path: marker).exists }

    static func photos(_ dir: URL) -> [URL] {
        dir.appending(path: "photos").entries.filter {
            let name = $0.lastPathComponent
            return name.hasSuffix(".jpg") && !name.hasPrefix(".")
        }
    }

    static func photoCount(_ dir: URL) -> Int { photos(dir).count }

    /// Stills the core never posed and named (`photos/.pending_<ts>.jpg`), left
    /// by a process that went in between: in every session that is not open.
    static func sweepPendingPhotos(root: URL = AppFiles.sessions) {
        for dir in root.entries where dir.isFolder && !OpenSessions.isOpen(dir.lastPathComponent) {
            sweep(dir)
        }
    }

    private static func sweep(_ dir: URL) {
        for f in dir.appending(path: "photos").entries where f.lastPathComponent.hasPrefix(".pending_") {
            f.delete()
        }
    }

    /// The session is over: wait for its capture, drop stray stills and mark
    /// it saved. Throws when nothing was captured. Blocking; off the main thread.
    static func finish(_ dir: URL) throws -> Saved {
        let files = contents(dir)
        if !holdsSomething(files) { throw StoreError(text: String(localized: "nothing was captured")) }
        // a capture still closing: its last chunks and run.json first; one still being written is not listed
        DeviceCapture.awaitClosed(dir.lastPathComponent, ms: captureCloseWaitMs)
        let captures = DeviceCapture.isLive(dir.lastPathComponent) ? [] : CaptureFiles.of(session: dir)
        if !OpenSessions.isOpen(dir.lastPathComponent) { sweep(dir) }
        let relative = "sessions/\(dir.lastPathComponent)"
        let note = JSON.obj(["documents": relative, "files": files.count, "utc": utcText()])
        try Data(note.text.utf8).write(to: dir.appending(path: marker), options: .atomic)
        let names = Set(files.filter { !$0.relative.contains("/") }.map(\.relative))
        let ply = dir.appending(path: scanPly)
        return Saved(
            folder: dir,
            relativeDir: relative,
            files: files.count,
            photos: photoCount(dir),
            names: names,
            scanPly: names.contains(scanPly) ? ply : nil,
            captures: captures.map { "captures/\($0.lastPathComponent)" })
    }

    /// `<session>.zip` in the caches for the share sheet: the session's files
    /// and, under `captures/`, its captures. Blocking; off the main thread.
    static func zip(_ dir: URL) throws -> URL {
        let fm = FileManager.default
        let id = dir.lastPathComponent
        let work = AppFiles.made(AppFiles.caches.appending(path: "share", directoryHint: .isDirectory))
        let stage = work.appending(path: "stage-\(id)", directoryHint: .isDirectory)
        stage.delete()
        defer { stage.delete() }
        let top = stage.appending(path: id, directoryHint: .isDirectory)
        try fm.createDirectory(at: top, withIntermediateDirectories: true)

        var files = contents(dir)
        if !DeviceCapture.isLive(id) {
            for capture in CaptureFiles.of(session: dir) {
                let under = "captures/\(capture.lastPathComponent)/"
                files += contents(capture).map { (relative: under + $0.relative, url: $0.url) }
            }
        }
        if files.isEmpty { throw StoreError(text: String(localized: "nothing was captured")) }
        for f in files {
            let to = top.appending(path: f.relative)
            try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            // a link costs no space; a copy where the volume refuses one
            do {
                try fm.linkItem(at: f.url, to: to)
            } catch {
                try fm.copyItem(at: f.url, to: to)
            }
        }

        let out = work.appending(path: "\(id).zip")
        out.delete()
        var coordination: NSError?
        var failure: Error?
        // reading a folder "for uploading" hands out a zip of it
        NSFileCoordinator().coordinate(readingItemAt: top, options: .forUploading, error: &coordination) { zipped in
            do {
                try fm.copyItem(at: zipped, to: out)
            } catch {
                failure = error
            }
        }
        if let coordination { throw coordination }
        if let failure { throw failure }
        return out
    }

    /// Delete a session with the raw data kept beside it. False when something stayed.
    @discardableResult
    static func delete(_ dir: URL) -> Bool {
        let captures = CaptureFiles.of(session: dir)
        let ok = (try? FileManager.default.removeItem(at: dir)) != nil
        for c in captures { c.delete() }
        OpenSessions.forgotten(dir)
        return ok
    }
}

/// Decoding a session's photographs, turned upright.
enum SessionPhotos {
    /// Clockwise degrees that stand each photo of a session upright.
    ///
    /// The photo's own pose says it. The board lies face up under the object
    /// (the scan is Z up over it), so the board's +Z in the camera frame is the
    /// world's up; projected into the image it points to the photo's top, and
    /// the quarter turn that brings it there is the photo's. That holds per
    /// photo (an iPhone turned over mid-scan included) and is independent of
    /// the screen now.
    struct Orientation {
        let byName: [String: Int]
        let fallback: Int

        func degrees(_ photo: URL) -> Int { byName[photo.lastPathComponent] ?? fallback }
    }

    /// Below this length of the up vector's image projection (sin 15°) the camera looks too steeply down to tell.
    private static let minTilt = 0.26

    /// The order: an EXIF turn when the camera wrote one; else each photo's
    /// pose (`uprightTurn`); photos looking straight down, whose pose says
    /// nothing, take the session's most common turn; a session without usable
    /// poses falls back to the sensor against the screen's `displayDegrees`.
    static func orientation(dir: URL, photos: [URL], displayDegrees: Int) -> Orientation {
        if let first = photos.first, let exif = exifTurn(first) { return Orientation(byName: [:], fallback: exif) }
        let byName = poseTurns(dir.appending(path: "photos.jsonl"))
        // an iPhone's back sensor reads out a landscape picture: a quarter turn from portrait
        let fallback = majority(Array(byName.values)) ?? displayTurn(sensorOrientation: 90, displayDegrees: displayDegrees)
        return Orientation(byName: byName, fallback: fallback)
    }

    private static func exifTurn(_ file: URL) -> Int? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let value = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue else { return nil }
        switch value {
        case 6: return 90
        case 3: return 180
        case 8: return 270
        default: return nil
        }
    }

    /// The photo name → turn of every row of `photos.jsonl` whose pose tells it.
    private static func poseTurns(_ rows: URL) -> [String: Int] {
        guard let text = try? String(contentsOf: rows, encoding: .utf8) else { return [:] }
        var out: [String: Int] = [:]
        for line in text.split(separator: "\n") {
            guard let row = try? JSON.parse(String(line)),
                  let q = row["pose"]?["q_wxyz"]?.arrayValue, q.count == 4,
                  let w = q[0].doubleValue, let x = q[1].doubleValue,
                  let y = q[2].doubleValue, let z = q[3].doubleValue,
                  let turn = uprightTurn(w, x, y, z),
                  let file = row["file"]?.stringValue else { continue }
            out[URL(filePath: file).lastPathComponent] = turn
        }
        return out
    }

    /// The quarter turn (clockwise degrees) that stands up a photo whose
    /// board→camera rotation is the unit quaternion `w x y z`; nil when the
    /// camera looks within ~15° of straight down (or up). The board's +Z in
    /// the camera frame is the rotation matrix's third column; its image
    /// direction (x right, y down) is (R02, R12).
    static func uprightTurn(_ w: Double, _ x: Double, _ y: Double, _ z: Double) -> Int? {
        let ux = 2 * (x * z + w * y)
        let uy = 2 * (y * z - w * x)
        if hypot(ux, uy) < minTilt { return nil }
        // screen angles grow clockwise (y down); the top is at -90°
        let turn = -90.0 - atan2(uy, ux) * 180 / Double.pi
        return (Int((turn / 90.0).rounded()) * 90 % 360 + 360) % 360
    }

    /// The turn that shows a back camera's raw frame upright on a screen at `displayDegrees`.
    static func displayTurn(sensorOrientation: Int, displayDegrees: Int) -> Int {
        ((sensorOrientation - displayDegrees) % 360 + 360) % 360
    }

    /// The most common turn; ties go to the smaller angle.
    static func majority(_ turns: [Int]) -> Int? {
        var counts: [Int: Int] = [:]
        for t in turns { counts[t, default: 0] += 1 }
        return counts.max { a, b in a.value != b.value ? a.value < b.value : a.key > b.key }?.key
    }

    /// "07 / 27": the position zero-padded to the total's width (at least two digits).
    static func counter(index: Int, total: Int) -> String {
        let width = max(2, String(total).count)
        func pad(_ n: Int) -> String {
            let s = String(n)
            return String(repeating: "0", count: max(0, width - s.count)) + s
        }
        return "\(pad(index + 1)) / \(pad(total))"
    }

    /// Decoded pictures, shared by the library and the viewer.
    private static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.totalCostLimit = 64 << 20
        return c
    }()

    /// The photo at most `maxPx` on its long side and turned by `degrees`
    /// clockwise; cached. Blocking; off the main thread.
    static func image(_ file: URL, maxPx: Int, degrees: Int) -> UIImage? {
        let changed = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate?.timeIntervalSince1970 ?? 0
        let key = "\(file.plainPath)|\(changed)|\(maxPx)|\(degrees)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPx,
            // the turn is ours (above), not the file's
            kCGImageSourceCreateThumbnailWithTransform: false,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let turn: UIImage.Orientation
        switch (degrees % 360 + 360) % 360 {
        case 90: turn = .right
        case 180: turn = .down
        case 270: turn = .left
        default: turn = .up
        }
        let image = UIImage(cgImage: cg, scale: 1, orientation: turn)
        cache.setObject(image, forKey: key, cost: cg.bytesPerRow * cg.height)
        return image
    }
}
